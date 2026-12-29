import Foundation

/// The rules that keep a note's first line, its title, a level 1 heading.
///
/// The line starts with a mark, `#` and a space, that `MarkdownDocument` keeps through every
/// edit.
public enum TitleLine {
    static let mark = "# "

    /// `text` with a level 1 heading as its first line. Text that has one already
    /// is returned as it is. Otherwise the first line that isn't blank becomes the
    /// title, in place of whatever heading or list item it was. If `===` or `---`
    /// made it a heading, that line goes.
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
        let rest = MarkdownParser.canBeUnderlined(string, line.range) ? endOfUnderline(below: line, in: string) : nil
        start = max(start, line.contentRange.location)
        while start < NSMaxRange(line.range), Char.isWhitespace(string.character(at: start)) { start += 1 }
        guard let rest else { return string.substring(from: start) }
        let end = MarkdownParser.lineRange(in: string, at: start).end
        return string.substring(with: NSRange(start..<end)) + string.substring(from: rest)
    }

    /// Where the text goes on after the line that makes a heading of the one above it.
    private static func endOfUnderline(below line: MarkdownLine, in text: NSString) -> Int? {
        let next = MarkdownParser.lineRange(in: text, at: line.range.location).end
        guard next > NSMaxRange(line.range), next < text.length else { return nil }
        let underline = MarkdownParser.lineRange(in: text, at: next)
        let units = text.units(in: underline.contents)
        let quote = MarkdownParser.quote(length: units.count) { units[$0] }
        guard quote.depth == line.quoteDepth,
              MarkdownParser.underlineLevel(length: units.count - quote.length, { units[quote.length + $0] }) > 0
        else { return nil }
        return underline.end
    }
}
