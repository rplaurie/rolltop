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

    /// Stand in for the macOS 15 Settings scene, which can open behind another window
    /// and leave it there on the next request.
    @Test func settingsComesForwardOnFirstOpenAndOnReuse() async throws {
        final class Window: NSWindow {
            var requests = 0
            override func makeKeyAndOrderFront(_ sender: Any?) { requests += 1 }
        }

        let window = Window(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 460, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.close() }
        SettingsWindow.open {
            window.contentView = NSHostingView(rootView: Color.clear.background(SettingsWindow()))
            window.orderBack(nil)
        }
        try await mac.wait { window.requests == 1 }
        SettingsWindow.open {}
        try await mac.wait { window.requests == 2 }

        // Closing Settings before the queued request runs must leave it closed.
        SettingsWindow.open {}
        window.orderOut(nil)
        await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        #expect(window.requests == 2)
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
        let export = ExportModel(app: mac.app, composers: mac.composers)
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

    private var accountTab: some View {
        AccountTab(account: mac.flow, export: ExportModel(app: mac.app, composers: mac.composers)).settingsTab()
    }

    private var height: CGFloat { NSHostingView(rootView: accountTab).fittingSize.height }

    @Test func theAccountTabSaysHowMuchIsUsed() async throws {
        let signedOut = height
        mac.store.session = session("token")
        await mac.flow.restore()
        let gate = Gate()
        mac.client.duringUsage = { await gate.wait() }
        let window = try await KeyWindow.open(accountTab, width: 460, height: 600)
        defer { window.close() }
        // The tab asks by itself. Nothing waits for the answer, and the lines have their place.
        try await mac.wait { !mac.client.usageAsked.isEmpty }
        #expect(mac.flow.usage.state == .asking)
        let asking = height
        gate.open()
        try await mac.wait { mac.flow.usage.state == .known(usage(), trouble: nil) }
        #expect(height == asking)
        // More to say takes more room.
        mac.client.error = .Connection(message: "")
        await mac.flow.usage.refresh()
        #expect(height > asking)
        mac.client.error = nil

        // Someone else signs in while the tab is open.
        try await mac.flow.account.signOut()
        #expect(height == signedOut)
        let count = mac.client.usageAsked.count
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.wait { mac.client.usageAsked.count > count }
        #expect(mac.client.usageAsked.last == "signed in")
    }

    /// What VoiceOver finds in a view: labels, or the text of what has none.
    private func spoken(in element: Any) -> [String] {
        // SwiftUI's elements have these methods, but don't say that they are `NSAccessibilityProtocol`.
        guard let element = element as? NSObject else { return [] }
        func ask(_ selector: Selector) -> Any? {
            element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let own = [#selector(NSView.accessibilityLabel), #selector(NSView.accessibilityValue)].compactMap { ask($0) as? String }
        let children = ask(#selector(NSView.accessibilityChildren)) as? [Any] ?? []
        return own.filter { !$0.isEmpty } + children.flatMap(spoken)
    }

    @Test func theAccountTabShowsTheAddressWithItsLines() async throws {
        func signIn(at address: String) async {
            var session = session("token")
            session.address = address
            mac.store.session = session
            // Else the height changes when the numbers come.
            mac.client.usage = nil
            await mac.flow.restore()
            await mac.flow.usage.refresh()
        }
        func size() -> NSSize { NSHostingView(rootView: accountTab).fittingSize }

        await signIn(at: "12 St James’s Square")
        let oneLine = size()
        await signIn(at: "12 St James’s Square\nLondon")
        let line = size().height - oneLine.height
        #expect(line > 10)

        // As many lines as the core keeps, and the longest address, as one word.
        await signIn(at: (1...8).map { "Line \($0)" }.joined(separator: "\n"))
        #expect(size().width == 460 && size().height > oneLine.height + 6 * line * 0.8)
        await signIn(at: String(repeating: "W", count: 256))
        #expect(size().width == 460 && size().height > oneLine.height + 3 * line * 0.8)

        await signIn(at: "12 St James’s Square\nLondon")
        let window = try await KeyWindow.open(accountTab, width: 460, height: 600)
        defer { window.close() }
        // SwiftUI makes its elements only once VoiceOver, or something like it, says that it is there.
        func setVoiceOver(_ isOn: Bool) {
            NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: isOn as NSNumber, with: "AXEnhancedUserInterface")
        }
        setVoiceOver(true)
        defer { setVoiceOver(false) }
        try await window.settle()
        let texts = spoken(in: try #require(window.contentView))
        #expect(texts.contains("Your address: 12 St James’s Square\nLondon"), "\(texts)")
        #expect(mac.client.typed.isEmpty)
    }

    /// Settings opens with the other tab, and must not take longer for this one.
    @Test func openingSettingsAsksNothingYet() async throws {
        mac.store.session = session("token")
        await mac.flow.restore()
        let view = SettingsView(settings: settings, account: mac.flow, export: ExportModel(app: mac.app, composers: mac.composers))
        let window = try await KeyWindow.open(view, width: 460, height: 300)
        defer { window.close() }
        try await window.settle()
        #expect(mac.client.usageAsked.isEmpty)
    }

    @Test func anOlderServerLeavesTheLinesAway() async throws {
        mac.store.session = session("token")
        await mac.flow.restore()
        let asking = height
        mac.client.usage = nil
        await mac.flow.usage.refresh()
        #expect(mac.flow.usage.state == .unsupported)
        #expect(height < asking)
    }

    @Test func voiceOverReadsHowMuchIsUsed() {
        func storage(_ state: UsageModel.State) -> String { UsageRow(label: "", state: state, line: UsageLine.storage).spoken }
        #expect(storage(.asking) == "Loading")
        #expect(storage(.known(usage(), trouble: nil)) == "3.4 MB of 14 MB. 1 MB more each day, up to 100 MB.")
        #expect(storage(.known(usage(), trouble: .offline)).hasSuffix(" You’re offline, so this is from earlier."))
        #expect(storage(.unknown(.offline)) == "Not known while you’re offline.")
        #expect(UsageRow(label: "", state: .known(usage(), trouble: nil), line: UsageLine.letters).spoken
            == "12 of 100 letters sent today. Room for more comes back bit by bit, within a day.")
    }
}
