import AppKit

/// Turns Markdown into text without marks, outside of the editor: for copying, printing and
/// titles.
public enum MarkdownText {
    public enum Purpose: Sendable {
        /// For the user's own eyes, in the colours of the style.
        case display
        /// For other apps, which have their own colours and page width.
        case pasteboard
    }

    /// `markdown` as formatted text. Bullets and numbers are characters in it, because nothing
    /// draws them outside of the editor. A rule is a row of dashes.
    public static func attributedString(
        for markdown: String, style: EditorStyle, purpose: Purpose = .display
    ) -> NSAttributedString {
        let document = MarkdownDocument(markdown)
        let shown = document.shownText
        let looks = Looks(style)
        let text = NSMutableAttributedString()
        document.forEachRow(in: NSRange(location: 0, length: shown.length)) { range, block, line in
            let row = NSMutableAttributedString()
            let look = looks.look(of: block)
            // The placeholder isn't text.
            let contents = shown.substring(with: NSRange(range.location..<min(NSMaxRange(range), document.shownLength)))
            let attributes = plain(look.attributes, block, style)
            switch block.kind {
            case .item(let marker, _): row.append(NSAttributedString(string: "\(marker)\t", attributes: attributes))
            case .rule: row.append(NSAttributedString(string: "———", attributes: attributes))
            default: break
            }
            let start = row.length
            row.append(NSAttributedString(string: contents, attributes: attributes))
            if let line {
                var index = 0
                while index < line.count {
                    let run = line.styles[index]
                    var next = index + 1
                    while next < line.count, line.styles[next] == run { next += 1 }
                    if run != .plain {
                        var styled = looks.look(of: run, in: line, on: look) as! [NSAttributedString.Key: Any]
                        styled[.paragraphStyle] = attributes[.paragraphStyle]
                        styled[.rowDecoration] = nil
                        if let address = styled.removeValue(forKey: .markdownLinkDestination) as? String {
                            styled[.link] = LinkPolicy.openableURL(for: address)
                        }
                        row.setAttributes(styled, range: NSRange(location: start + index, length: next - index))
                    }
                    index = next
                }
            }
            text.append(row)
        }
        if purpose == .pasteboard {
            // The theme's colours could be unreadable elsewhere.
            for key in [NSAttributedString.Key.foregroundColor, .backgroundColor, .underlineColor] {
                text.removeAttribute(key, range: NSRange(location: 0, length: text.length))
            }
        }
        return text
    }

    /// `markdown` without any marks, as plain text. List items have their bullet or number.
    public static func plainText(of markdown: String) -> String {
        let document = MarkdownDocument(markdown)
        let shown = document.shownText
        var text = ""
        document.forEachRow(in: NSRange(location: 0, length: shown.length)) { range, block, _ in
            if case .item(let marker, _) = block.kind { text += marker + " " }
            text += shown.substring(with: NSRange(range.location..<min(NSMaxRange(range), document.shownLength)))
        }
        return text
    }

    /// The text of the first line, without marks.
    public static func firstLine(of markdown: String) -> String {
        let text = markdown as NSString
        let line = MarkdownDocument.line(MarkdownParser.line(in: text, at: 0), in: text).text
        return NSString(units: line.units) as String
    }

    /// The heading that `markdown` starts with, without marks. Nil if its first line that isn't
    /// blank is something else.
    public static func openingHeading(of markdown: String) -> String? {
        let text = markdown as NSString
        var start = 0
        while start < text.length, Char.isWhitespace(text.character(at: start)) { start += 1 }
        guard start < text.length else { return nil }
        let line = MarkdownParser.line(in: text, at: start)
        guard line.quoteDepth == 0 else { return nil }
        if case .heading = line.block {} else {
            guard MarkdownParser.canBeUnderlined(text, line.range), TitleLine.endOfUnderline(below: line, in: text) != nil else { return nil }
        }
        return NSString(units: MarkdownDocument.line(line, in: text).text.units) as String
    }

    /// The text of `markdown` with spaces for line breaks, and without bullets and numbers.
    public static func summary(of markdown: String) -> String {
        let document = MarkdownDocument(markdown)
        let shown = document.shownText
        var texts: [String] = [], row = 0
        document.forEachRow(in: NSRange(location: 0, length: shown.length)) { range, _, _ in
            defer { row += 1 }
            // It would show its marks.
            if document.rows[row].isLooseFence { return }
            texts.append(shown.substring(with: NSRange(range.location..<min(NSMaxRange(range), document.shownLength))))
        }
        return texts.joined(separator: " ")
    }

    /// `markdown` with other text in its first line, shown as `text` is. The line stays a heading.
    public static func replacingFirstLine(of markdown: String, with text: String) -> String {
        let source = markdown as NSString
        let line = MarkdownParser.line(in: source, at: 0).range
        let document = MarkdownDocument(source.substring(with: line), hasTitle: true)
        guard let edit = document.edit(replacing: NSRange(location: 0, length: document.shownLength), with: Array(text.utf16)) else { return markdown }
        _ = document.apply(edit.range, edit.replacement)
        return source.replacingCharacters(in: line, with: document.source as String)
    }

    /// The attributes of a row whose marks are characters: a tab stop puts the text behind them.
    private static func plain(
        _ attributes: [NSAttributedString.Key: Any], _ block: MarkdownDocument.Block, _ style: EditorStyle
    ) -> [NSAttributedString.Key: Any] {
        var attributes = attributes
        attributes[.rowDecoration] = nil
        guard case .item = block.kind, let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
        else { return attributes }
        paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: paragraph.headIndent)]
        paragraph.firstLineHeadIndent = max(0, paragraph.headIndent - (style.textSize * 1.1).rounded())
        attributes[.paragraphStyle] = paragraph
        return attributes
    }
}
