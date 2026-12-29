import Foundation

/// A formatting command from the toolbar or a shortcut.
public enum EditorCommand: Hashable, Sendable {
    case bold
    case italic
    case underline
    case link
    /// 1 to 3 for a heading, 0 for body text.
    case heading(Int)
    case bulletList
    case numberedList
}

/// The editing logic behind the toolbar, shortcuts and Enter key. Each
/// function reads the Markdown source and a UTF-16 selection and returns the
/// edit to apply, or nil when there's nothing to do. Marks and links in a line that is too
/// long to be styled count too, or using a command twice would add them twice.
public enum MarkdownCommands {
    /// With `hasTitle`, the first line is a `TitleLine`: it takes bold, italic,
    /// underline and links, but heading levels and lists apply only to the lines below it.
    public static func edit(
        for command: EditorCommand,
        in text: String,
        selection: NSRange,
        suggestedURL: String? = nil,
        hasTitle: Bool = false
    ) -> TextEdit? {
        if hasTitle {
            return editKeepingTitle(for: command, in: text, selection: selection, suggestedURL: suggestedURL)
        }
        switch command {
        case .bold: return toggle(.bold, in: text, selection: selection)
        case .italic: return toggle(.italic, in: text, selection: selection)
        case .underline: return toggle(.underline, in: text, selection: selection)
        case .link: return toggleLink(in: text, selection: selection, suggestedURL: suggestedURL)
        case .heading(let level): return toggleHeading(level: level, in: text, selection: selection)
        case .bulletList: return toggleList(ordered: false, in: text, selection: selection)
        case .numberedList: return toggleList(ordered: true, in: text, selection: selection)
        }
    }

    private static func editKeepingTitle(
        for command: EditorCommand,
        in text: String,
        selection: NSRange,
        suggestedURL: String?
    ) -> TextEdit? {
        let string = text as NSString
        switch command {
        case .bold, .italic, .underline, .link:
            let selection = TitleLine.afterMark(selection, in: string)
            return edit(for: command, in: text, selection: selection, suggestedURL: suggestedURL)
        case .heading, .bulletList, .numberedList:
            func isInTitle(_ location: Int) -> Bool {
                MarkdownParser.lineRange(in: string, at: location).contents.location == 0
            }
            guard isInTitle(selection.location) else { return edit(for: command, in: text, selection: selection) }
            guard !isInTitle(NSMaxRange(linesRange(for: selection, in: string))) else { return nil }
            let bodyStart = MarkdownParser.lineRange(in: string, at: 0).end
            let body = NSRange(location: bodyStart, length: NSMaxRange(selection) - bodyStart)
            guard var edit = edit(for: command, in: text, selection: body) else { return nil }
            // The title stays selected.
            edit.selection = NSRange(location: selection.location, length: NSMaxRange(edit.selection) - selection.location)
            return edit
        }
    }

    // MARK: - Bold, italic and underline

    /// A pair of marks around text.
    enum Mark {
        case bold
        case italic
        case underline

        var opening: String {
            switch self {
            case .bold: "**"
            case .italic: "*"
            case .underline: UnderlineTag.opening
            }
        }

        var closing: String { self == .underline ? UnderlineTag.closing : opening }

        /// The marks and content of `inline` if it is this kind.
        fileprivate func span(_ inline: MarkdownInline) -> MarkedSpan? {
            switch inline {
            case .emphasis(let e) where self == (e.strong ? .bold : .italic):
                MarkedSpan(opening: e.opening, content: e.content, closing: e.closing)
            case .underline(let u) where self == .underline:
                MarkedSpan(opening: u.opening, content: u.content, closing: u.closing)
            default:
                nil
            }
        }
    }

    fileprivate struct MarkedSpan {
        var opening: NSRange
        var content: NSRange
        var closing: NSRange
        var range: NSRange { NSUnionRange(opening, closing) }
    }

