import Foundation

/// A formatting command from the toolbar or a shortcut.
public enum EditorCommand: Hashable, Sendable {
    case bold
    case italic
    case underline
    case strikethrough
    case code
    case link
    /// 1 to 6 for a heading, 0 for body text.
    case heading(Int)
    case quote
    case bulletList
    case numberedList
}

enum CommandResult {
    case edit(DocumentEdit)
    /// The style of what is typed next.
    case typing(InlineStyle)
    case nothing
}

extension MarkdownDocument {
    /// `typed` is the style of what would be typed now.
    func result(of command: EditorCommand, in selection: NSRange, typed: InlineStyle = .plain) -> CommandResult {
        let edit: DocumentEdit?
        switch command {
        case .bold: return toggle(.bold, in: selection, typed: typed)
        case .italic: return toggle(.italic, in: selection, typed: typed)
        case .underline: return toggle(.underline, in: selection, typed: typed)
        case .strikethrough: return toggle(.strikethrough, in: selection, typed: typed)
        case .code: return toggle(.code, in: selection, typed: typed)
        case .link: return .nothing
        case .heading(let level): edit = editTogglingHeading(level, in: selection)
        case .quote: edit = editTogglingQuote(in: selection)
        case .bulletList: edit = editTogglingList(isOrdered: false, in: selection)
        case .numberedList: edit = editTogglingList(isOrdered: true, in: selection)
        }
        return edit.map { $0.isEmpty ? .nothing : .edit($0) } ?? .nothing
    }

    /// A line for the commands. They know the marks also in one that is too long to hide them.
    private func markedLine(atRow row: Int) -> (line: Line, places: [Int]?) {
        let line = line(atRow: row)
        guard line.text.isLong else { return (line, nil) }
        let all = line.prefix + line.text.content
        let source = NSString(units: all)
        let marked = Self.line(MarkdownParser.parseLine(source, NSRange(location: 0, length: all.count), limit: .max), in: source)
        return (marked, marked.text.places)
    }

    /// Turns a style on or off: for the selection, for the word around the cursor, or else for
    /// what is typed next.
    private func toggle(_ trait: InlineStyle.Trait, in selection: NSRange, typed: InlineStyle) -> CommandResult {
        let ends = ends(of: selection)
        var parts: [(row: Int, line: Line, isLong: Bool, range: Range<Int>)] = []
        for row in ends.first...ends.last where !rows[row].isCode {
            let (line, places) = markedLine(atRow: row)
            guard !line.isRule else { continue }
            func index(_ place: Int) -> Int { places == nil ? place : line.text.index(at: place) }
            let start = row == ends.first ? index(ends.start) : 0, end = row == ends.last ? index(ends.end) : line.text.count
            var range = start..<max(start, end)
            if selection.length == 0 {
                guard let word = line.text.word(around: start) else { break }
                range = word
                if line.text.styles[start][trait] { range = line.text.range(around: start) { line.text.styles[$0][trait] } }
            }
            // Nobody sees whether the spaces around it are bold.
            while range.lowerBound < range.upperBound, Char.isWhitespace(line.text.units[range.lowerBound]) { range = range.lowerBound + 1..<range.upperBound }
            while range.lowerBound < range.upperBound, Char.isWhitespace(line.text.units[range.upperBound - 1]) { range = range.lowerBound..<range.upperBound - 1 }
            if !range.isEmpty { parts.append((row, line, places != nil, range)) }
        }
        guard !parts.isEmpty else {
            guard selection.length == 0, !ends.head.isCode, !ends.head.isRule, trait != .code else { return .nothing }
            var typed = typed
            typed[trait].toggle()
            return .typing(typed)
        }

        let isOn = parts.allSatisfy { part in
            part.range.allSatisfy { part.line.text.styles[$0][trait] || Char.isWhitespace(part.line.text.units[$0]) }
        }
        var drafts = (ends.first...ends.last).map { draft(ofRow: $0) }
        for part in parts {
            let changed = part.line.text.restyled(part.range) { _, style in style[trait] = !isOn }
            var draft = draft(ofRow: part.row, part.line, changed)
            if part.isLong { draft.count = draft.content.count }
            drafts[part.row - ends.first] = draft
        }
        func place(_ part: (row: Int, line: Line, isLong: Bool, range: Range<Int>), _ unit: Int) -> (row: Int, unit: Int) {
            guard part.isLong else { return (part.row - ends.first, unit) }
            // The marks of a long line show, so they move its text.
            let all = NSString(units: part.line.prefix + drafts[part.row - ends.first].content)
            let line = Self.line(MarkdownParser.parseLine(all, NSRange(location: 0, length: all.length), limit: .max), in: all)
            return (part.row - ends.first, unit < line.text.count ? line.text.places[unit] : line.text.content.count)
        }
        if selection.length == 0 {
            let part = parts[0]
            let unit = part.isLong ? part.line.text.index(at: ends.start) : ends.start
            return .edit(edit(ends.first...ends.last, drafts, select: place(part, unit)))
        }
        let last = parts[parts.count - 1]
        var end = place(last, last.range.upperBound - 1)
        end.unit += 1
        return .edit(edit(ends.first...ends.last, drafts, select: place(parts[0], parts[0].range.lowerBound), to: end))
    }

