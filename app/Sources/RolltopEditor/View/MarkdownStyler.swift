import AppKit

extension NSAttributedString.Key {
    /// The destination of a Markdown link, on the link text. Not `.link`, so
    /// a plain click places the caret and only ⌘-click opens the link.
    public static let markdownLinkDestination = NSAttributedString.Key("RolltopMarkdownLinkDestination")
}

/// Applies display attributes to the Markdown in a text storage. Only
/// attributes change; the characters are always the Markdown source.
final class MarkdownStyler: NSObject, NSTextStorageDelegate {
    var style: EditorStyle

    init(style: EditorStyle) {
        self.style = style
    }

    var paragraphStyle: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = style.lineHeightMultiple
        paragraph.paragraphSpacing = (style.textSize * style.paragraphSpacing).rounded()
        return paragraph
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: style.bodyFont, .foregroundColor: style.textColor, .paragraphStyle: paragraphStyle]
    }

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        restyle(textStorage, in: editedRange)
    }

    /// Restyles every whole line that `range` touches.
    func restyle(_ storage: NSTextStorage, in range: NSRange) {
        let string = storage.string as NSString
        let paragraphs = string.paragraphRange(for: range)
        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: paragraphs)
        for line in MarkdownParser.parse(string, in: range) {
            for span in line.styleSpans where span.range.length > 0 || isBlockStyle(span.style) {
                apply(span, to: storage, string: string)
            }
        }
        storage.endEditing()
    }

    func restyleAll(_ storage: NSTextStorage) {
        restyle(storage, in: NSRange(location: 0, length: storage.length))
    }

    private func isBlockStyle(_ style: MarkdownStyleSpan.Style) -> Bool {
        switch style {
        case .heading, .listItem: return true
        default: return false
        }
    }

    private func apply(_ span: MarkdownStyleSpan, to storage: NSTextStorage, string: NSString) {
        let range = span.range
        switch span.style {
        case .heading(let level):
            let paragraph = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            paragraph.paragraphSpacingBefore = (style.textSize * 0.25).rounded()
            // Cover the line break too, so the paragraph style applies.
            storage.addAttribute(.paragraphStyle, value: paragraph, range: string.paragraphRange(for: range))
            if range.length > 0 {
                storage.addAttribute(.font, value: style.headingFont(level: level), range: range)
            }
        case .listItem(let prefixLength):
            // A hanging indent: wrapped lines line up with the item's text.
            let prefix = string.substring(with: NSRange(location: range.location, length: prefixLength))
            let width = (prefix as NSString).size(withAttributes: [.font: style.bodyFont]).width
            let paragraph = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            paragraph.headIndent = width.rounded(.up)
            storage.addAttribute(.paragraphStyle, value: paragraph, range: string.paragraphRange(for: range))
        case .bold:
            changeFont(of: storage, in: range, bold: true)
        case .italic:
            changeFont(of: storage, in: range, italic: true)
        case .underline:
            // In the text's own colour, also under a link.
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            storage.removeAttribute(.underlineColor, range: range)
        case .link(let destination):
            storage.addAttributes([
                .foregroundColor: style.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: style.linkUnderlineColor,
                .markdownLinkDestination: destination,
                .toolTip: "⌘-click to open \(destination)",
            ], range: range)
        case .syntax:
            storage.addAttribute(.foregroundColor, value: style.syntaxColor, range: range)
            storage.removeAttribute(.underlineStyle, range: range)
            storage.removeAttribute(.underlineColor, range: range)
        }
    }

    private func changeFont(of storage: NSTextStorage, in range: NSRange, bold: Bool = false, italic: Bool = false) {
        storage.enumerateAttribute(.font, in: range) { value, run, _ in
            let font = value as? NSFont ?? style.bodyFont
            storage.addAttribute(.font, value: style.font(font, bold: bold, italic: italic), range: run)
        }
    }
}
