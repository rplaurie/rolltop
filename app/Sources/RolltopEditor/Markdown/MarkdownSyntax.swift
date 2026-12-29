import Foundation

// The Markdown subset Rolltop formats: headings, quotes, bulleted and numbered lists,
// rules, bold, italic, strikethrough, links, images as links, and code. Markdown has no
// underline, so that is the HTML `<u>text</u>`. Anything else, other HTML included, stays plain text.
//
// All ranges are UTF-16 `NSRange`s into the text that was parsed. Parsing is line by line:
// only a fenced block of code and an underlined heading span line breaks, and
// `MarkdownDocument` finds those. That keeps the work for each key local to the edited paragraph.
//
// Only what has text to show is formatting. The marks of `[](address)` or `<u></u>` would
// otherwise be somewhere that nobody can see, so they are plain text.

/// One line of a document, without its line break.
public struct MarkdownLine: Equatable, Sendable {
    /// The line's characters, excluding the trailing line break.
    public var range: NSRange
    /// The `> ` marks that the line starts with, one for each level.
    public var quote: NSRange
    public var quoteDepth: Int
    /// What the line is, inside of any quote.
    public var block: Block
    public var inlines: [MarkdownInline]

    public enum Block: Equatable, Sendable {
        case paragraph
        case heading(MarkdownHeading)
        case listItem(MarkdownListItem)
        /// `---`, `***` or `___`.
        case rule
    }

    public var heading: MarkdownHeading? {
        if case .heading(let heading) = block { return heading }
        return nil
    }

    public var listItem: MarkdownListItem? {
        if case .listItem(let item) = block { return item }
        return nil
    }

    /// The line's text, after any quote, heading or list marks.
    public var contentRange: NSRange {
        switch block {
        case .paragraph: return NSRange(location: NSMaxRange(quote), length: NSMaxRange(range) - NSMaxRange(quote))
        case .heading(let heading): return heading.content
        case .listItem(let item): return item.content
        case .rule: return NSRange(location: NSMaxRange(range), length: 0)
        }
    }
}

public struct MarkdownHeading: Equatable, Sendable {
    /// 1 to 6.
    public var level: Int
    /// The hashes and the space after them.
    public var marker: NSRange
    public var content: NSRange
}

public struct MarkdownListItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// `-`, `*` or `+`.
        case bullet(Character)
        /// A number followed by `.` or `)`.
        case ordered(number: Int, delimiter: Character)
    }

    public var kind: Kind
    /// Spaces or tabs before the marker.
    public var indent: NSRange
    /// The bullet character, or the number and its delimiter.
    public var marker: NSRange
    /// Everything from the indent to the content: indent, marker and one space.
    public var prefix: NSRange
    public var content: NSRange

    public var isOrdered: Bool {
        if case .ordered = kind { return true }
        return false
    }
}

public enum MarkdownInline: Equatable, Sendable {
    case emphasis(MarkdownEmphasis)
    case strikethrough(MarkdownStrikethrough)
    case underline(MarkdownUnderline)
    case link(MarkdownLink)
    case code(MarkdownCode)
    /// A backslash escaping the punctuation character after it.
    case escape(NSRange)
}

public struct MarkdownEmphasis: Equatable, Sendable {
    /// `**bold**` or `__bold__` when true, `*italic*` or `_italic_` when false.
    public var strong: Bool
    public var opening: NSRange
    public var content: NSRange
    public var closing: NSRange

    /// Delimiters and content together.
    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}

/// `~~struck through~~`.
public struct MarkdownStrikethrough: Equatable, Sendable {
    public var opening: NSRange
    public var content: NSRange
    public var closing: NSRange

    /// Tildes and content together.
    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}

/// `<u>underlined</u>`.
public struct MarkdownUnderline: Equatable, Sendable {
    public var opening: NSRange
    public var content: NSRange
    public var closing: NSRange

    /// Tags and content together.
    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}

/// `` `code` ``. Everything in it is literal.
public struct MarkdownCode: Equatable, Sendable {
    /// The backticks, and the space after them that sets off a backtick in the code.
    public var opening: NSRange
    public var content: NSRange
    public var closing: NSRange

    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}

/// The tags around underlined text. They are read in either case.
enum UnderlineTag {
    static let opening = "<u>"
    static let closing = "</u>"

    /// The tag that starts at `index`. `characterAt` gives nil outside the text to look in.
    static func tag(at index: Int, characterAt: (Int) -> unichar?) -> (range: NSRange, isClosing: Bool)? {
        guard characterAt(index) == Char.lessThan else { return nil }
        let isClosing = characterAt(index + 1) == Char.slash
        let letter = index + (isClosing ? 2 : 1)
        guard let c = characterAt(letter), c == Char.lowercaseU || c == Char.uppercaseU,
              characterAt(letter + 1) == Char.greaterThan
        else { return nil }
        return (NSRange(location: index, length: letter + 2 - index), isClosing)
    }
}

public struct MarkdownLink: Equatable, Sendable {
    /// The `[`, or `![` of an image.
    public var opening: NSRange
    /// The link text between the brackets.
    public var text: NSRange
    /// `](destination "title")`.
    public var closing: NSRange
    /// The destination's characters, without angle brackets.
    public var destinationRange: NSRange
    public var destination: String

    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}