    // MARK: Links

    /// The link around the cursor or the selection, or one that the cursor is next to.
    func link(at selection: NSRange) -> (range: NSRange, destination: String)? {
        let ends = ends(of: selection)
        guard ends.isOneRow, !ends.head.isCode else { return nil }
        let text = ends.head.text
        for index in [ends.start, ends.end - 1, ends.start - 1] {
            guard let found = text.linkRange(at: index), found.lowerBound <= ends.start, ends.end <= found.upperBound,
                  let link = text.styles[index].link
            else { continue }
            let start = position(ofRow: ends.first).shownStart
            return (NSRange(location: start + found.lowerBound, length: found.count), text.links[link].destination)
        }
        return nil
    }

    /// Whether the selection could be the text of a link: it's in one line, and that isn't code.
    func canLink(_ selection: NSRange) -> Bool {
        let ends = ends(of: selection)
        return ends.isOneRow && !ends.head.isCode && !ends.head.isRule && !ends.head.text.isLong
    }

    /// Changes the link at the selection, or makes one. Without an address, there is no link
    /// afterwards. Without a selection, the text of a new link is its address.
    func editSettingLink(_ destination: String?, in selection: NSRange) -> DocumentEdit? {
        guard canLink(selection) else { return nil }
        let ends = ends(of: link(at: selection)?.range ?? selection)
        let start = ends.start
        var text = ends.head.text, range = ends.start..<ends.end
        let prefix = ends.head.prefix
        if range.isEmpty {
            guard let destination else { return nil }
            let address = Array(destination.utf16)
            text = text.replacing(range, with: LineDraft(literal: address), style: .plain).resolved(after: prefix)
            range = start..<start + address.count
        }
        while range.lowerBound < range.upperBound, Char.isWhitespace(text.units[range.upperBound - 1]) { range = range.lowerBound..<range.upperBound - 1 }
        while range.lowerBound < range.upperBound, Char.isWhitespace(text.units[range.lowerBound]) { range = range.lowerBound + 1..<range.upperBound }
        guard !range.isEmpty else { return nil }

        var draft = text.restyled(range) { _, style in style.link = nil }
        if let destination {
            let closing = Array("](\(LinkPolicy.markdown(for: destination)))".utf16)
            draft.links.append(LineText.Link(opening: [Char.openBracket], closing: closing, destination: destination))
            for index in range { draft.styles[index].link = draft.links.count - 1 }
        }
        var row = RowDraft(quote: ends.head.quote, marks: ends.head.marks, draft)
        row.lineBreak = lineBreak(ofRow: ends.first)
        let isCaret = selection.length == 0
        let caret = min(selection.location - position(ofRow: ends.first).shownStart, range.upperBound)
        return edit(
            ends.first...ends.first, [row],
            select: isCaret && ends.start != ends.end ? (0, caret) : (0, isCaret ? range.upperBound : range.lowerBound),
            to: isCaret ? nil : (0, range.upperBound)
        )
    }

    // MARK: Rows

