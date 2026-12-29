import AppKit
import SwiftUI

/// The small panel for a link's address, at the text of the link. The address isn't in the text,
/// so this is where to see, change and remove it.
@MainActor
final class LinkPanel: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    /// The address that it opened with.
    let address: String
    /// Gets whether the user closed it. If not, it closes because its text is gone.
    private let onClose: (Bool) -> Void
    private var isOpen = true
    private let onDone: (String?) -> Void

    init(address: String, isNew: Bool, at rect: NSRect, of view: NSView, onClose: @escaping (Bool) -> Void, onDone: @escaping (String?) -> Void) {
        self.address = address
        self.onClose = onClose
        self.onDone = onDone
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: LinkAddress(address: address, isNew: isNew) { [weak self] address in
            self?.finish(with: address)
        })
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    func close() { end(byUser: false) }

    private func end(byUser: Bool) {
        guard isOpen else { return }
        isOpen = false
        onClose(byUser)
        popover.close()
    }

    /// Closes it and gives the text a new address, or none.
    func finish(with address: String?) {
        end(byUser: true)
        onDone(address)
    }

    func popoverWillClose(_ notification: Notification) { end(byUser: true) }
}

private struct LinkAddress: View {
    @State var address: String
    let isNew: Bool
    /// Gets the new address, or nil to remove the link.
    let done: (String?) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("Address", text: $address, prompt: Text("https://"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
                .focused($isFocused)
                .onSubmit { if !trimmed.isEmpty { done(trimmed) } }
            if !isNew { Button("Remove Link") { done(nil) } }
            Button(isNew ? "Add Link" : "Change") { done(trimmed) }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty)
        }
        .padding(12)
        .onAppear { isFocused = true }
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension MarkdownTextView {
    /// Asks for the address of the link at the selection, or of a new one.
    func showLinkPanel() {
        let selection = selectedRange()
        guard document.canLink(selection), window != nil else { return NSSound.beep() }
        let link = document.link(at: selection)
        let selected = (string as NSString).substring(with: selection)
        let copied = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let suggested = [selected, copied].first(where: LinkPolicy.looksLikeURL) ?? ""

        linkPanel?.close()
        linkPanel = LinkPanel(
            address: link?.destination ?? suggested, isNew: link == nil, at: visibleFrame(of: link?.range ?? selection), of: self,
            onClose: { [weak self] isByUser in
                guard let self else { return }
                linkPanel = nil
                if isByUser { window?.makeFirstResponder(self) }
            },
            onDone: { [weak self] in self?.setLink($0, at: selection) }
        )
    }

    /// Gives the text of the link at `selection`, or `selection` itself, this address. Without
    /// one, it's no link any more.
    func setLink(_ address: String?, at selection: NSRange) {
        make(document.editSettingLink(address, in: selection), named: address == nil ? "Remove Link" : "Link")
    }

    /// Where the start of a range is, in the view's coordinates.
    private func visibleFrame(of range: NSRange) -> NSRect {
        guard let window else { return .zero }
        let onScreen = firstRect(forCharacterRange: range, actualRange: nil)
        var rect = convert(window.convertFromScreen(onScreen), from: nil)
        rect.size.width = max(rect.width, 1)
        return rect
    }
}
