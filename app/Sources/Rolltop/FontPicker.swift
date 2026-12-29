import AppKit
import RolltopEditor
import SwiftUI

/// A pop-up button with the writing fonts, each name in its own font. AppKit's own, because
/// SwiftUI's shows all names in the system font.
struct FontPicker: NSViewRepresentable {
    @Binding var selection: EditorFont

    /// The size of the names.
    nonisolated static let textSize: CGFloat = 14

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        // The cell, because that is what VoiceOver finds.
        button.cell?.setAccessibilityLabel("Font")
        let menu = NSMenu()
        for kind in EditorFont.Kind.allCases {
            menu.addItem(.sectionHeader(title: kind.rawValue))
            for font in kind.fonts {
                let item = NSMenuItem(title: font.name, action: nil, keyEquivalent: "")
                item.representedObject = font
                menu.addItem(item)
            }
        }
        menu.delegate = context.coordinator
        button.menu = menu
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose)
        show(selection, in: button)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        show(selection, in: button)
    }

    /// As wide as it's told to be, whatever is chosen.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        // The button measures all names for this, and SwiftUI asks several times.
        let size = context.coordinator.size ?? nsView.intrinsicContentSize
        context.coordinator.size = size
        return CGSize(width: proposal.replacingUnspecifiedDimensions(by: size).width, height: size.height)
    }

    private func show(_ font: EditorFont, in button: NSPopUpButton) {
        guard let item = button.menu?.items.first(where: { $0.representedObject as? EditorFont == font }) else { return }
        Self.drawInOwnFont(item)
        if button.selectedItem !== item { button.select(item) }
    }

    private static func drawInOwnFont(_ item: NSMenuItem) {
        guard item.attributedTitle == nil, let font = item.representedObject as? EditorFont else { return }
        item.attributedTitle = NSAttributedString(string: font.name, attributes: [.font: font.font(size: textSize)])
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        var selection: Binding<EditorFont>
        /// What the button needs.
        var size: CGSize?

        init(selection: Binding<EditorFont>) { self.selection = selection }

        @objc func choose(_ button: NSPopUpButton) {
            guard let font = button.selectedItem?.representedObject as? EditorFont else { return }
            selection.wrappedValue = font
        }

        /// Only when the list opens, because the first use of a font takes a moment.
        func menuNeedsUpdate(_ menu: NSMenu) {
            for item in menu.items { FontPicker.drawInOwnFont(item) }
        }
    }
}