    /// Turns `mark` on or off.
    ///
    /// - Inside existing marks of that kind: removes them.
    /// - A selection: wraps it, per line, without the surrounding spaces.
    /// - A caret inside a word: wraps the word.
    /// - A caret elsewhere: inserts a pair of marks around the caret, or
    ///   removes an empty pair the caret sits in.
    ///
    /// Underline tags go outside bold and italic marks around the same text.
    /// The other way round, `un**<u>der</u>**ed` isn't bold in CommonMark,
    /// because the `**` is between a letter and punctuation.
    static func toggle(_ mark: Mark, in text: String, selection: NSRange) -> TextEdit? {
        let string = text as NSString
        var builder = EditBuilder(string)

        func enclosing(_ range: NSRange, in line: MarkdownLine) -> MarkedSpan? {
            line.inlines.compactMap(mark.span)
                .filter { $0.range.contains(range) }
                .min { $0.range.length < $1.range.length }
        }

        func removeMarks(_ span: MarkedSpan) {
            builder.replace(span.opening, with: "")
            builder.replace(span.closing, with: "")
        }

        func insertMarks(around range: NSRange) {
            builder.insert(mark.opening, at: range.location)
            builder.insert(mark.closing, at: NSMaxRange(range))
        }

        if selection.length == 0 {
            let line = MarkdownParser.line(in: string, at: selection.location, limit: .max)
            var caret = selection.location
            if let tag = underlineTag(around: caret, in: line) {
                caret = tag.isClosing ? tag.range.location : NSMaxRange(tag.range)
            }
            if let span = enclosing(selection, in: line) {
                removeMarks(span)
                return builder.build(selection: NSRange(location: builder.map(span.content.clamp(caret)), length: 0))
            }
            let before = run(of: Char.asterisk, endingAt: caret, in: string, limit: line.range)
            let after = run(of: Char.asterisk, startingAt: caret, in: string, limit: line.range)
            let asterisks = NSRange(location: caret - before, length: before + after)
            if mark != .underline, before == mark.opening.count, after == before {
                builder.replace(asterisks, with: "")
                return builder.build(selection: NSRange(location: asterisks.location, length: 0))
            }
            if let word = wordRange(around: caret, in: string) {
                insertMarks(around: mark == .underline ? includingEmphasis(around: word, in: line) : word)
                return builder.build(selection: NSRange(location: builder.map(caret), length: 0))
            }
            if mark == .underline, before > 0, before == after {
                // An empty bold or italic pair.
                insertMarks(around: asterisks)
                return builder.build(selection: NSRange(location: builder.map(caret), length: 0))
            }
            builder.insert(mark.opening + mark.closing, at: caret)
            return builder.build(selection: NSRange(location: caret + (mark.opening as NSString).length, length: 0))
        }

        // One segment per line, without block prefixes or surrounding whitespace.
        let lines = MarkdownParser.parse(string, in: linesRange(for: selection, in: string), limit: .max)
        var segments: [(range: NSRange, line: MarkdownLine)] = []
        for line in lines {
            var part = trimWhitespace(NSIntersectionRange(line.contentRange, selection), in: string)
            guard part.length > 0 else { continue }
            if enclosing(part, in: line) == nil {
                part = trimWhitespace(withoutSplitTags(part, in: line), in: string)
                part = insideOtherMarks(part, than: mark, in: line)
            }
            if part.length > 0 { segments.append((part, line)) }
        }
        guard !segments.isEmpty else { return nil }

        let enclosingAll = segments.compactMap { enclosing($0.range, in: $0.line) }
        if enclosingAll.count == segments.count {
            var removed = Set<Int>()
            for span in enclosingAll where removed.insert(span.opening.location).inserted {
                removeMarks(span)
            }
            let start = builder.map(enclosingAll.first!.content.clamp(selection.location))
            let end = builder.map(enclosingAll.last!.content.clamp(NSMaxRange(selection)), afterInsertions: false)
            return builder.build(selection: NSRange(location: start, length: max(0, end - start)))
        }

        for segment in segments {
            let spans = segment.line.inlines.compactMap(mark.span)
            var range = segment.range
            if mark == .underline {
                range = includingEmphasis(around: range, in: segment.line)
                // Join underlines that are partly selected.
                for span in spans where NSIntersectionRange(span.range, range).length > 0 {
                    range = NSUnionRange(range, span.range)
                }
            }
            // Marks of the same kind inside the selection would nest; drop them.
            for span in spans where range.contains(span.range) { removeMarks(span) }
            insertMarks(around: range)
        }
        let start = builder.map(segments.first!.range.location)
        let end = builder.map(NSMaxRange(segments.last!.range), afterInsertions: false)
        return builder.build(selection: NSRange(location: start, length: end - start))
    }

