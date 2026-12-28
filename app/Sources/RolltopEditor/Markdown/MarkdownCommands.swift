import Foundation

/// A formatting command from the toolbar or a shortcut.
public enum EditorCommand: Hashable, Sendable {
    case bold
    case italic
    case link
    /// 1 to 3 for a heading, 0 for body text.
    case heading(Int)
    case bulletList
    case numberedList
}

/// The editing logic behind the toolbar, shortcuts and Enter key. Each
/// function reads the Markdown source and a UTF-16 selection and returns the
/// edit to apply, or nil when there's nothing to do.
public enum MarkdownCommands {
    /// With `hasTitle`, the first line is a `TitleLine`: it takes bold, italic and
    /// links, but heading levels and lists apply only to the lines below it.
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
        case .bold: return toggleEmphasis(strong: true, in: text, selection: selection)
        case .italic: return toggleEmphasis(strong: false, in: text, selection: selection)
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
        case .bold, .italic, .link:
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

    // MARK: - Bold and italic

    /// Bold (`**`) when `strong`, italic (`*`) otherwise.
    ///
    /// - Inside existing emphasis of that kind: removes its delimiters.
    /// - A selection: wraps it, per line, without the surrounding spaces.
    /// - A caret inside a word: wraps the word.
    /// - A caret elsewhere: inserts a delimiter pair around the caret, or
    ///   removes an empty pair the caret sits in.
    public static func toggleEmphasis(strong: Bool, in text: String, selection: NSRange) -> TextEdit? {
        let string = text as NSString
        let delimiter = strong ? "**" : "*"
        let delimiterLength = delimiter.count
        var builder = EditBuilder(string)

        func enclosing(_ range: NSRange, in line: MarkdownLine) -> MarkdownEmphasis? {
            line.inlines
                .compactMap { if case .emphasis(let e) = $0, e.strong == strong, e.range.contains(range) { e } else { nil } }
                .min { $0.range.length < $1.range.length }
        }

        func removeDelimiters(_ emphasis: MarkdownEmphasis) {
            builder.replace(emphasis.opening, with: "")
            builder.replace(emphasis.closing, with: "")
        }

        if selection.length == 0 {
            let line = MarkdownParser.line(in: string, at: selection.location)
            if let emphasis = enclosing(selection, in: line) {
                removeDelimiters(emphasis)
                let caret = builder.map(emphasis.content.clamp(selection.location))
                return builder.build(selection: NSRange(location: caret, length: 0))
            }
            let before = run(of: Char.asterisk, endingAt: selection.location, in: string, limit: line.range)
            let after = run(of: Char.asterisk, startingAt: selection.location, in: string, limit: line.range)
            if before == delimiterLength && after == delimiterLength {
                builder.replace(NSRange(location: selection.location - before, length: before + after), with: "")
                return builder.build(selection: NSRange(location: selection.location - before, length: 0))
            }
            if let word = wordRange(around: selection.location, in: string) {
                builder.insert(delimiter, at: word.location)
                builder.insert(delimiter, at: NSMaxRange(word))
                return builder.build(selection: NSRange(location: selection.location + delimiterLength, length: 0))
            }
            builder.insert(delimiter + delimiter, at: selection.location)
            return builder.build(selection: NSRange(location: selection.location + delimiterLength, length: 0))
        }

        // One segment per line, without block prefixes or surrounding whitespace.
        let lines = MarkdownParser.parse(string, in: linesRange(for: selection, in: string))
        var segments: [(range: NSRange, line: MarkdownLine)] = []
        for line in lines {
            let part = NSIntersectionRange(line.contentRange, selection)
            guard part.length > 0 else { continue }
            let trimmed = trimWhitespace(part, in: string)
            if trimmed.length > 0 { segments.append((trimmed, line)) }
        }
        guard !segments.isEmpty else { return nil }

        let enclosingAll = segments.compactMap { enclosing($0.range, in: $0.line) }
        if enclosingAll.count == segments.count {
            var removed = Set<Int>()
            for emphasis in enclosingAll where removed.insert(emphasis.opening.location).inserted {
                removeDelimiters(emphasis)
            }
            let start = builder.map(enclosingAll.first!.content.clamp(selection.location))
            let end = builder.map(enclosingAll.last!.content.clamp(NSMaxRange(selection)), afterInsertions: false)
            return builder.build(selection: NSRange(location: start, length: max(0, end - start)))
        }

        for segment in segments {
            // Emphasis of the same kind inside the selection would nest; drop it.
            for inline in segment.line.inlines {
                if case .emphasis(let e) = inline, e.strong == strong, segment.range.contains(e.range) {
                    removeDelimiters(e)
                }
            }
            builder.insert(delimiter, at: segment.range.location)
            builder.insert(delimiter, at: NSMaxRange(segment.range))
        }
        let start = builder.map(segments.first!.range.location)
        let end = builder.map(NSMaxRange(segments.last!.range), afterInsertions: false)
        return builder.build(selection: NSRange(location: start, length: end - start))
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
        let line = MarkdownParser.line(in: string, at: selection.location)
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
