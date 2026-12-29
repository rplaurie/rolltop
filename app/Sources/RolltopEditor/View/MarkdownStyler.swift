import AppKit

extension NSAttributedString.Key {
    /// The destination of a Markdown link, on the link text. Not `.link`, so
    /// a plain click places the caret and only ⌘-click opens the link.
    public static let markdownLinkDestination = NSAttributedString.Key("RolltopMarkdownLinkDestination")
    /// What `RowFragment` draws around a row: a `RowDecoration`.
    static let rowDecoration = NSAttributedString.Key("RolltopRowDecoration")
}

/// Applies the look of a `MarkdownDocument` to the text storage that shows it. Only attributes
/// change here.
final class MarkdownStyler: NSObject, NSTextStorageDelegate {
    var style: EditorStyle {
        didSet { looks = Looks(style) }
    }
    /// What the text storage shows.
    var document: MarkdownDocument
    /// Whether to wait with restyling, because the text storage changes in several steps and is
    /// behind the document until the last one.
    var isWaiting = false
    private lazy var looks = Looks(style)
    /// They move with the text.
    private let marks: SpellingMarks?

    init(style: EditorStyle, document: MarkdownDocument, marks: SpellingMarks? = nil) {
        self.style = style
        self.document = document
        self.marks = marks
    }

    var paragraphStyle: NSParagraphStyle { looks.paragraph }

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
        marks?.textDidChange(in: editedRange, by: delta)
        guard !isWaiting else { return }
        restyle(textStorage, in: editedRange)
    }

    /// Restyles every whole row that `range` touches.
    func restyle(_ storage: NSTextStorage, in range: NSRange) {
        storage.beginEditing()
        let length = storage.length
        document.forEachRow(in: range) { range, block, text in
            // The placeholder comes and goes after the edit that it's for.
            let end = min(NSMaxRange(range), length)
            guard range.location < end else { return }
            let look = looks.look(of: block)
            var location = range.location
            if let text {
                var index = 0
                while index < text.count {
                    let style = text.styles[index]
                    var next = index + 1
                    while next < text.count, text.styles[next] == style { next += 1 }
                    let runEnd = min(range.location + next, end)
                    set(looks.look(of: style, in: text, on: look), from: location, to: runEnd, in: storage)
                    location = runEnd
                    index = next
                }
            }
            set(look.text, from: location, to: end, in: storage)
        }
        storage.endEditing()
    }

    func restyleAll(_ storage: NSTextStorage) {
        restyle(storage, in: NSRange(location: 0, length: storage.length))
    }

    /// Changes only what looks different. Most of a paragraph stays the same with each key, and
    /// a change in the middle of a text moves all attributes after it.
    private func set(_ look: NSDictionary, from start: Int, to end: Int, in storage: NSTextStorage) {
        var location = start
        while location < end {
            var same = CFRange()
            let current = CFAttributedStringGetAttributes(storage, location, &same)
            guard CFEqual(current, look) else {
                // The same as `setAttributes`, but that would convert the dictionary each time.
                return CFAttributedStringSetAttributes(storage, CFRange(location: location, length: end - location), look, true)
            }
            location = same.location + same.length
        }
    }
}

/// The attributes for each kind of row and text. The same few come back all the time, and making
/// them takes long, so they are kept. In the form that a text storage keeps.
final class Looks {
    /// A kind of row.
    final class RowLook {
        let attributes: [NSAttributedString.Key: Any]
        let text: NSDictionary
        fileprivate var styled: [InlineStyle: NSDictionary] = [:]

        fileprivate init(_ attributes: [NSAttributedString.Key: Any]) {
            self.attributes = attributes
            text = attributes as NSDictionary
        }
    }

    private struct Key: Hashable {
        var quoteDepth: Int
        var marker: String?
        var indent = 0
        /// 0 for a paragraph, 1 to 6 for a heading, and more for the others.
        var kind: Int
    }

    private let style: EditorStyle
    private var rows: [Key: RowLook] = [:]
    /// For a row that is only text.
    let paragraph: NSParagraphStyle
    private let base: RowLook

    init(_ style: EditorStyle) {
        self.style = style
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = style.lineHeightMultiple
        paragraph.paragraphSpacing = style.rowSpacing + style.spaceAroundParagraphs
        paragraph.paragraphSpacingBefore = style.spaceAroundParagraphs
        self.paragraph = paragraph
        base = RowLook([.font: style.bodyFont, .foregroundColor: style.textColor, .paragraphStyle: paragraph])
    }