    /// The rows that a selection covers. One that ends at the start of a row doesn't include it.
    private func rowRange(of selection: NSRange) -> (rows: ClosedRange<Int>, ends: Ends)? {
        let ends = ends(of: selection)
        var first = ends.first
        let last = ends.end == 0 && !ends.isOneRow ? ends.last - 1 : ends.last
        if isTitle(first) { first += 1 }
        return first <= last ? (first...last, ends) : nil
    }

    /// Changes rows, and leaves the selection where it is in their text. With `wholeBlocks`, all
    /// lines of a block of code change together.
    private func edit(
        _ selection: NSRange, wholeBlocks: Bool = false, _ change: (Int, Line, inout RowDraft) -> Void
    ) -> DocumentEdit? {
        guard var (rows, ends) = rowRange(of: selection) else { return nil }
        if wholeBlocks {
            var first = rows.lowerBound, last = rows.upperBound
            while self.rows[first].isCode, !self.rows[first].isFirstOfCode { first -= 1 }
            while self.rows[last].isCode, !self.rows[last].isLastOfCode { last += 1 }
            rows = first...last
        }
        var drafts: [RowDraft] = []
        for row in rows {
            var draft = draft(ofRow: row)
            change(row, line(atRow: row), &draft)
            drafts.append(draft)
        }
        // The selection can start in the title or end in the next row, which stay as they are.
        var first = rows.lowerBound, last = rows.upperBound
        while first > ends.first {
            first -= 1
            drafts.insert(draft(ofRow: first), at: 0)
        }
        while last < ends.last {
            last += 1
            drafts.append(draft(ofRow: last))
        }
        let start = ends.first - first, end = ends.last - first
        return edit(first...last, drafts, select: (start, min(ends.start, drafts[start].count)), to: (end, min(ends.end, drafts[end].count)))
    }

    /// `line` as a row with other marks.
    private func draft(_ line: Line, quote: [unichar]? = nil, marks: [unichar], _ lineBreak: [unichar]) -> RowDraft {
        let text = line.text.isLong ? LineDraft(line.text) : line.isRule ? LineDraft(literal: []) : line.part(0..<line.text.count)
        return with(RowDraft(quote: quote ?? line.quote, marks: marks, text), lineBreak)
    }

    /// Makes every selected row a heading of `level`, or body text for 0. If all of them are that
    /// already, they become body text.
    private func editTogglingHeading(_ level: Int, in selection: NSRange) -> DocumentEdit? {
        guard let rows = rowRange(of: selection)?.rows else { return nil }
        let isOn = level > 0 && rows.allSatisfy { line(atRow: $0).block.kind == .heading(level) }
        let marks = isOn || level == 0 ? [] : Array(repeating: Char.hash, count: min(level, 6)) + [Char.space]
        return edit(selection) { _, line, draft in draft = self.draft(line, marks: marks, draft.lineBreak) }
    }

    private func editTogglingQuote(in selection: NSRange) -> DocumentEdit? {
        guard let rows = rowRange(of: selection)?.rows else { return nil }
        let isOn = rows.allSatisfy { self.rows[$0].quoteDepth > 0 }
        func moved(_ quote: [unichar]) -> [unichar] { isOn ? Self.removingLevel(from: quote) : [Char.greaterThan, Char.space] + quote }
        return edit(selection, wholeBlocks: true) { _, line, draft in
            guard !line.isRule else { return }
            if let fences = draft.fences {
                draft = self.with(RowDraft(code: line.text.units, in: fences.moved(moved), quote: moved(draft.quote)), draft.lineBreak)
            } else {
                draft = self.draft(line, quote: moved(line.quote), marks: line.marks, draft.lineBreak)
            }
        }
    }

