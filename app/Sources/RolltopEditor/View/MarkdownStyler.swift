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
        let string = storage.mutableString
        let paragraphs = string.paragraphRange(for: range)
        let base = baseAttributes, plain = Look(base)
        // The same few come back in every line, and making one takes long.
        var headings: [Int: NSParagraphStyle] = [:], items: [String: NSParagraphStyle] = [:]
        /// Up to where the text has its new look.
        var end = paragraphs.location
        storage.beginEditing()
        for line in MarkdownParser.parse(string, in: range) where line.block != .paragraph || !line.inlines.isEmpty {
            var text = base
            switch line.block {
            case .paragraph:
                break
            case .heading(let heading):
                let paragraph = headings[heading.level] ?? headingParagraph
                headings[heading.level] = paragraph
                text[.paragraphStyle] = paragraph
                text[.font] = style.headingFont(level: heading.level)
            case .listItem(let item):
                let prefix = string.substring(with: item.prefix)
                let paragraph = items[prefix] ?? itemParagraph(prefix: prefix)
                items[prefix] = paragraph
                text[.paragraphStyle] = paragraph
            }
            set(plain, from: end, to: line.range.location, in: storage)
            end = line.range.location
            set(line, text: text, from: &end, in: storage)
            if line.block != .paragraph {
                // The line break too, so that the paragraph style applies. It keeps the body's font.
                text[.font] = base[.font]
                let next = NSMaxRange(string.paragraphRange(for: line.range))
                set(Look(text), from: end, to: next, in: storage)
                end = next
            }
        }
        set(plain, from: end, to: NSMaxRange(paragraphs), in: storage)
        storage.endEditing()
    }

    func restyleAll(_ storage: NSTextStorage) {
        restyle(storage, in: NSRange(location: 0, length: storage.length))
    }

    private var headingParagraph: NSParagraphStyle {
        let paragraph = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
        paragraph.paragraphSpacingBefore = (style.textSize * 0.25).rounded()
        return paragraph
    }

    /// A hanging indent: wrapped lines line up with the item's text.
    private func itemParagraph(prefix: String) -> NSParagraphStyle {
        let paragraph = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
        paragraph.headIndent = (prefix as NSString).size(withAttributes: [.font: style.bodyFont]).width.rounded(.up)
        return paragraph
    }

    /// Goes through the line once, from the start to the end. Marks can be nested thousands deep.
    private func set(_ line: MarkdownLine, text: [NSAttributedString.Key: Any], from end: inout Int, in storage: NSTextStorage) {
        let plain = Look(text)
        var looks: [MarkdownStyleRun.Style: Look] = [:]
        for run in line.styleRuns {
            let look = looks[run.style] ?? Look(attributes(of: run.style, text: text))
            looks[run.style] = look
            set(plain, from: end, to: run.range.location, in: storage)
            end = NSMaxRange(run.range)
            set(look, from: run.range.location, to: end, in: storage)
        }
        set(plain, from: end, to: NSMaxRange(line.range), in: storage)
        end = NSMaxRange(line.range)
    }

    private func attributes(of run: MarkdownStyleRun.Style, text: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var attributes = text
        if run.isBold || run.isItalic, let font = text[.font] as? NSFont {
            attributes[.font] = style.font(font, bold: run.isBold, italic: run.isItalic)
        }
        if let destination = run.destination {
            attributes[.foregroundColor] = style.linkColor
            attributes[.markdownLinkDestination] = destination
            attributes[.toolTip] = "⌘-click to open \(destination)"
        }
        if run.isSyntax {
            attributes[.foregroundColor] = style.syntaxColor
        } else if run.isUnderlined || run.destination != nil {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            // Underlined text has its line in the text's own colour, also under a link.
            if !run.isUnderlined { attributes[.underlineColor] = style.linkUnderlineColor }
        }
        return attributes
    }

    /// Attributes in the form that a text storage keeps.
    private struct Look {
        let dictionary: NSDictionary

        init(_ attributes: [NSAttributedString.Key: Any]) {
            dictionary = attributes as NSDictionary
        }
    }

    /// Changes only what looks different. Most of a paragraph stays the same with each key, and
    /// a change in the middle of a text moves all attributes after it.
    private func set(_ look: Look, from start: Int, to end: Int, in storage: NSTextStorage) {
        var location = start
        while location < end {
            var same = CFRange()
            let current = CFAttributedStringGetAttributes(storage, location, &same)
            guard CFEqual(current, look.dictionary) else {
                // The same as `setAttributes`, but that would convert the dictionary each time.
                return CFAttributedStringSetAttributes(storage, CFRange(location: location, length: end - location), look.dictionary, true)
            }
            location = same.location + same.length
        }
    }
}
