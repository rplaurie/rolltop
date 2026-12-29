import AppKit

/// Text storage content whose very long lines TextKit lays out in pieces.
///
/// TextKit always lays out a whole paragraph at once, also to show one key press. For a line
/// of a megabyte that takes a quarter of a second, and with tabs, Arabic or marks that change
/// the direction, the time grows with the square of the length: minutes. Such a line can arrive
/// in a letter. As pieces, only the part on screen is laid out.
///
/// The text itself doesn't change. A new line on screen starts with each piece, as if the
/// text wrapped there. Lines up to `MarkdownParser.longestStyledLine` are TextKit's as ever.
final class LongLineContentStorage: NSTextContentStorage {
    /// The longest piece, in UTF-16 units: a bit less than a screenful.
    static let pieceLength = 2000

    private struct Paragraph {
        var range: NSRange
        var pieces: [Piece]
    }

    /// The long lines that were asked for, with their pieces. TextKit doesn't keep the elements
    /// itself, and the layout still refers to them, so they stay until their line changes.
    private var paragraphs: [Paragraph] = []
    /// Those that the last edit replaced. Its layout may not be gone yet.
    private var replaced: [Paragraph] = []

    override func enumerateTextElements(
        from location: NSTextLocation?, options: NSTextContentManager.EnumerationOptions = [], using block: (NSTextElement) -> Bool
    ) -> NSTextLocation? {
        super.enumerateTextElements(from: location, options: options) { element in
            guard let range = element.elementRange, let start = offset(of: range.location), let end = offset(of: range.endLocation),
                  isLong(NSRange(location: start, length: end - start))
            else { return block(element) }
            let pieces = pieces(of: NSRange(location: start, length: end - start))
            let from = location.flatMap(offset)
            if options.contains(.reverse) {
                for piece in pieces.reversed() where piece.range.location < from ?? .max {
                    guard block(piece) else { return false }
                }
            } else {
                for piece in pieces where NSMaxRange(piece.range) > from ?? 0 {
                    guard block(piece) else { return false }
                }
            }
            return true
        }
    }

    override func processEditing(
        for textStorage: NSTextStorage, edited editMask: NSTextStorageEditActions, range newCharRange: NSRange,
        changeInLength delta: Int, invalidatedRange invalidatedCharRange: NSRange
    ) {
        // Where the edit ended, before it.
        let oldEnd = NSMaxRange(newCharRange) - delta
        replaced = []
        for index in paragraphs.indices.reversed() {
            if paragraphs[index].range.location >= oldEnd, paragraphs[index].range.location > newCharRange.location {
                // The line only moves, and its layout stays.
                paragraphs[index].range.location += delta
                for piece in paragraphs[index].pieces { place(piece, at: NSRange(location: piece.range.location + delta, length: piece.range.length)) }
            } else if NSMaxRange(paragraphs[index].range) >= newCharRange.location {
                replaced.append(paragraphs.remove(at: index))
            }
        }
        super.processEditing(
            for: textStorage, edited: editMask, range: newCharRange, changeInLength: delta, invalidatedRange: invalidatedCharRange
        )
    }

    private func isLong(_ line: NSRange) -> Bool {
        if line.length > MarkdownParser.longestStyledLine { return true }
        guard line.length > 4 * Self.block, let text = textStorage?.mutableString else { return false }
        return Self.hasMostlyMarks(line, in: text)
    }

    /// Whether some part of `range` is mostly marks.
    private static func hasMostlyMarks(_ range: NSRange, in text: NSString) -> Bool {
        stride(from: range.location, through: NSMaxRange(range) - block, by: block).contains { start in
            isMostlyMarks(NSRange(location: start, length: block), in: text)
        }
    }

    private static let block = 250

