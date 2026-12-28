import Foundation

/// The rules that keep a note's first line, its title, a level 1 heading.
///
/// The line starts with a mark, `#` and a space, that no edit may touch. An edit
/// that would is changed before it's applied, not repaired afterwards, so it
/// stays a single undo step. Ranges are UTF-16.
public enum TitleLine {
    static let mark = "# "

    /// `text` with a level 1 heading as its first line. Text that has one already
    /// is returned as it is. Otherwise the first line that isn't blank becomes the
    /// title, in place of whatever heading or list item it was.
    public static func added(to text: String) -> String {
        markLength(in: text as NSString) > 0 ? text : mark + withoutBlockPrefix(text)
    }

    /// The length of the mark, or 0 if the first line isn't a title.
    static func markLength(in text: NSString) -> Int {
        let length = (mark as NSString).length
        guard text.length >= length, text.character(at: 0) == Char.hash, Char.isSpaceOrTab(text.character(at: 1)) else { return 0 }
        return length
    }

    /// The part of `range` after the mark. A range inside the mark becomes the
    /// place just after it.
    static func afterMark(_ range: NSRange, in text: NSString) -> NSRange {
        let length = markLength(in: text)
        let start = max(range.location, length)
        return NSRange(location: start, length: max(NSMaxRange(range), length) - start)
    }

    /// Pastes `markdown` over `range`. At the start of the title, the pasted text's
    /// first line becomes the title, so its own heading or list marks go.
    static func paste(_ markdown: String, over range: NSRange, in text: NSString) -> TextEdit {
        let target = afterMark(range, in: text)
        let pasted = target.location == markLength(in: text) ? withoutBlockPrefix(markdown) : markdown
        let caret = target.location + (pasted as NSString).length
        return TextEdit(range: target, replacement: pasted, selection: NSRange(location: caret, length: 0))
    }

    /// Whether an edit leaves the mark alone.
    enum Verdict: Equatable {
        case allowed
        /// Make this edit instead.
        case changed(TextEdit)
        /// Only the mark would change.
        case refused
    }

    /// Checks an edit that replaces each of `ranges` with the string at the same
    /// position in `replacements`.
    static func check(replacing ranges: [NSRange], with replacements: [String], in text: NSString) -> Verdict {
        let markLength = markLength(in: text)
        guard ranges.contains(where: { $0.location < markLength }) else { return .allowed }
        var builder = EditBuilder(text)
        var end = markLength
        for (range, replacement) in zip(ranges, replacements) {
            if range.location >= markLength {
                builder.replace(range, with: replacement)
            } else if range.length == 0 || NSMaxRange(range) > markLength {
                builder.replace(afterMark(range, in: text), with: withoutBlockPrefix(replacement))
            } else {
                continue
            }
            end = max(end, NSMaxRange(range))
        }
        let caret = NSRange(location: builder.map(end), length: 0)
        return builder.build(selection: caret).map(Verdict.changed) ?? .refused
    }

    /// `text` without leading blank lines, and without the heading or list marks
    /// and spaces that start its first line. Blank text stays as it is.
    private static func withoutBlockPrefix(_ text: String) -> String {
        let string = text as NSString
        var start = 0
        while start < string.length, Char.isWhitespace(string.character(at: start)) { start += 1 }
        guard start < string.length else { return text }

        let line = MarkdownParser.line(in: string, at: start)
        start = max(start, line.contentRange.location)
        // The editor has three heading levels, but Markdown has six.
        var hashes = start
        while hashes < NSMaxRange(line.range), string.character(at: hashes) == Char.hash { hashes += 1 }
        if line.block == .paragraph, (4...6).contains(hashes - start),
           hashes == NSMaxRange(line.range) || Char.isSpaceOrTab(string.character(at: hashes)) {
            start = hashes
        }
        while start < NSMaxRange(line.range), Char.isWhitespace(string.character(at: start)) { start += 1 }
        return string.substring(from: start)
    }
}