    func look(of block: MarkdownDocument.Block) -> RowLook {
        if block == .paragraph { return base }
        var key = Key(quoteDepth: block.quoteDepth, kind: 0)
        switch block.kind {
        case .paragraph: break
        case .heading(let level): key.kind = level
        case .item(let marker, let indent): (key.kind, key.marker, key.indent) = (7, marker, indent)
        case .rule: key.kind = 8
        case .code(let isFirst, let isLast): key.kind = 9 + (isFirst ? 1 : 0) + (isLast ? 2 : 0)
        }
        if let known = rows[key] { return known }
        let look = makeLook(of: block)
        // Someone's text can have a different number in each row.
        if rows.count > 2000 { rows.removeAll() }
        rows[key] = look
        return look
    }

    private func makeLook(of block: MarkdownDocument.Block) -> RowLook {
        var attributes = base.attributes
        let paragraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
        let size = style.textSize
        // Text can come with thousands of levels, and the column is only so wide.
        let quoteIndent = CGFloat(min(block.quoteDepth, 8)) * (size * 1.1).rounded()
        var indent = quoteIndent
        let decoration = RowDecoration(quoteDepth: min(block.quoteDepth, 8), quoteStep: (size * 1.1).rounded(), style: style)
        if block.quoteDepth > 0 { attributes[.foregroundColor] = style.quoteColor }
        let isOnlyText = switch block.kind {
        case .paragraph, .heading: block.quoteDepth == 0
        case .item, .rule, .code: false
        }
        // The rows of a list or a quote stay together.
        if !isOnlyText {
            paragraph.paragraphSpacing = style.rowSpacing
            paragraph.paragraphSpacingBefore = 0
        }

        switch block.kind {
        case .paragraph: break
        case .heading(let level):
            paragraph.paragraphSpacingBefore += (size * 0.25).rounded()
            attributes[.font] = style.headingFont(level: level)
        case .item(let marker, let spaces):
            let space = (" " as NSString).size(withAttributes: [.font: style.bodyFont]).width
            let text = marker as NSString
            let width = max((text.size(withAttributes: [.font: style.bodyFont]).width + space * 1.5).rounded(.up), (size * 1.1).rounded())
            // A level is two or three spaces in the source.
            indent += (CGFloat(min(spaces, 24)) * size * 0.45).rounded() + width
            decoration.kind = .marker(marker, trailing: space * 1.5)
        case .rule:
            decoration.kind = .rule
        case .code(let isFirst, let isLast):
            attributes[.font] = style.codeFont
            paragraph.lineHeightMultiple = style.codeLineHeightMultiple
            indent += (size * 0.7).rounded()
            paragraph.tailIndent = -(size * 0.7).rounded()
            // The background joins the rows, so the space between them has to be in it.
            paragraph.paragraphSpacing = isLast ? (size * 0.7).rounded() : 0
            paragraph.paragraphSpacingBefore = isFirst ? (size * 0.7).rounded() : 0
            decoration.kind = .code(isFirst: isFirst, isLast: isLast)
        }
        paragraph.firstLineHeadIndent = indent
        paragraph.headIndent = indent
        attributes[.paragraphStyle] = paragraph
        if decoration.isVisible { attributes[.rowDecoration] = decoration }
        return RowLook(attributes)
    }

    func look(of run: InlineStyle, in text: LineText, on row: RowLook) -> NSDictionary {
        if run == .plain { return row.text }
        // A link's look has its address, so only the others are kept.
        if run.link == nil, let known = row.styled[run] { return known }
        let look = attributes(of: run, link: run.link.map { text.links[$0].destination }, on: row.attributes) as NSDictionary
        if run.link == nil { row.styled[run] = look }
        return look
    }

    private func attributes(
        of run: InlineStyle, link: String?, on row: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        var attributes = row
        if let font = row[.font] as? NSFont {
            if run[.code] {
                attributes[.font] = style.codeFont(for: font, bold: run[.bold], italic: run[.italic])
                attributes[.backgroundColor] = style.codeBackgroundColor
            } else if run[.bold] || run[.italic] {
                attributes[.font] = style.font(font, bold: run[.bold], italic: run[.italic])
            }
        }
        if let link {
            attributes[.foregroundColor] = style.linkColor
            attributes[.markdownLinkDestination] = link
        }
        if run[.underline] || link != nil {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            // Underlined text has its line in the text's own colour, also under a link.
            if !run[.underline] { attributes[.underlineColor] = style.linkUnderlineColor }
        }
        if run[.strikethrough] { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }
}
