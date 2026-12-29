import AppKit
@testable import Rolltop
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The Settings window's tabs, off the screen.
@MainActor
@Suite struct SettingsTests {
    private let mac: TestMac
    private let domain = SettingsDomain()
    private let settings: AppearanceSettings

    init() throws {
        mac = try TestMac()
        settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
    }

    private func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func openFormatting() async throws -> (window: KeyWindow, fonts: NSPopUpButton) {
        let window = try await KeyWindow.open(FormattingSettings(settings: settings).padding(24), width: 460, height: 260)
        return (window, try #require(views(NSPopUpButton.self, in: window.contentView!).first))
    }

    private func font(of item: NSMenuItem?) -> NSFont? {
        item?.attributedTitle?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    }

    @Test func theFontListShowsEachNameInItsFont() async throws {
        settings.font = .plexSans
        let (window, button) = try await openFormatting()
        defer { window.close() }
        #expect(button.selectedItem?.title == "IBM Plex Sans")
        #expect(font(of: button.selectedItem) == EditorFont.plexSans.font(size: FontPicker.textSize))
        let menu = try #require(button.menu)
        #expect(menu.items.filter(\.isSectionHeader).map(\.title) == EditorFont.Kind.allCases.map(\.rawValue))
        let items = menu.items.filter { !$0.isSectionHeader }
        #expect(items.map(\.title) == EditorFont.allCases.map(\.name))
        // Not before the list opens: it takes a moment.
        #expect(items.filter { $0.attributedTitle != nil }.count == 1)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(items.map(font) == EditorFont.allCases.map { $0.font(size: FontPicker.textSize) })
    }

    @Test func choosingAFontAppliesAtOnce() async throws {
        let (window, button) = try await openFormatting()
        defer { window.close() }
        let menu = try #require(button.menu)
        for font in [EditorFont.openDyslexic, .newYork, .sourceSerif] {
            let index = try #require(menu.items.firstIndex { $0.title == font.name })
            menu.performActionForItem(at: index)
            #expect(settings.font == font)
            #expect(settings.editorStyle.typeface == font)
            try await window.settle()
            #expect(button.selectedItem?.title == font.name)
        }
        // Also when something else changes it.
        settings.font = .charter
        try await window.settle()
        #expect(button.selectedItem?.title == "Charter")
    }

    @Test func theFontListWorksWithTheKeyboardAndVoiceOver() async throws {
        let (window, button) = try await openFormatting()
        defer { window.close() }
        // The cell is what VoiceOver finds.
        let element = try #require(button.cell)
        #expect(element.isAccessibilityElement())
        #expect(element.accessibilityLabel() == "Font")
        #expect(element.accessibilityRole() == .popUpButton)
        #expect(element.accessibilityValue() as? String == "Source Serif 4")
        #expect(button.isEnabled && button.acceptsFirstResponder)
    }

    /// The window takes the size of the open tab.
    @Test func theTabsFitWithEveryTextSizeAndFont() async throws {
        let export = ExportModel(app: mac.app, composer: mac.composer)
        let tabs = (
            formatting: NSHostingView(rootView: FormattingSettings(settings: settings).settingsTab()),
            account: NSHostingView(rootView: AccountTab(account: mac.flow, export: export).settingsTab())
        )
        let height = tabs.formatting.fittingSize.height
        for size in [AppearanceSettings.textSizes.lowerBound, AppearanceSettings.textSizes.upperBound] {
            for font in EditorFont.allCases {
                (settings.textSize, settings.font) = (size, font)
                try await Task.sleep(for: .milliseconds(10))
                #expect(tabs.formatting.fittingSize == NSSize(width: 460, height: height), "\(font.name) at \(size)")
            }
        }
        let signedOut = tabs.account.fittingSize
        #expect(signedOut.width == 460 && signedOut.height > 100)
        #expect(views(NSPopUpButton.self, in: tabs.account).isEmpty)
        // With the lock, there is more in it.
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.wait { tabs.account.fittingSize.height != signedOut.height }
        #expect(tabs.account.fittingSize.width == 460)
    }
}