    /// Whether `range` has no space, and at least half of it are accents, joining signs or
    /// halves of emoji. No language is written like that, but it can be sent. TextKit's time
    /// grows with the square of its length too, and many such lines fit on the screen, because
    /// thousands of accents can be on one letter. So these lines count as long much sooner.
    private static func isMostlyMarks(_ range: NSRange, in text: NSString) -> Bool {
        var others = 0
        for location in range.location..<NSMaxRange(range) {
            let c = text.character(at: location)
            // The letters of most languages, without asking a `CharacterSet`, which takes long.
            if c < 0x300 || (0x3100..<0xD800).contains(c) {
                if Char.isSpaceOrTab(c) { return false }
                others += 1
            } else if !UTF16.isSurrogate(c), let scalar = UnicodeScalar(c), !CharacterSet.nonBaseCharacters.contains(scalar) {
                if Char.isWhitespace(c) { return false }
                others += 1
            }
            if others > range.length / 2 { return false }
        }
        return true
    }

    /// The whole long line that `piece` is a part of, without and with its line break.
    func longLine(around piece: NSTextRange) -> (text: NSTextRange, all: NSTextRange)? {
        guard let place = offset(of: piece.location), let range = paragraphs.first(where: { NSLocationInRange(place, $0.range) })?.range,
              let string = textStorage?.mutableString, let start = location(documentRange.location, offsetBy: range.location)
        else { return nil }
        var length = range.length
        let breaks = [Char.lineFeed, Char.carriageReturn, Char.paragraphSeparator]
        while length > 0, breaks.contains(string.character(at: range.location + length - 1)) { length -= 1 }
        guard let textEnd = location(start, offsetBy: length), let end = location(start, offsetBy: range.length),
              let text = NSTextRange(location: start, end: textEnd), let all = NSTextRange(location: start, end: end)
        else { return nil }
        return (text, all)
    }

    private func offset(of location: NSTextLocation) -> Int? {
        let offset = offset(from: documentRange.location, to: location)
        return offset == NSNotFound ? nil : offset
    }

    private func place(_ piece: Piece, at range: NSRange) {
        piece.range = range
        guard let start = location(documentRange.location, offsetBy: range.location), let end = location(start, offsetBy: range.length) else { return }
        piece.elementRange = NSTextRange(location: start, end: end)
    }

    private func pieces(of range: NSRange) -> [Piece] {
        if let known = paragraphs.first(where: { $0.range == range }) { return known.pieces }
        guard let textStorage else { return [] }
        let ranges = Self.pieceRanges(of: range, in: textStorage.mutableString)
        let pieces = ranges.map { piece in
            let text = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: piece))
            let made = Piece(attributedString: Self.joined(text, isFirst: piece == ranges.first, isLast: piece == ranges.last))
            made.textContentManager = self
            place(made, at: piece)
            return made
        }
        paragraphs.append(Paragraph(range: range, pieces: pieces))
        return pieces
    }

    /// Without the space between paragraphs and the indent of a first line, where the text goes on.
    private static func joined(_ text: NSMutableAttributedString, isFirst: Bool, isLast: Bool) -> NSAttributedString {
        guard text.length > 0, let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle else { return text }
        let joined = style.mutableCopy() as! NSMutableParagraphStyle
        if !isFirst {
            joined.paragraphSpacingBefore = 0
            joined.firstLineHeadIndent = joined.headIndent
        }
        if !isLast { joined.paragraphSpacing = 0 }
        text.addAttribute(.paragraphStyle, value: joined, range: NSRange(location: 0, length: text.length))
        return text
    }

    /// Cuts `range` after a space, if there is one, and never inside a character.
    static func pieceRanges(of range: NSRange, in text: NSString) -> [NSRange] {
        var pieces: [NSRange] = []
        var start = range.location
        repeat {
            let end = pieceEnd(from: start, to: NSMaxRange(range), in: text)
            pieces.append(NSRange(start..<end))
            start = end
        } while start < NSMaxRange(range)
        return pieces
    }

    /// Where to cut what goes from `start` to `end`, or `end` if it's short enough.
    static func pieceEnd(from start: Int, to end: Int, in text: NSString) -> Int {
        guard end - start > pieceLength else { return end }
        let hasMarks = hasMostlyMarks(NSRange(location: start, length: pieceLength), in: text)
        let half = NSRange(location: start, length: hasMarks ? 2 * block : pieceLength).secondHalf
        let space = text.rangeOfCharacter(from: .whitespaces, options: .backwards, range: half)
        return space.location == NSNotFound ? characterStart(near: NSMaxRange(half), in: text) : NSMaxRange(space)
    }

    /// Where the character at `location` starts. Looks only close by, because a character with
    /// a megabyte of accents is possible too.
    private static func characterStart(near location: Int, in text: NSString) -> Int {
        let window = NSRange(location: location - 100, length: min(200, text.length - location + 100))
        let start = (text.substring(with: window) as NSString).rangeOfComposedCharacterSequence(at: 100).location
        if start > 0 { return window.location + start }
        return UTF16.isTrailSurrogate(text.character(at: location)) ? location - 1 : location
    }
}