    /// Makes the selected rows a list, or plain rows if they are one of that kind already.
    /// Leaves blank rows between others alone.
    private func editTogglingList(isOrdered: Bool, in selection: NSRange) -> DocumentEdit? {
        guard let rows = rowRange(of: selection)?.rows else { return nil }
        let used = rows.filter { row in
            let line = line(atRow: row)
            return !line.isRule && (rows.count == 1 || !line.text.units.allSatisfy(Char.isWhitespace))
        }
        guard !used.isEmpty else { return nil }
        let isOn = used.allSatisfy { line(atRow: $0).item?.isOrdered == isOrdered }
        var number = 1
        if isOrdered, used[0] > 0, case .ordered(let last, _)? = line(atRow: used[0] - 1).item?.kind { number = last + 1 }
        return edit(selection) { row, line, draft in
            guard used.contains(row) else { return }
            var marks: [unichar] = []
            if !isOn {
                let indent = line.item.map { Array(line.marks[..<$0.indent.length]) } ?? []
                marks = indent + Array((isOrdered ? "\(number). " : "- ").utf16)
                number += 1
            }
            draft = self.draft(line, marks: marks, draft.lineBreak)
        }
    }

    /// Tab and Shift-Tab in a list: moves the selected items one level in or out. Nil if there
    /// are none, or if the cursor is in the text of one.
    func editIndenting(isOut: Bool, in selection: NSRange) -> DocumentEdit? {
        guard let (rows, ends) = rowRange(of: selection), rows.allSatisfy({ line(atRow: $0).isItem }),
              isOut || ends.start == 0 || !ends.isOneRow
        else { return nil }
        return edit(selection) { _, line, draft in
            guard let item = line.item else { return }
            let width = item.marker.length + 1
            if isOut {
                let indent = draft.marks.prefix(item.indent.length)
                let removed = indent.last == Char.tab ? 1 : min(width, indent.reversed().prefix { $0 == Char.space }.count)
                draft.marks.removeSubrange(item.indent.length - removed..<item.indent.length)
            } else {
                draft.marks.insert(contentsOf: Array(repeating: Char.space, count: width), at: item.indent.length)
            }
        }
    }
}

// MARK: - What is on

/// What is on at the cursor or at the start of the selection. For the toolbar.
public struct EditorFormatting: Equatable, Sendable {
    public var isBold = false
    public var isItalic = false
    public var isUnderlined = false
    public var isStruckThrough = false
    public var isCode = false
    public var isLink = false
    public var isQuote = false
    public var isBulletList = false
    public var isNumberedList = false
    /// 0 for text that isn't a heading.
    public var headingLevel = 0

    public init() {}
}

extension MarkdownDocument {
    func formatting(at selection: NSRange, typed: InlineStyle) -> EditorFormatting {
        let start = NSRange(location: selection.location, length: min(selection.length, 1))
        let line = line(atRow: row(atShown: min(selection.location, shownLength)).row)
        var formatting = EditorFormatting()
        formatting.isBold = typed[.bold]
        formatting.isItalic = typed[.italic]
        formatting.isUnderlined = typed[.underline]
        formatting.isStruckThrough = typed[.strikethrough]
        formatting.isLink = link(at: start) != nil
        formatting.isQuote = line.block.quoteDepth > 0
        formatting.isBulletList = line.item?.isOrdered == false
        formatting.isNumberedList = line.item?.isOrdered == true
        if case .heading(let level) = line.block.kind { formatting.headingLevel = level }
        if line.isCode {
            formatting.isCode = true
        } else {
            let ends = ends(of: start)
            let styles = line.text.styles
            formatting.isCode = start.length > 0 ? styles.indices.contains(ends.start) && styles[ends.start][.code]
                : ends.start > 0 && ends.start < styles.count && styles[ends.start - 1][.code] && styles[ends.start][.code]
        }
        return formatting
    }

    /// Whether text that is typed at a selection is bold, for example. At an edge, it
    /// goes on with the side that the cursor came from, and otherwise with the text before it.
    func typedStyle(at selection: NSRange, from old: NSRange?) -> InlineStyle {
        let position = row(atShown: min(selection.location, shownLength))
        let styles = line(atRow: position.row).text.styles
        let index = min(selection.location - position.shownStart, styles.count)
        let left = index > 0 ? styles[index - 1].typed : nil, right = index < styles.count ? styles[index].typed : nil
        if selection.length > 0 { return right ?? left ?? .plain }
        let isFromRight = old.map { $0.location > selection.location && $0.location <= position.shownStart + styles.count } ?? false
        return (isFromRight ? right ?? left : left ?? right) ?? .plain
    }
}
