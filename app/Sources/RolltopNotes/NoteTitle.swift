import Foundation
import RolltopEditor

/// A note's title is its title line, without Markdown marks. The body keeps the
/// whole Markdown source, title line included. The line is found as the editor
/// shows it (see `TitleLine`), also in a body that was stored without a heading.
public enum NoteTitle {
    /// The longest title, in characters. The vault's size limit counts the title
    /// and the body, so a very long first line mustn't count twice.
    public static let maxLength = 200

    /// The title for `body`, or an empty string if its title line has no text.
    public static func title(of body: String) -> String {
        let text = TitleLine.added(to: body) as NSString
        return visibleText(of: MarkdownParser.line(in: text, at: 0), in: text)
    }

    /// `body` with its title replaced by `title`, as a level 1 heading.
    public static func replacingTitle(of body: String, with title: String) -> String {
        let text = TitleLine.added(to: body) as NSString
        let line = MarkdownParser.line(in: text, at: 0)
        return text.replacingCharacters(in: line.contentRange, with: title)
    }

    /// `name` on one line, without surrounding spaces.
    static func singleLine(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The first `maxLength` characters of `singleLine`. Doesn't go through the rest, because
    /// the title is made with every save, and its line can be a megabyte long.
    private static func start(of text: String) -> String {
        var start = "", length = 0, hasSpace = false
        for character in text {
            if character.isWhitespace {
                hasSpace = length > 0
                continue
            }
            if hasSpace, length < maxLength {
                start.append(" ")
                length += 1
                hasSpace = false
            }
            guard length < maxLength else { break }
            start.append(character)
            length += 1
        }
        return start
    }

    private static func visibleText(of line: MarkdownLine, in text: NSString) -> String {
        var hidden = IndexSet()
        for inline in line.inlines {
            switch inline {
            case .emphasis(let emphasis):
                hidden.insert(integersIn: Range(emphasis.opening)!)
                hidden.insert(integersIn: Range(emphasis.closing)!)
            case .underline(let underline):
                hidden.insert(integersIn: Range(underline.opening)!)
                hidden.insert(integersIn: Range(underline.closing)!)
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
        var title = start(of: visible)
        while title.utf8.count > maxLength * 8 { title.removeLast() }
        return title
    }
}