private extension NSRange {
    var secondHalf: NSRange { NSRange(location: location + length / 2, length: length - length / 2) }
}

/// A part of a long line.
private final class Piece: NSTextParagraph {
    /// The same as `elementRange`, in UTF-16 units.
    var range = NSRange()

    // Without these, TextKit asks for the ends of a paragraph that only its own class knows.
    override var paragraphContentRange: NSTextRange? { elementRange }
    override var paragraphSeparatorRange: NSTextRange? { elementRange.flatMap { NSTextRange(location: $0.endLocation) } }
}

/// Moves the cursor by paragraph. TextKit alone would take each piece of a long line for one.
final class LongLineNavigation: NSTextSelectionNavigation {
    // It is weak in the navigation.
    private let lines: Lines
    private let byParagraph: NSTextSelectionNavigation

    init(_ layout: NSTextLayoutManager) {
        lines = Lines(layout)
        byParagraph = NSTextSelectionNavigation(dataSource: lines)
        super.init(dataSource: layout)
    }

    override func destinationSelection(
        for selection: NSTextSelection, direction: Direction, destination: Destination, extending: Bool, confined: Bool
    ) -> NSTextSelection? {
        guard destination == .paragraph else {
            return super.destinationSelection(for: selection, direction: direction, destination: destination, extending: extending, confined: confined)
        }
        return byParagraph.destinationSelection(for: selection, direction: direction, destination: destination, extending: extending, confined: confined)
    }

    /// The layout manager's answers, but with long lines whole.
    private final class Lines: NSObject, NSTextSelectionDataSource {
        private unowned let layout: NSTextLayoutManager

        init(_ layout: NSTextLayoutManager) { self.layout = layout }

        func enumerateSubstrings(
            from location: NSTextLocation, options: NSString.EnumerationOptions,
            using block: (String?, NSTextRange, NSTextRange?, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {
            let unit = options.rawValue & 0xFF
            guard unit == NSString.EnumerationOptions.byParagraphs.rawValue || unit == NSString.EnumerationOptions.byLines.rawValue,
                  let content = layout.textContentManager as? LongLineContentStorage
            else { return layout.enumerateSubstrings(from: location, options: options, using: block) }
            var last: NSTextRange?
            layout.enumerateSubstrings(from: location, options: options.union(.substringNotRequired)) { _, range, enclosing, stop in
                guard let line = content.longLine(around: range) else { return block(nil, range, enclosing, stop) }
                // Once, and not for each piece.
                if last != line.all { block(nil, line.text, line.all, stop) }
                last = line.all
            }
        }

        var documentRange: NSTextRange { layout.documentRange }

        func textRange(for granularity: NSTextSelection.Granularity, enclosing location: NSTextLocation) -> NSTextRange? {
            layout.textRange(for: granularity, enclosing: location)
        }

        func location(_ location: NSTextLocation, offsetBy offset: Int) -> NSTextLocation? { layout.location(location, offsetBy: offset) }

        func offset(from: NSTextLocation, to: NSTextLocation) -> Int { layout.offset(from: from, to: to) }

        func baseWritingDirection(at location: NSTextLocation) -> NSTextSelectionNavigation.WritingDirection { layout.baseWritingDirection(at: location) }

        func enumerateCaretOffsetsInLineFragment(
            at location: NSTextLocation, using block: (CGFloat, NSTextLocation, Bool, UnsafeMutablePointer<ObjCBool>) -> Void
        ) { layout.enumerateCaretOffsetsInLineFragment(at: location, using: block) }

        func lineFragmentRange(for point: CGPoint, inContainerAt location: NSTextLocation) -> NSTextRange? {
            layout.lineFragmentRange(for: point, inContainerAt: location)
        }
    }
}
