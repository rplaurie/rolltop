import AppKit

/// Shows where a link goes while the pointer is on it. The address isn't in the text, and
/// without this a link in a letter could say one thing and open another.
@MainActor
final class LinkHover {
    private unowned let textView: MarkdownTextView
    /// The part of the link on one line, in the text view's coordinates.
    private(set) var rect: NSRect?
    private(set) var text: String?
    private var tag: NSView.ToolTipTag?

    init(textView: MarkdownTextView) {
        self.textView = textView
        textView.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: textView
        ))
    }

    /// Call with each move of the pointer, to a point in the text view's coordinates.
    func pointerMoved(to point: NSPoint) {
        if let rect, rect.contains(point) { return }
        end()
        guard let link = textView.link(at: point) else { return }
        rect = link.rect
        text = Self.description(of: link.destination)
        tag = textView.addToolTip(link.rect, owner: self, userData: nil)
    }

    /// Call when the text under the pointer can have changed.
    func end() {
        if let tag { textView.removeToolTip(tag) }
        (rect, text, tag) = (nil, nil, nil)
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        text ?? ""
    }

    /// For a link that can be opened, this has the very URL that opens.
    static func description(of destination: String) -> String {
        let url = LinkPolicy.openableURL(for: destination)?.absoluteString
        // The start says where it goes, and the rest can be endless.
        let address = String((url ?? destination).unicodeScalars.prefix(400))
        return url == nil ? "This address can’t be opened: \(address)" : "\(address)\n⌘-click to open"
    }
}

extension MarkdownTextView {
    /// The link at a point, with where its line of text is.
    func link(at point: NSPoint) -> (destination: String, rect: NSRect)? {
        guard let layout = textLayoutManager, let textStorage else { return nil }
        let origin = textContainerOrigin, inContainer = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        // Only what is on screen is laid out, and the pointer is there.
        guard let fragment = layout.textLayoutFragment(for: inContainer), let content = layout.textContentManager else { return nil }
        let row = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        let inRow = NSPoint(x: inContainer.x - fragment.layoutFragmentFrame.minX, y: inContainer.y - fragment.layoutFragmentFrame.minY)
        guard let line = fragment.textLineFragments.first(where: { $0.typographicBounds.contains(inRow) }) else { return nil }
        let index = line.characterIndex(for: NSPoint(x: inRow.x - line.typographicBounds.minX, y: inRow.y - line.typographicBounds.minY))
        guard index >= line.characterRange.location, index < NSMaxRange(line.characterRange), row + index < textStorage.length else { return nil }

        var range = NSRange()
        let lineRange = NSRange(location: row + line.characterRange.location, length: line.characterRange.length)
        guard NSMaxRange(lineRange) <= textStorage.length, let destination = textStorage.attribute(
            .markdownLinkDestination, at: row + index, longestEffectiveRange: &range, in: lineRange
        ) as? String else { return nil }
        let start = line.locationForCharacter(at: range.location - row).x, end = line.locationForCharacter(at: NSMaxRange(range) - row).x
        let bounds = line.typographicBounds
        let rect = NSRect(
            x: min(start, end) + bounds.minX + fragment.layoutFragmentFrame.minX + origin.x,
            y: bounds.minY + fragment.layoutFragmentFrame.minY + origin.y, width: abs(end - start), height: bounds.height
        )
        return rect.contains(point) ? (destination, rect) : nil
    }
}