    /// The underline tag that `location` is inside, between its characters.
    private static func underlineTag(around location: Int, in line: MarkdownLine) -> (range: NSRange, isClosing: Bool)? {
        for case .underline(let underline) in line.inlines {
            for (tag, isClosing) in [(underline.opening, false), (underline.closing, true)]
            where tag.location < location && location < NSMaxRange(tag) {
                return (tag, isClosing)
            }
        }
        return nil
    }

    /// `range` without an underline tag that it starts or ends inside.
    private static func withoutSplitTags(_ range: NSRange, in line: MarkdownLine) -> NSRange {
        let start = underlineTag(around: range.location, in: line).map { NSMaxRange($0.range) } ?? range.location
        let end = underlineTag(around: NSMaxRange(range), in: line)?.range.location ?? NSMaxRange(range)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// `range` without the marks that it starts and ends with, so that bold and
    /// italic go inside underline tags, and underlining finds the tags inside bold.
    private static func insideOtherMarks(_ range: NSRange, than mark: Mark, in line: MarkdownLine) -> NSRange {
        let others: [Mark] = mark == .underline ? [.bold, .italic] : [.underline]
        var range = range
        // The outer ones come first.
        for inline in line.inlines {
            for case let span? in others.map({ $0.span(inline) }) where span.range == range && span.content.length > 0 {
                range = span.content
            }
        }
        return range
    }

    /// `range` with the bold and italic marks directly around it.
    private static func includingEmphasis(around range: NSRange, in line: MarkdownLine) -> NSRange {
        var range = range
        // The inner ones come last.
        for case .emphasis(let emphasis) in line.inlines.reversed() where emphasis.content == range {
            range = emphasis.range
        }
        return range
    }

    // MARK: - Links

    /// Removes the link around the selection, or makes one.
    ///
    /// - A selected URL becomes `[](url)` with the caret in the brackets.
    /// - Other selected text becomes `[text](url)` using `suggestedURL` (for
    ///   example a URL on the clipboard), or `[text]()` with the caret in the
    ///   parentheses.
    /// - With no selection, inserts `[](url)` or `[]()` with the caret in the brackets.
    public static func toggleLink(in text: String, selection: NSRange, suggestedURL: String? = nil) -> TextEdit? {
        let string = text as NSString
        let line = MarkdownParser.line(in: string, at: selection.location, limit: .max)
        guard NSMaxRange(selection) <= NSMaxRange(line.range) else { return nil }
        var builder = EditBuilder(string)

        for inline in line.inlines {
            guard case .link(let link) = inline, link.range.contains(selection) else { continue }
            builder.replace(link.opening, with: "")
            builder.replace(link.closing, with: "")
            let start = builder.map(link.text.clamp(selection.location))
            let end = builder.map(link.text.clamp(NSMaxRange(selection)), afterInsertions: false)
            return builder.build(selection: NSRange(location: start, length: max(0, end - start)))
        }

        let selected = string.substring(with: selection)
        let url = suggestedURL.flatMap { looksLikeURL($0) ? $0 : nil } ?? ""
        let replacement: String
        let caret: Int
        if selected.isEmpty || looksLikeURL(selected) {
            let destination = selected.isEmpty ? url : selected
            replacement = "[](\(destination))"
            caret = selection.location + 1
        } else if url.isEmpty {
            replacement = "[\(selected)]()"
            caret = selection.location + (replacement as NSString).length - 1
        } else {
            replacement = "[\(selected)](\(url))"
            caret = selection.location + (replacement as NSString).length
        }
        builder.replace(selection, with: replacement)
        return builder.build(selection: NSRange(location: caret, length: 0))
    }

    /// True for text that is plainly a URL: a scheme like `https:` or
    /// `mailto:`, or a leading `www.`, and no spaces.
    public static func looksLikeURL(_ text: String) -> Bool {
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return false }
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("mailto:") || lower.hasPrefix("www.")
    }

