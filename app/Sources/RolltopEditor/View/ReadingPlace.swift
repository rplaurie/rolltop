import AppKit

/// A line of the text and where it is on screen, so that it can stay there when
/// the text's size changes.
struct ReadingPlace {
    /// A character in the line.
    var character: Int
    /// The line's top, measured down from the top of the visible part.
    let offset: CGFloat
    /// Where `keepingPlace` left the view scrolled to, and the text's length then.
    /// While both are the same, the reader hasn't moved.
    var scrolledTo: CGFloat = 0
    var textLength = 0
}

extension MarkdownTextView {
    /// Runs `change` and then scrolls so that the reader's place hasn't moved: the
    /// caret's line if it's visible, otherwise the top line. If `change` edits the text,
    /// `newPlace` gets a character before that, and says afterwards where it is.
    func keepingPlace(movedBy newPlace: (Int) -> (() -> Int) = { place in { place } }, _ change: () -> Void) {
        guard let layout = textLayoutManager, let clipView = enclosingScrollView?.contentView,
              var place = heldPlace(in: clipView) ?? currentPlace(in: clipView)
        else { return change() }
        let moved = newPlace(place.character)
        change()
        place.character = moved()
        // TextKit only estimates the height of text it hasn't laid out, and the view's height
        // limits scrolling, so both have to be right first, down to the end of what will be
        // visible. Laying out the rest of a long note too would take far longer.
        layOut(to: place.character, andBelow: clipView.bounds.height)
        let height = layout.usageBoundsForTextContainer.maxY + 2 * textContainerInset.height
        setFrameSize(NSSize(width: frame.width, height: max(height.rounded(.up), clipView.bounds.height)))
        guard let line = lineFrame(at: place.character) else { return }
        var visible = clipView.bounds
        // Whole points, or AppKit shifts the view to make up for the rest.
        visible.origin.y = (line.minY - place.offset).rounded()
        clipView.scroll(to: clipView.constrainBoundsRect(visible).origin)
        enclosingScrollView?.reflectScrolledClipView(clipView)
        readingPlace = place
        readingPlace?.scrolledTo = clipView.bounds.minY
        readingPlace?.textLength = textStorage?.length ?? 0
    }

    /// Lays out the text from the start to a character, and then as much as fits in `height`.
    private func layOut(to character: Int, andBelow height: CGFloat) {
        guard let layout = textLayoutManager,
              let location = layout.location(layout.documentRange.location, offsetBy: character),
              let above = NSTextRange(location: layout.documentRange.location, end: location)
        else { return }
        layout.ensureLayout(for: above)
        // A place at the start or between lines may leave out the character's own line.
        layout.ensureLayout(for: NSTextRange(location: location))
        guard let line = lineFrame(at: character) else { return }
        layout.ensureLayout(for: CGRect(x: 0, y: line.minY - textContainerOrigin.y, width: frame.width, height: 2 * height))
    }

    /// The place kept last time, if the reader is still there. Finding it afresh each
    /// time would let it drift, since lines break at other words in each size.
    private func heldPlace(in clipView: NSClipView) -> ReadingPlace? {
        guard let place = readingPlace, abs(place.scrolledTo - clipView.bounds.minY) < 1,
              place.textLength == textStorage?.length
        else { return nil }
        return place
    }

    /// Where the reader is, going by the lines as they are on screen. This doesn't
    /// lay out any text, because that could move them.
    private func currentPlace(in clipView: NSClipView) -> ReadingPlace? {
        let visible = clipView.bounds
        let caret = selectedRange().location
        if let line = lineFrame(at: caret), line.maxY > visible.minY, line.minY < visible.maxY {
            return ReadingPlace(character: caret, offset: line.minY - visible.minY)
        }
        // The top line doesn't count if most of it is out of view.
        let halfALine = editorStyle.textSize * editorStyle.lineHeight / 2
        guard let character = firstCharacter(atOrBelow: visible.minY + halfALine), let line = lineFrame(at: character) else { return nil }
        return ReadingPlace(character: character, offset: line.minY - visible.minY)
    }

    /// The frame of the line that contains a character, in the view's coordinates.
    /// Nil if the line isn't laid out.
    func lineFrame(at character: Int) -> NSRect? {
        guard let layout = textLayoutManager,
              let location = layout.location(layout.documentRange.location, offsetBy: character)
        else { return nil }
        // The very end of the text has no fragment of its own.
        let fragment = layout.textLayoutFragment(for: location)
            ?? layout.location(location, offsetBy: -1).flatMap { layout.textLayoutFragment(for: $0) }
        guard let fragment, fragment.state == .layoutAvailable else { return nil }
        let inFragment = layout.offset(from: fragment.rangeInElement.location, to: location)
        return fragment.textLineFragments.last { $0.characterRange.location <= inFragment }?.typographicBounds
            .offsetBy(dx: fragment.layoutFragmentFrame.minX, dy: fragment.layoutFragmentFrame.minY)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// The first character of the line at height `y`, or of the next one if `y` is
    /// between lines.
    private func firstCharacter(atOrBelow y: CGFloat) -> Int? {
        guard let layout = textLayoutManager else { return nil }
        let y = max(0, y - textContainerOrigin.y)
        guard let fragment = layout.textLayoutFragment(for: CGPoint(x: 0, y: y)) else { return nil }
        let start = layout.offset(from: layout.documentRange.location, to: fragment.rangeInElement.location)
        let line = fragment.textLineFragments.first { fragment.layoutFragmentFrame.minY + $0.typographicBounds.maxY > y }
        return start + (line?.characterRange.location ?? 0)
    }
}
