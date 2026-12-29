import AppKit

/// Converts rich text (from RTF or HTML on the pasteboard) to Rolltop's
/// Markdown subset: headings, bold, italic, underline, strikethrough, links and lists. Other
/// formatting is dropped, and attachments such as images are removed.
public enum RichTextMarkdownConverter {
    public static func markdown(from attributed: NSAttributedString) -> String {
        let string = attributed.string as NSString
        guard string.length > 0 else { return "" }
        let baseSize = mostCommonFontSize(in: attributed)

        var blocks: [Block] = []
        var location = 0
        while location < string.length {
            var start = 0, end = 0, contentsEnd = 0
            string.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            blocks.append(block(for: NSRange(location: start, length: contentsEnd - start), in: attributed, baseSize: baseSize))
            location = end
        }
        return assemble(blocks)
    }

    /// Whether the rich text has any formatting the Markdown subset keeps.
    /// When it doesn't (code copied from an editor, say), paste the plain
    /// text instead, so Markdown characters in it aren't escaped.
    public static func hasFormatting(_ attributed: NSAttributedString) -> Bool {
        let string = attributed.string as NSString
        let baseSize = mostCommonFontSize(in: attributed)
        var found = false
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, run, stop in
            if attributes[.link] != nil { found = true }
            if let style = attributes[.paragraphStyle] as? NSParagraphStyle,
               !style.textLists.isEmpty || style.headerLevel > 0 { found = true }
            if ((attributes[.obliqueness] as? NSNumber)?.doubleValue ?? 0) > 0 { found = true }
            if string.substring(with: run).contains(where: { !$0.isWhitespace }) {
                if isUnderlined(attributes) || isStruckThrough(attributes) { found = true }
                if let font = attributes[.font] as? NSFont,
                   isBold(font) || isItalic(font) || font.pointSize >= baseSize * 1.1 { found = true }
            }
            if found { stop.pointee = true }
        }
        return found
    }

    // MARK: - Blocks

    private enum Block {
        case paragraph(String)
        case heading(level: Int, text: String)
        case listItem(level: Int, ordered: Bool, text: String)
    }

    private static func block(for range: NSRange, in attributed: NSAttributedString, baseSize: CGFloat) -> Block {
        let string = attributed.string as NSString
        let text = string.substring(with: range)
        let style = range.length > 0
            ? attributed.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            : nil

        // List items. AppKit writes the marker into the text as "\t•\t" or "\t1.\t".
        if let lists = style?.textLists, let list = lists.last {
            var content = range
            if text.hasPrefix("\t") {
                let tab = (text as NSString).range(of: "\t", range: NSRange(location: 1, length: (text as NSString).length - 1))
                if tab.location != NSNotFound {
                    content = NSRange(location: range.location + NSMaxRange(tab), length: range.length - NSMaxRange(tab))
                }
            }
            return .listItem(level: lists.count, ordered: isOrdered(list), text: inlineMarkdown(attributed, content, bold: true))
        }
        // Plain "• item" paragraphs, as some apps write them.
        var index = range.location
        let end = NSMaxRange(range)
        while index < end, Char.isWhitespace(string.character(at: index)) { index += 1 }
        if index + 1 < end, "•◦▪‣⁃".utf16.contains(string.character(at: index)),
           Char.isWhitespace(string.character(at: index + 1)) {
            index += 1
            while index < end, Char.isWhitespace(string.character(at: index)) { index += 1 }
            let content = NSRange(location: index, length: end - index)
            return .listItem(level: 1, ordered: false, text: inlineMarkdown(attributed, content, bold: true))
        }

        if let level = headingLevel(range, in: attributed, style: style, baseSize: baseSize) {
            if level <= 3 {
                return .heading(level: level, text: inlineMarkdown(attributed, range, bold: false))
            }
        }
        return .paragraph(escapeLineStart(inlineMarkdown(attributed, range, bold: true)))
    }

    /// 1 to 6 from the HTML heading level, or 1 to 3 from a font noticeably
    /// larger than the body text. Nil for body text.
    private static func headingLevel(_ range: NSRange, in attributed: NSAttributedString, style: NSParagraphStyle?, baseSize: CGFloat) -> Int? {
        if let level = style?.headerLevel, level > 0 { return level }
        guard baseSize > 0 else { return nil }
        let string = attributed.string as NSString
        var smallest = CGFloat.greatestFiniteMagnitude
        var hasText = false
        attributed.enumerateAttribute(.font, in: range) { value, run, _ in
            guard string.substring(with: run).contains(where: { !$0.isWhitespace }) else { return }
            hasText = true
            smallest = min(smallest, (value as? NSFont)?.pointSize ?? baseSize)
        }
        guard hasText else { return nil }
        let ratio = smallest / baseSize
        if ratio >= 1.75 { return 1 }
        if ratio >= 1.35 { return 2 }
        if ratio >= 1.1 { return 3 }
        return nil
    }

    private static func isOrdered(_ list: NSTextList) -> Bool {
        let format = list.markerFormat.rawValue.lowercased()
        return ["decimal", "alpha", "latin", "roman", "octal", "hexadecimal"].contains { format.contains($0) }
    }

    private static func mostCommonFontSize(in attributed: NSAttributedString) -> CGFloat {
        var counts: [CGFloat: Int] = [:]
        attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length)) { value, run, _ in
            let size = (value as? NSFont)?.pointSize ?? 12
            counts[size, default: 0] += run.length
        }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? 12
    }

    private static func assemble(_ blocks: [Block]) -> String {
        // Per nesting level: the parent marker's width, the item count and whether it's ordered.
        var levels: [(width: Int, count: Int, ordered: Bool)] = []
        var lines: [String] = []
        for block in blocks {
            switch block {
            case .paragraph(let text):
                levels.removeAll()
                lines.append(text)
            case .heading(let level, let text):
                levels.removeAll()
                lines.append(String(repeating: "#", count: level) + " " + text)
            case .listItem(let level, let ordered, let text):
                let depth = max(level, 1)
                if levels.count > depth { levels.removeSubrange(depth...) }
                while levels.count < depth { levels.append((2, 0, ordered)) }
                if levels[depth - 1].ordered != ordered { levels[depth - 1] = (2, 0, ordered) }
                levels[depth - 1].count += 1
                let marker = ordered ? "\(levels[depth - 1].count). " : "- "
                levels[depth - 1].width = marker.count
                let indent = levels.prefix(depth - 1).reduce(0) { $0 + $1.width }
                lines.append(String(repeating: " ", count: indent) + marker + text)
            }
        }
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - Inlines

    private struct Piece {
        var text: String
        var bold: Bool
        var italic: Bool
        var underline: Bool
        var strikethrough: Bool
        var link: String?
        var isWhitespace: Bool { text.allSatisfy(\.isWhitespace) }

        func hasSameStyle(as other: Piece) -> Bool {
            bold == other.bold && italic == other.italic && underline == other.underline
                && strikethrough == other.strikethrough && link == other.link
        }
    }

    /// The Markdown for one paragraph's text. With `bold` false, bold is
    /// dropped (for headings, which are bold anyway).
    private static func inlineMarkdown(_ attributed: NSAttributedString, _ range: NSRange, bold allowBold: Bool) -> String {
        guard range.length > 0 else { return "" }
        var pieces: [Piece] = []
        attributed.enumerateAttributes(in: range) { attributes, run, _ in
            var text = (attributed.string as NSString).substring(with: run)
            text = text.replacingOccurrences(of: "\u{FFFC}", with: "")
                .replacingOccurrences(of: "\u{2028}", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
            guard !text.isEmpty else { return }
            let font = attributes[.font] as? NSFont
            let oblique = (attributes[.obliqueness] as? NSNumber)?.doubleValue ?? 0
            let link: String? = switch attributes[.link] {
            case let url as URL: url.absoluteString
            case let string as String: string
            default: nil
            }
            // Split off leading and trailing whitespace so delimiters hug the text.
            let core = text.trimmingCharacters(in: .whitespaces)
            let leading = String(text.prefix { $0.isWhitespace })
            let trailing = core.isEmpty ? "" : String(text.reversed().prefix { $0.isWhitespace }.reversed())
            let style = Piece(
                text: core, bold: allowBold && font.map(isBold) == true,
                italic: font.map(isItalic) == true || oblique > 0, underline: isUnderlined(attributes),
                strikethrough: isStruckThrough(attributes), link: link
            )
            func space(_ text: String) -> Piece {
                Piece(text: text, bold: false, italic: false, underline: false, strikethrough: false, link: link)
            }
            if !leading.isEmpty { pieces.append(space(leading)) }
            if !core.isEmpty {
                // Join runs that differ only in, say, colour, so `escape` sees a
                // whole `<u>`.
                if let last = pieces.last, !last.isWhitespace, last.hasSameStyle(as: style) {
                    pieces[pieces.count - 1].text += core
                } else {
                    pieces.append(style)
                }
            }
            if !trailing.isEmpty { pieces.append(space(trailing)) }
        }
        // Whitespace between two bold (or italic or underlined) pieces stays inside the marks.
        for i in pieces.indices where pieces[i].isWhitespace {
            let previous = pieces[..<i].last { !$0.isWhitespace }
            let next = pieces[(i + 1)...].first { !$0.isWhitespace }
            pieces[i].bold = previous?.bold == true && next?.bold == true
            pieces[i].italic = previous?.italic == true && next?.italic == true
            pieces[i].underline = previous?.underline == true && next?.underline == true
            pieces[i].strikethrough = previous?.strikethrough == true && next?.strikethrough == true
        }

        var output = ""
        var index = 0
        while index < pieces.count {
            let link = pieces[index].link
            var end = index
            while end < pieces.count, pieces[end].link == link { end += 1 }
            let inner = emphasized(Array(pieces[index..<end]))
            if let link {
                output += "[\(inner)](\(formatDestination(link)))"
            } else {
                output += inner
            }
            index = end
        }
        return output
    }

    /// Text with marks around bold, italic, underlined and struck stretches, properly nested.
    private static func emphasized(_ pieces: [Piece]) -> String {
        let underline = intervals(pieces.map(\.underline))
        // Underline goes outermost, because `a**<u>b</u>**c` isn't bold in CommonMark.
        let strikethrough = split(intervals(pieces.map(\.strikethrough)), around: underline.map { ($0, sharingEdge: true) })
        let bold = split(
            intervals(pieces.map(\.bold)), around: underline.map { ($0, sharingEdge: true) } + strikethrough.map { ($0, sharingEdge: false) }
        )
        let italic = split(
            intervals(pieces.map(\.italic)),
            around: underline.map { ($0, sharingEdge: true) } + (strikethrough + bold).map { ($0, sharingEdge: false) }
        )
        // Delimiters must touch text, not spaces.
        func trimmed(_ range: Range<Int>) -> Range<Int>? {
            var lower = range.lowerBound, upper = range.upperBound
            while lower < upper, pieces[lower].isWhitespace { lower += 1 }
            while upper > lower, pieces[upper - 1].isWhitespace { upper -= 1 }
            return lower < upper ? lower..<upper : nil
        }
        // Outermost first, for stretches of the same text.
        let marks = [
            (underline, UnderlineTag.opening, UnderlineTag.closing), (strikethrough, "~~", "~~"), (bold, "**", "**"), (italic, "*", "*"),
        ]
        let spans = marks.enumerated().flatMap { depth, mark in
            mark.0.compactMap(trimmed).map { (range: $0, depth: depth, opening: mark.1, closing: mark.2) }
        }
        var output = ""
        for position in 0...pieces.count {
            // Close inner spans first, then open outer spans first.
            let closing = spans.filter { $0.range.upperBound == position }
                .sorted { $0.range.lowerBound != $1.range.lowerBound ? $0.range.lowerBound > $1.range.lowerBound : $0.depth > $1.depth }
            let opening = spans.filter { $0.range.lowerBound == position }
                .sorted { $0.range.upperBound != $1.range.upperBound ? $0.range.upperBound > $1.range.upperBound : $0.depth < $1.depth }
            output += closing.map(\.closing).joined() + opening.map(\.opening).joined()
            if position < pieces.count { output += escape(pieces[position].text) }
        }
        return output
    }

    /// Splits `stretches` where they cross an edge of an `outer` one, so they
    /// nest. With `sharingEdge`, also where a longer stretch starts or ends with
    /// the outer one.
    private static func split(_ stretches: [Range<Int>], around outer: [(range: Range<Int>, sharingEdge: Bool)]) -> [Range<Int>] {
        stretches.flatMap { stretch -> [Range<Int>] in
            for (range, sharingEdge) in outer {
                let cut: Int
                if stretch.lowerBound < range.lowerBound, range.lowerBound < stretch.upperBound,
                   stretch.upperBound < range.upperBound || (sharingEdge && stretch.upperBound == range.upperBound) {
                    cut = range.lowerBound
                } else if stretch.lowerBound < range.upperBound, range.upperBound < stretch.upperBound,
                          range.lowerBound < stretch.lowerBound || (sharingEdge && range.lowerBound == stretch.lowerBound) {
                    cut = range.upperBound
                } else {
                    continue
                }
                return split([stretch.lowerBound..<cut, cut..<stretch.upperBound], around: outer)
            }
            return [stretch]
        }
    }

    private static func intervals(_ flags: [Bool]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        for (i, flag) in flags.enumerated() {
            if flag, start == nil { start = i }
            if !flag, let s = start {
                result.append(s..<i)
                start = nil
            }
        }
        if let s = start { result.append(s..<flags.count) }
        return result
    }

    /// Whether text is underlined, other than by being a link.
    private static func isUnderlined(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        attributes[.link] == nil && ((attributes[.underlineStyle] as? NSNumber)?.intValue ?? 0) != 0
    }

    private static func isStruckThrough(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        ((attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0) != 0
    }

    private static func isBold(_ font: NSFont) -> Bool {
        let descriptor = font.fontDescriptor
        if descriptor.symbolicTraits.contains(.bold) { return true }
        if let traits = descriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
           let weight = traits[.weight] as? CGFloat {
            return weight >= NSFont.Weight.semibold.rawValue
        }
        return false
    }

    private static func isItalic(_ font: NSFont) -> Bool {
        font.fontDescriptor.symbolicTraits.contains(.italic)
    }

    private static func formatDestination(_ url: String) -> String {
        if url.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "<" || $0 == ">" }) {
            let escaped = url.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
            return "<\(escaped)>"
        }
        return url
    }

    /// Backslash-escapes characters that would otherwise read as Markdown.
    static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\*_[]`".contains(character) { result.append("\\") }
            result.append(character)
        }
        // One `~` is always text.
        return result.replacingOccurrences(of: "</?[uU]>|~(?=~)|(?<=~)~", with: #"\\$0"#, options: .regularExpression)
    }

    /// Escapes a paragraph start that would read as a heading, a list item, a quote, a rule, the
    /// start of code, or a line that makes a heading of the one above it.
    static func escapeLineStart(_ line: String) -> String {
        if line.hasPrefix("#") || line.hasPrefix(">") || line.hasPrefix("---") || line.hasPrefix("===") { return "\\" + line }
        if line.hasPrefix("- ") || line.hasPrefix("+ ") { return "\\" + line }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        if !digits.isEmpty, digits.count <= 9 {
            let rest = line.dropFirst(digits.count)
            if let delimiter = rest.first, delimiter == "." || delimiter == ")", rest.dropFirst().first?.isWhitespace == true {
                return digits + "\\" + rest
            }
        }
        return line
    }
}
