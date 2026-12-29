import Foundation

/// The rules that keep a note's first line, its title, a level 1 heading.
///
/// The line starts with a mark, `#` and a space, that `MarkdownDocument` keeps through every
/// edit.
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

    /// `text` without leading blank lines, and without the heading or list marks
    /// and spaces that start its first line. Blank text stays as it is.
    private static func withoutBlockPrefix(_ text: String) -> String {
        let string = text as NSString
        var start = 0
        while start < string.length, Char.isWhitespace(string.character(at: start)) { start += 1 }
        guard start < string.length else { return text }

        let line = MarkdownParser.line(in: string, at: start)
        // A rule is only marks, and they would be gone.
        guard line.block != .rule else { return string.substring(from: start) }
        start = max(start, line.contentRange.location)
        while start < NSMaxRange(line.range), Char.isWhitespace(string.character(at: start)) { start += 1 }
        return string.substring(from: start)
    }
}