    // MARK: - Headings

    /// Makes every selected line a heading of `level`, or body text for 0.
    /// When every line already has that level, they become body text.
    public static func toggleHeading(level: Int, in text: String, selection: NSRange) -> TextEdit? {
        let string = text as NSString
        let lines = MarkdownParser.parse(string, in: linesRange(for: selection, in: string))
        let allAtLevel = lines.allSatisfy { $0.heading?.level == level }
        let target = level > 0 && allAtLevel ? 0 : min(max(level, 0), 3)
        let prefix = target > 0 ? String(repeating: "#", count: target) + " " : ""

        var builder = EditBuilder(string)
        for line in lines {
            let oldPrefix = NSRange(location: line.range.location, length: line.contentRange.location - line.range.location)
            builder.replace(oldPrefix, with: prefix)
        }
        return builder.build(selection: mapSelection(selection, lines: lines, builder: builder))
    }

    // MARK: - Lists

    /// Makes the selected lines a bulleted or numbered list, or plain lines
    /// when they already are that kind of list. Blank lines in a multi-line
    /// selection are left alone.
    public static func toggleList(ordered: Bool, in text: String, selection: NSRange) -> TextEdit? {
        let string = text as NSString
        var lines = MarkdownParser.parse(string, in: linesRange(for: selection, in: string))
        if lines.count > 1 {
            lines = lines.filter { !isBlank($0.range, in: string) }
            if lines.isEmpty { return nil }
        }
        let allAlready = lines.allSatisfy { $0.listItem?.isOrdered == ordered }

        var builder = EditBuilder(string)
        var number = 1
        if ordered, let first = lines.first, first.range.location > 0 {
            let previous = MarkdownParser.line(in: string, at: first.range.location - 1)
            if case .ordered(let n, _)? = previous.listItem?.kind { number = n + 1 }
        }
        for line in lines {
            let oldPrefix = NSRange(location: line.range.location, length: line.contentRange.location - line.range.location)
            if allAlready {
                builder.replace(oldPrefix, with: "")
                continue
            }
            let indent = line.listItem.map { string.substring(with: $0.indent) } ?? ""
            let marker = ordered ? "\(number). " : "- "
            number += 1
            builder.replace(oldPrefix, with: indent + marker)
        }
        return builder.build(selection: mapSelection(selection, lines: lines, builder: builder))
    }

    // MARK: - Enter

    /// Enter in a list item starts the next item; Enter in an empty item ends
    /// the list. Following numbered items are renumbered. Returns nil when
    /// Enter should just insert a line break.
    public static func insertNewline(in text: String, selection: NSRange) -> TextEdit? {
        let string = text as NSString
        let line = MarkdownParser.line(in: string, at: selection.location)
        guard let item = line.listItem,
              NSMaxRange(selection) <= NSMaxRange(line.range),
              selection.location >= item.content.location
        else { return nil }

        var builder = EditBuilder(string)
        if isBlank(item.content, in: string) {
            builder.replace(line.range, with: "")
            return builder.build(selection: NSRange(location: line.range.location, length: 0))
        }

        let indent = string.substring(with: item.indent)
        let nextMarker: String
        var nextNumber = 0
        var orderedDelimiter: Character = "."
        switch item.kind {
        case .bullet(let character):
            nextMarker = String(character)
        case .ordered(let number, let delimiter):
            nextNumber = number + 1
            orderedDelimiter = delimiter
            nextMarker = "\(nextNumber)\(delimiter)"
        }
        let inserted = "\n" + indent + nextMarker + " "
        builder.replace(selection, with: inserted)

        if item.isOrdered {
            renumber(after: line, startingAt: nextNumber + 1, indent: item.indent.length, delimiter: orderedDelimiter, in: string, builder: &builder)
        }
        let caret = selection.location + (inserted as NSString).length
        return builder.build(selection: NSRange(location: caret, length: 0))
    }

