import Foundation
import RolltopCore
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
        shortened(MarkdownText.firstLine(of: TitleLine.added(to: body)))
    }

    /// The start of `text` on one line, with no more than `maxLength` characters.
    static func shortened(_ text: String) -> String {
        var start = start(of: text)
        // A character can be many bytes long, so bound the bytes as well.
        while start.utf8.count > maxLength * 8 { start.removeLast() }
        return start
    }

    /// `body` with its title replaced by `title`, as a level 1 heading. Characters in `title`
    /// that would be Markdown stay as they are on screen.
    public static func replacingTitle(of body: String, with title: String) -> String {
        MarkdownText.replacingFirstLine(of: TitleLine.added(to: body), with: title)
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
}

/// Reads titles for the vault, which shows those that an older version stored with marks as
/// they are made now, and the start of letters without one. The vault asks from several threads.
final class NoteTitleReader: TitleReader {
    func title(start: String) -> String {
        // The vault can ask for thousands in one call.
        autoreleasepool { NoteTitle.title(of: start) }
    }

    func preview(start: String) -> String {
        autoreleasepool { LetterTitle.preview(of: start) }
    }
}
