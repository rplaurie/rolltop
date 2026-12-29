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

/// A part of a line in which all characters look the same.
struct MarkdownStyleRun: Equatable {
    struct Style: Hashable {
        var isBold = false
        var isItalic = false
        var isUnderlined = false
        var isSyntax = false
        /// Of the link that the characters are the text of.
        var destination: String?
    }

    var range: NSRange
    var style: Style
}

extension MarkdownLine {
    /// The inline styles of `styleSpans` as parts that don't overlap, from the start to the end.
    /// Leaves out the parts without any.
    var styleRuns: [MarkdownStyleRun] {
        var edges: [(location: Int, change: Int, style: MarkdownStyleSpan.Style)] = []
        for span in styleSpans where span.range.length > 0 {
            switch span.style {
            case .heading, .listItem: continue
            case .bold, .italic, .underline, .link, .syntax: break
            }
            edges.append((span.range.location, 1, span.style))
            edges.append((NSMaxRange(span.range), -1, span.style))
        }
        edges.sort { $0.location < $1.location }

        var runs: [MarkdownStyleRun] = []
        var bold = 0, italic = 0, underline = 0, syntax = 0, link = 0
        var destination: String?
        var start = 0
        for edge in edges {
            if edge.location > start {
                if bold + italic + underline + syntax + link > 0 {
                    runs.append(MarkdownStyleRun(
                        range: NSRange(location: start, length: edge.location - start),
                        style: .init(
                            isBold: bold > 0, isItalic: italic > 0, isUnderlined: underline > 0, isSyntax: syntax > 0,
                            destination: link > 0 ? destination : nil
                        )
                    ))
                }
                start = edge.location
            }
            switch edge.style {
            case .heading, .listItem: break
            case .bold: bold += edge.change
            case .italic: italic += edge.change
            case .underline: underline += edge.change
            case .syntax: syntax += edge.change
            case .link(let new):
                // Links don't nest, but one can start where another ends.
                link += edge.change
                if edge.change > 0 { destination = new }
            }
        }
        return runs
    }
}
