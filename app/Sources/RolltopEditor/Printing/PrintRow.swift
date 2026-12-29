import AppKit
import CoreText

extension NSAttributedString.Key {
    /// A `CGColor` behind text. Core Text would draw its own key upside down, because y goes down
    /// on the page.
    static let printedBackground = NSAttributedString.Key("RolltopPrintedBackground")
    static let printedColor = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
}

/// A row of a `MarkdownDocument`, ready for Core Text. Its objects never change, so it can be
/// read on any thread.
struct PrintRow: @unchecked Sendable {
    typealias Attributes = [NSAttributedString.Key: Any]

    enum Kind {
        case text, heading, code, rule
    }

    var kind: Kind
    /// Without its line break. Its colours are for Core Text.
    var text: NSAttributedString
    var font: NSFont
    var paragraph: NSParagraphStyle
    var decoration: RowDecoration?
    /// Whether it starts on the right, as Arabic does. Its indents and bars are there, too.
    var isRightToLeft: Bool

    /// Whether it's only space between others, which the top of a page doesn't need.
    var isSpace: Bool { kind == .text && text.length == 0 && decoration == nil }

    /// Whether it is the first and the last row of a block of code.
    var codeEnds: (isFirst: Bool, isLast: Bool) {
        if case .code(let isFirst, let isLast) = decoration?.kind { return (isFirst, isLast) }
        return (false, false)
    }

    var quoteDepth: Int { decoration?.quoteDepth ?? 0 }

    /// The rows of `markdown`. With `hasTitle`, its first line is a title.
    static func rows(of markdown: String, hasTitle: Bool, style: EditorStyle) -> [PrintRow] {
        let document = MarkdownDocument(hasTitle ? TitleLine.added(to: markdown) : markdown, hasTitle: hasTitle)
        let shown = document.shownText
        let looks = Looks(style)
        var rows: [PrintRow] = []
        rows.reserveCapacity(document.rows.count)
        // Most rows look the same, so this keeps what they need. `looks` makes a new look if it
        // has too many, so the look itself has to stay too.
        var known: [ObjectIdentifier: (look: Looks.RowLook, left: Attributes, right: Attributes)] = [:]
        document.forEachRow(in: NSRange(location: 0, length: shown.length)) { range, block, line in
            let look = looks.look(of: block)
            // The placeholder isn't text.
            let contents = withoutLineBreak(NSRange(range.location..<min(NSMaxRange(range), document.shownLength)), in: shown)
            let isRightToLeft = isRightToLeft(contents, in: shown)
            let attributes = known[ObjectIdentifier(look)] ?? {
                let font = look.attributes[.font]
                let new = (
                    look: look, left: printed(look.attributes, direction(isRightToLeft: false, font: font)),
                    right: printed(look.attributes, direction(isRightToLeft: true, font: font))
                )
                known[ObjectIdentifier(look)] = new
                return new
            }()
            let base = isRightToLeft ? attributes.right : attributes.left
            let string = shown.substring(with: contents)
            var text = NSAttributedString(string: string, attributes: base)
            if let line {
                let styledText = NSMutableAttributedString(attributedString: text)
                var index = 0
                while index < line.count {
                    let run = line.styles[index]
                    var next = index + 1
                    while next < line.count, line.styles[next] == run { next += 1 }
                    if run != .plain, let styled = looks.look(of: run, in: line, on: look) as? Attributes {
                        let direction = base[.paragraphStyle] as! NSParagraphStyle
                        styledText.setAttributes(printed(styled, direction), range: NSRange(location: index, length: next - index))
                    }
                    index = next
                }
                text = styledText
            }
            let kind: Kind = switch block.kind {
            case .heading: .heading
            case .code: .code
            case .rule: .rule
            default: .text
            }
            rows.append(PrintRow(kind: kind, text: text, look.attributes, isRightToLeft: isRightToLeft))
        }
        return rows
    }

    /// Lines above a letter's text, with a rule under them.
    static func rows(ofFacts facts: [String], style: EditorStyle) -> [PrintRow] {
        if facts.isEmpty { return [] }
        let looks = Looks(style)
        let rows = facts.map { fact in
            let look = looks.look(of: .paragraph).attributes
            let direction = direction(isRightToLeft: false, font: look[.font])
            return PrintRow(kind: .text, text: NSAttributedString(string: fact, attributes: printed(look, direction)), look, isRightToLeft: false)
        }
        let rule = looks.look(of: MarkdownDocument.Block(kind: .rule)).attributes
        return rows + [PrintRow(kind: .rule, text: NSAttributedString(), rule, isRightToLeft: false)]
    }

    private init(kind: Kind, text: NSAttributedString, _ look: Attributes, isRightToLeft: Bool) {
        self.kind = kind
        self.text = text
        font = look[.font] as! NSFont
        paragraph = look[.paragraphStyle] as! NSParagraphStyle
        decoration = look[.rowDecoration] as? RowDecoration
        self.isRightToLeft = isRightToLeft
    }

    private static func withoutLineBreak(_ range: NSRange, in text: NSString) -> NSRange {
        var end = NSMaxRange(range)
        while end > range.location, [Char.lineFeed, Char.carriageReturn, Char.paragraphSeparator].contains(text.character(at: end - 1)) { end -= 1 }
        return NSRange(range.location..<end)
    }

    // MARK: Attributes

    /// The editor's attributes in the form that Core Text draws.
    private static func printed(
        _ look: Attributes, _ direction: NSParagraphStyle
    ) -> Attributes {
        var attributes = look
        attributes[.rowDecoration] = nil
        attributes[.markdownLinkDestination] = nil
        attributes[.paragraphStyle] = direction
        attributes[.foregroundColor] = nil
        attributes[.printedColor] = (look[.foregroundColor] as? NSColor)?.cgColor
        attributes[.underlineColor] = (look[.underlineColor] as? NSColor)?.cgColor
        attributes[.backgroundColor] = nil
        attributes[.printedBackground] = (look[.backgroundColor] as? NSColor)?.cgColor
        return attributes
    }

    /// Core Text only gets the direction and the tabs. The indents are the page's.
    private static func direction(isRightToLeft: Bool, font: Any?) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = isRightToLeft ? .rightToLeft : .leftToRight
        paragraph.tabStops = []
        // As wide as four spaces, which code relies on.
        let space = (font as? NSFont).map { (" " as NSString).size(withAttributes: [.font: $0]).width } ?? 0
        paragraph.defaultTabInterval = max(space, 1) * 4
        return paragraph
    }

    /// Whether the first letter is one that is written to the left. Looks only at the start.
    private static func isRightToLeft(_ range: NSRange, in text: NSString) -> Bool {
        let start = text.substring(with: NSRange(location: range.location, length: min(range.length, 200)))
        guard let letter = start.unicodeScalars.first(where: \.properties.isAlphabetic) else { return false }
        switch letter.value {
        case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
        default: return false
        }
    }
}
