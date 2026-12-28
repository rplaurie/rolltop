import Foundation
import RolltopEditor

/// A note's title is its first non-empty line, without Markdown marks. The body
/// keeps the whole Markdown source, title line included.
public enum NoteTitle {
    /// The longest title, in characters. The vault's size limit counts the title
    /// and the body, so a very long first line mustn't count twice.
    public static let maxLength = 200

    /// The title for `body`, or an empty string if no line has any text.
    public static func title(of body: String) -> String {
        let text = body as NSString
        return titleLine(in: text).map { visibleText(of: $0, in: text) } ?? ""
    }

    /// `body` with its title replaced by `title`. A heading or list marker on the
    /// title line stays.
    public static func replacingTitle(of body: String, with title: String) -> String {
        let text = body as NSString
        guard let line = titleLine(in: text) else { return title + body }
        return text.replacingCharacters(in: line.contentRange, with: title)
    }

    /// `name` on one line, without surrounding spaces.
    static func singleLine(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func titleLine(in text: NSString) -> MarkdownLine? {
        var location = 0
        while location < text.length {
            let paragraph = text.paragraphRange(for: NSRange(location: location, length: 0))
            let line = MarkdownParser.line(in: text, at: location)
            if !visibleText(of: line, in: text).isEmpty { return line }
            location = NSMaxRange(paragraph)
        }
        return nil
    }

    private static func visibleText(of line: MarkdownLine, in text: NSString) -> String {
        var hidden = IndexSet()
        for inline in line.inlines {
            switch inline {
            case .emphasis(let emphasis):
                hidden.insert(integersIn: Range(emphasis.opening)!)
                hidden.insert(integersIn: Range(emphasis.closing)!)
            case .link(let link):
                hidden.insert(integersIn: Range(link.opening)!)
                hidden.insert(integersIn: Range(link.closing)!)
            case .escape(let range):
                hidden.insert(integersIn: Range(range)!)
            }
        }
        var visible = ""
        for range in IndexSet(integersIn: Range(line.contentRange)!).subtracting(hidden).rangeView {
            visible += text.substring(with: NSRange(range))
        }
        // A character can be many bytes long, so bound the bytes as well.
        var title = String(singleLine(visible).prefix(maxLength))
        while title.utf8.count > maxLength * 8 { title.removeLast() }
        return title
    }
}
