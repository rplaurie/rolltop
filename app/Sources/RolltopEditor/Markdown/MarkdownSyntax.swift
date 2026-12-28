import Foundation

// The Markdown subset Rolltop styles: headings (# to ###), bold, italic, links,
// and bulleted and numbered lists. Markdown has no underline, so that is the
// HTML `<u>text</u>`. Anything else, other HTML included, stays plain text.
//
// All ranges are UTF-16 `NSRange`s into the whole document, so they apply
// directly to an `NSTextStorage`. Parsing is line by line: no construct spans
// a line break, which keeps restyling local to the edited paragraph.

/// One line of a document, without its line break.
public struct MarkdownLine: Equatable, Sendable {
    /// The line's characters, excluding the trailing line break.
    public var range: NSRange
    public var block: Block
    public var inlines: [MarkdownInline]

    public enum Block: Equatable, Sendable {
        case paragraph
        case heading(MarkdownHeading)
        case listItem(MarkdownListItem)
    }

    public var heading: MarkdownHeading? {
        if case .heading(let heading) = block { return heading }
        return nil
    }

    public var listItem: MarkdownListItem? {
        if case .listItem(let item) = block { return item }
        return nil
    }

    /// Where the line's text starts after any heading or list prefix.
    public var contentRange: NSRange {
        switch block {
        case .paragraph: return range
        case .heading(let heading): return heading.content
        case .listItem(let item): return item.content
        }
    }
}

public struct MarkdownHeading: Equatable, Sendable {
    /// 1, 2 or 3.
    public var level: Int
    /// The hashes and the spaces after them.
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
    /// Leading spaces or tabs.
    public var indent: NSRange
    /// The bullet character, or the number and its delimiter.
    public var marker: NSRange
    /// Everything from the line start to the content: indent, marker and spaces.
    public var prefix: NSRange
    public var content: NSRange

    public var isOrdered: Bool {
        if case .ordered = kind { return true }
        return false
    }
}

public enum MarkdownInline: Equatable, Sendable {
    case emphasis(MarkdownEmphasis)
    case underline(MarkdownUnderline)
    case link(MarkdownLink)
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

/// `<u>underlined</u>`.
public struct MarkdownUnderline: Equatable, Sendable {
    public var opening: NSRange
    public var content: NSRange
    public var closing: NSRange

    /// Tags and content together.
    public var range: NSRange { NSRange(location: opening.location, length: NSMaxRange(closing) - opening.location) }
}

/// The tags around underlined text. They are read in either case.
enum UnderlineTag {
    static let opening = "<u>"
    static let closing = "</u>"

    /// The tag that starts at `index` and ends by `end`.
    static func tag(at index: Int, in text: NSString, end: Int) -> (range: NSRange, isClosing: Bool)? {
        guard index < end, text.character(at: index) == Char.lessThan else { return nil }
        for (tag, isClosing) in [(opening, false), (closing, true)] {
            let range = NSRange(location: index, length: (tag as NSString).length)
            if NSMaxRange(range) <= end, text.substring(with: range).lowercased() == tag { return (range, isClosing) }
        }
        return nil
    }
}

public struct MarkdownLink: Equatable, Sendable {
    /// The `[`.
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

/// A flat styling instruction for the view.
public struct MarkdownStyleSpan: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case heading(level: Int)
        /// A whole list line. `prefixLength` is the UTF-16 length of the
        /// indent, marker and spaces, for a hanging indent.
        case listItem(prefixLength: Int)
        case bold
        case italic
        case underline
        case link(destination: String)
        /// Markdown syntax characters, shown dimmed.
        case syntax
    }

    public var range: NSRange
    public var style: Style

    public init(_ style: Style, _ range: NSRange) {
        self.range = range
        self.style = style
    }
}

extension MarkdownLine {
    /// Styling spans in application order: block styles first, then inline
    /// styles, then underlines, which change how a link's line looks, then
    /// syntax marks.
    public var styleSpans: [MarkdownStyleSpan] {
        var blocks: [MarkdownStyleSpan] = []
        var inline: [MarkdownStyleSpan] = []
        var underlines: [MarkdownStyleSpan] = []
        var syntax: [MarkdownStyleSpan] = []

        switch block {
        case .paragraph:
            break
        case .heading(let heading):
            blocks.append(.init(.heading(level: heading.level), range))
            syntax.append(.init(.syntax, heading.marker))
        case .listItem(let item):
            blocks.append(.init(.listItem(prefixLength: item.prefix.length), range))
            syntax.append(.init(.syntax, item.marker))
        }

        for element in inlines {
            switch element {
            case .emphasis(let emphasis):
                inline.append(.init(emphasis.strong ? .bold : .italic, emphasis.content))
                syntax.append(.init(.syntax, emphasis.opening))
                syntax.append(.init(.syntax, emphasis.closing))
            case .underline(let underline):
                underlines.append(.init(.underline, underline.content))
                syntax.append(.init(.syntax, underline.opening))
                syntax.append(.init(.syntax, underline.closing))
            case .link(let link):
                inline.append(.init(.link(destination: link.destination), link.text))
                syntax.append(.init(.syntax, link.opening))
                syntax.append(.init(.syntax, link.closing))
            case .escape(let range):
                syntax.append(.init(.syntax, range))
            }
        }
        return blocks + inline + underlines + syntax.filter { $0.range.length > 0 }
    }
}
