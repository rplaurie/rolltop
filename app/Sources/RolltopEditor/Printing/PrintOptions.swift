import AppKit

/// What the user can choose about printed pages. It is saved in the user's settings, so don't
/// change the raw values.
public struct PrintOptions: Equatable, Sendable {
    public enum Title: String, CaseIterable, Sendable {
        case off
        /// As the text's first heading.
        case firstPage
        /// Small, at the top of all pages.
        case header
    }

    public enum Alignment: String, CaseIterable, Sendable {
        case left, center, right
    }

    public enum Edge: String, CaseIterable, Sendable {
        case header, footer
    }

    public var title = Title.firstPage
    public var hasPageNumbers = true
    public var numberAlignment = Alignment.center
    public var numberEdge = Edge.footer

    public init(
        title: Title = .firstPage, hasPageNumbers: Bool = true, numberAlignment: Alignment = .center, numberEdge: Edge = .footer
    ) {
        self.title = title
        self.hasPageNumbers = hasPageNumbers
        self.numberAlignment = numberAlignment
        self.numberEdge = numberEdge
    }
}

/// The sheet of paper, in points.
public struct PrintPaper: Equatable, Sendable {
    public struct Edges: Equatable, Sendable {
        public var top, left, bottom, right: CGFloat

        public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
            (self.top, self.left, self.bottom, self.right) = (top, left, bottom, right)
        }

        /// The same on every side.
        public init(_ all: CGFloat) { self.init(top: all, left: all, bottom: all, right: all) }
    }

    public var size: CGSize
    public var margins: Edges
    /// Where the printer can't print.
    public var unprintable: Edges

    public init(size: CGSize, margins: Edges, unprintable: Edges = Edges()) {
        self.size = size
        self.margins = margins
        self.unprintable = unprintable
    }
}

/// A note or letter to print.
public struct PrintedText: Equatable, Sendable {
    /// Without marks, for the header.
    public var title: String
    /// What is above a letter's text, such as "From: Ben".
    public var facts: [String]
    public var markdown: String
    /// Whether the first line is a title whatever it is, as in a note. A letter has a title only
    /// if it starts with a heading.
    public var hasTitle: Bool
    public var typeface: EditorFont
    /// The size on paper.
    public var textSize: CGFloat
    /// As in `EditorStyle`.
    public var paragraphSpacing: CGFloat

    /// The text as it looks with `style` on screen. The size follows the one on screen, within
    /// what suits paper.
    public init(title: String, facts: [String] = [], markdown: String, hasTitle: Bool = true, style: EditorStyle) {
        self.title = title
        self.facts = facts
        self.markdown = markdown
        self.hasTitle = hasTitle
        typeface = style.typeface
        textSize = Self.textSize(for: style.textSize)
        paragraphSpacing = style.paragraphSpacing
    }

    /// 11 points for the standard size.
    static func textSize(for screenSize: CGFloat) -> CGFloat {
        min(max((screenSize * 11 / 17 * 2).rounded() / 2, 9), 16)
    }

    /// Black on white, whatever the theme.
    var style: EditorStyle {
        EditorStyle(
            typeface: typeface, textSize: textSize, textColor: .black, syntaxColor: .black, quoteColor: .black,
            quoteBarColor: NSColor(white: 0.6, alpha: 1), ruleColor: NSColor(white: 0.6, alpha: 1),
            codeBackgroundColor: NSColor(white: 0.93, alpha: 1), linkColor: .black, linkUnderlineColor: NSColor(white: 0.6, alpha: 1),
            backgroundColor: .white, lineHeight: 1.45, paragraphSpacing: paragraphSpacing
        )
    }
}