    /// Renumbers the numbered items that follow `line` at the same indent,
    /// skipping nested lines, until the list ends.
    private static func renumber(
        after line: MarkdownLine, startingAt start: Int, indent: Int, delimiter: Character,
        in string: NSString, builder: inout EditBuilder
    ) {
        var number = start
        var location = MarkdownParser.lineRange(in: string, at: line.range.location).end
        while location < string.length {
            let next = MarkdownParser.line(in: string, at: location)
            location = MarkdownParser.lineRange(in: string, at: location).end
            guard let item = next.listItem else { return }
            if item.indent.length > indent { continue }
            guard item.indent.length == indent, case .ordered(let n, let d) = item.kind, d == delimiter else { return }
            if n != number { builder.replace(item.marker, with: "\(number)\(delimiter)") }
            number += 1
        }
    }

    // MARK: - Helpers

    /// The lines a selection covers. A non-empty selection ending at the start
    /// of a line doesn't include that line.
    static func linesRange(for selection: NSRange, in string: NSString) -> NSRange {
        var range = selection
        if range.length > 0, NSMaxRange(range) <= string.length {
            let end = NSMaxRange(range)
            if end > 0, MarkdownParser.lineRange(in: string, at: end).contents.location == end {
                range.length -= 1
            }
        }
        return range
    }

    /// Maps a selection through block-prefix edits, keeping each end after
    /// its line's prefix.
    private static func mapSelection(_ selection: NSRange, lines: [MarkdownLine], builder: EditBuilder) -> NSRange {
        func position(_ location: Int) -> Int {
            let line = lines.last { $0.range.location <= location } ?? lines.first
            guard let line, location <= NSMaxRange(line.range) else { return builder.map(location) }
            return builder.map(max(location, line.contentRange.location))
        }
        let start = position(selection.location)
        let end = selection.length == 0 ? start : max(start, position(NSMaxRange(selection)))
        return NSRange(location: start, length: end - start)
    }

    private static func isBlank(_ range: NSRange, in string: NSString) -> Bool {
        trimWhitespace(range, in: string).length == 0
    }

    private static func trimWhitespace(_ range: NSRange, in string: NSString) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        while start < end, Char.isWhitespace(string.character(at: start)) { start += 1 }
        while end > start, Char.isWhitespace(string.character(at: end - 1)) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func run(of character: unichar, endingAt location: Int, in string: NSString, limit: NSRange) -> Int {
        var index = location
        while index > limit.location, string.character(at: index - 1) == character { index -= 1 }
        return location - index
    }

    private static func run(of character: unichar, startingAt location: Int, in string: NSString, limit: NSRange) -> Int {
        var index = location
        while index < NSMaxRange(limit), string.character(at: index) == character { index += 1 }
        return index - location
    }

    /// The word around a caret that has word characters on both sides.
    private static func wordRange(around location: Int, in string: NSString) -> NSRange? {
        func isWord(_ index: Int) -> Bool {
            guard index >= 0, index < string.length else { return false }
            let c = string.character(at: index)
            guard let scalar = UnicodeScalar(c) else { return true }  // surrogate halves: letters beyond the BMP
            return CharacterSet.alphanumerics.contains(scalar) || c == UInt16(UInt8(ascii: "'"))
        }
        guard isWord(location - 1), isWord(location) else { return nil }
        var start = location
        var end = location
        while isWord(start - 1) { start -= 1 }
        while isWord(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }
}
