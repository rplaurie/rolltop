import Foundation

/// A change to the source, for an edit to what shows.
struct DocumentEdit {
    var range: NSRange
    var replacement: NSString
    /// What is selected on screen afterwards.
    var selection: NSRange

    /// Whether the source stays the same, and at most the selection changes.
    var isEmpty: Bool { range.length == 0 && replacement.length == 0 }
}

/// A row to write to the source.
private struct RowDraft {
    /// The fences of a block of code. Rows that follow each other with the same id are one block.
    struct Fences {
        var id: Int
        /// With its line break.
        var opening: [unichar]
        /// With the line break before it.
        var closing: [unichar]
        /// The marks of the quote that the block is in, which each of its lines has.
        var quote: [unichar] = []

        /// The opening fence itself.
        var mark: MarkdownParser.Fence? { MarkdownParser.fence(Array(opening.dropLastLineBreak[MarkdownParser.quoteLength(opening)...])) }

        /// The same block in another quote.
        func moved(_ change: ([unichar]) -> [unichar]) -> Fences {
            let line = closing.dropFirstLineBreak, length = MarkdownParser.quoteLength(line), start = MarkdownParser.quoteLength(opening)
            return Fences(
                id: id, opening: change(Array(opening[..<start])) + opening[start...],
                closing: closing[..<(closing.count - line.count)] + change(Array(line[..<length])) + line[length...], quote: change(quote)
            )
        }
    }

    /// `> ` marks.
    var quote: [unichar] = []
    /// Those of a heading or list item, or a whole rule.
    var marks: [unichar] = []
    var fences: Fences?
    /// The source after the marks.
    var content: [unichar] = []
    /// How long that is on screen.
    var count = 0
    /// The line of `===` or `---` that makes the row a heading, with the line break before it.
    /// Only for a row that stays as it is. When it changes, it gets marks instead.
    var underline: [unichar] = []
    var lineBreak: [unichar] = [Char.lineFeed]

    var prefix: [unichar] { quote + marks }
    var quoteDepth: Int { quote.count { $0 == Char.greaterThan } }
    /// Whether it has no marks but those of a quote.
    private var isText: Bool { fences == nil && marks.isEmpty && underline.isEmpty }

    init(quote: [unichar] = [], marks: [unichar] = [], _ text: LineDraft = LineDraft(literal: [])) {
        self.quote = quote
        self.marks = marks
        set(text)
    }

    init(code: [unichar], in fences: Fences, quote: [unichar]? = nil) {
        self.fences = fences
        self.quote = quote ?? fences.quote
        if self.quote.last == Char.greaterThan, !code.isEmpty { self.quote.append(Char.space) }
        content = code
        count = code.count
    }

    /// A row that is a rule. Its marks are all there is.
    init(rule: [unichar], quote: [unichar] = []) {
        self.quote = quote
        marks = rule
    }

    mutating func set(_ text: LineDraft) {
        if let mark = underline.last(where: { $0 == Char.equals || $0 == Char.hyphen }) {
            marks = Array(repeating: Char.hash, count: mark == Char.equals ? 1 : 2) + [Char.space]
            underline = []
        }
        // Written by another app without a space. The text could start with one.
        if quote.last == Char.greaterThan, !marks.isEmpty || text.units.count > 0 { quote.append(Char.space) }
        let resolved = text.resolved(after: prefix)
        content = resolved.content
        count = resolved.count
    }

    /// Makes sure that a fence in a row of text can't start or end a block of code.
    mutating func escapeFence() {
        if isText, MarkdownParser.fence(content) != nil { set(LineDraft(source: content)) }
    }

    /// Whether the row, as it is now, would make a heading of text above it.
    var isUnderline: Bool {
        let line = marks + content
        return fences == nil && underline.isEmpty && MarkdownParser.underlineLevel(length: line.count) { line[$0] } > 0
    }

    /// Changes a rule or text so that it can't make a heading of the text above it. It looks
    /// the same.
    mutating func separateFromTextAbove() {
        if marks.isEmpty {
            content.insert(Char.backslash, at: content.firstIndex(of: Char.equals) ?? 0)
        } else {
            marks = marks.map { $0 == Char.hyphen ? Char.asterisk : $0 }
        }
    }

    func canBeUnderlined(by next: RowDraft) -> Bool {
        guard isText, next.quoteDepth == quoteDepth else { return false }
        let line = quote + content
        return MarkdownParser.canBeUnderlined(NSString(units: line), NSRange(location: 0, length: line.count))
    }
}

/// The two ends of a range on screen.
private struct Ends {
    var first: Int
    var last: Int
    /// Places in the text of these rows.
    var start: Int
    var end: Int
    var head: MarkdownDocument.Line
    var tail: MarkdownDocument.Line

    var isOneRow: Bool { first == last }
    var hasHead: Bool { start > 0 }
    var hasTail: Bool { end < tail.text.count }
}

private extension MarkdownDocument.Line {
    var isCode: Bool { if case .code = block.kind { true } else { false } }
    var isItem: Bool { if case .item = block.kind { true } else { false } }
    var isHeading: Bool { if case .heading = block.kind { true } else { false } }
    var isRule: Bool { block.kind == .rule }
    var quote: [unichar] { Array(prefix[..<quoteLength]) }
    /// For a heading with a line below it, those that it has once it changes.
    var marks: [unichar] {
        underlineLevel > 0 ? Array(repeating: Char.hash, count: underlineLevel) + [Char.space] : Array(prefix[quoteLength...])
    }

    func part(_ range: Range<Int>) -> LineDraft {
        isCode ? LineDraft(literal: Array(text.units[range])) : text.slice(range)
    }

    /// The marks of the item after this one.
    var nextMarks: [unichar] {
        guard case .ordered(let number, let delimiter)? = item?.kind else { return marks }
        return numbered(number + 1, delimiter)
    }

    func numbered(_ number: Int, _ delimiter: Character) -> [unichar] {
        guard let item else { return marks }
        return Array(marks[..<item.indent.length]) + Array("\(number)\(delimiter)".utf16) + [marks.last ?? Char.space]
    }
}

extension MarkdownDocument {
    private func ends(of range: NSRange) -> Ends {
        let start = min(range.location, shownLength), end = min(NSMaxRange(range), shownLength)
        let first = row(atShown: start), last = row(atShown: end)
        let head = line(atRow: first.row), tail = line(atRow: last.row)
        return Ends(
            first: first.row, last: last.row, start: min(start - first.shownStart, head.text.count),
            end: min(end - last.shownStart, tail.text.count), head: head, tail: tail
        )
    }

    private func isTitle(_ row: Int) -> Bool { hasTitle && row == 0 }

    // MARK: - Writing rows

    private func draft(ofRow row: Int) -> RowDraft {
        let line = line(atRow: row)
        var draft: RowDraft
        if line.isCode {
            draft = RowDraft(code: line.text.units, in: fences(around: row))
            if !rows[row].isWithoutLine { draft.quote = line.quote }
        } else {
            draft = RowDraft(rule: line.underlineLevel > 0 ? [] : line.marks, quote: line.quote)
            draft.content = line.text.content
            draft.count = line.text.count
            if line.underlineLevel > 0 {
                let end = position(ofRow: row).sourceStart + Int(rows[row].source) - Int(rows[row].lineBreak)
                draft.underline = source.units(in: NSRange(end - Int(rows[row].closing)..<end))
            }
        }
        draft.lineBreak = lineBreak(ofRow: row)
        return draft
    }

    private func lineBreak(ofRow row: Int) -> [unichar] {
        let start = position(ofRow: row).sourceStart, length = Int(rows[row].lineBreak)
        return source.units(in: NSRange(location: start + Int(rows[row].source) - length, length: length))
    }

    private func fences(around row: Int) -> RowDraft.Fences {
        var first = row, last = row
        while !rows[first].isFirstOfCode { first -= 1 }
        while !rows[last].isLastOfCode { last += 1 }
        let start = position(ofRow: first).sourceStart
        let end = position(ofRow: last).sourceStart + Int(rows[last].source) - Int(rows[last].lineBreak)
        let opening = source.units(in: NSRange(location: start, length: Int(rows[first].opening)))
        let closing = source.units(in: NSRange(location: end - Int(rows[last].closing), length: Int(rows[last].closing)))
        return RowDraft.Fences(
            id: first, opening: opening, closing: rows[last].isWithoutLine ? [Char.lineFeed] + closing : closing,
            quote: Array(opening[..<MarkdownParser.quoteLength(opening)])
        )
    }

    /// A draft of a row with other text, or with other styles. The rest stays as it is.
    private func draft(ofRow row: Int, _ line: Line, _ text: LineDraft) -> RowDraft {
        var draft = draft(ofRow: row)
        if line.underlineLevel > 0 {
            draft.set(text)
        } else {
            let resolved = text.resolved(after: line.prefix)
            draft.content = resolved.content
            draft.count = resolved.count
        }
        return draft
    }

    /// Keeps rules, and text such as `===`, from making headings of the text above them.
    private static func separateUnderlines(in drafts: inout [RowDraft]) {
        for index in drafts.indices.dropFirst() where drafts[index].isUnderline && drafts[index - 1].canBeUnderlined(by: drafts[index]) {
            drafts[index].separateFromTextAbove()
        }
    }

    /// The change that puts `drafts` in place of rows. The selection is in places in the text of
    /// the drafts.
    private func edit(
        _ replaced: ClosedRange<Int>, _ drafts: [RowDraft], select start: (row: Int, unit: Int), to end: (row: Int, unit: Int)? = nil
    ) -> DocumentEdit {
        var first = replaced.lowerBound, last = replaced.upperBound
        var drafts = drafts, start = start, end = end ?? start
        func prepend(from row: Int) {
            let added = (row..<first).map { draft(ofRow: $0) }
            drafts = added + drafts
            start.row += added.count
            end.row += added.count
            first = row
        }

        // A line of code that would end its block needs longer fences around all of it.
        for index in drafts.indices {
            guard let fences = drafts[index].fences, let mark = MarkdownParser.fence(drafts[index].content),
                  let opening = fences.mark, mark.closes(opening)
            else { continue }
            let id = fences.id
            if id >= 0, id < first { prepend(from: id) }
            while last + 1 < rows.count, rows[last + 1].isCode, !rows[last + 1].isFirstOfCode {
                last += 1
                drafts.append(draft(ofRow: last))
            }
            let more = Array(repeating: mark.character, count: mark.count + 1 - opening.count)
            for other in drafts.indices where drafts[other].fences?.id == id {
                drafts[other].fences?.opening.insert(contentsOf: more, at: fences.opening.firstIndex(of: mark.character)!)
                drafts[other].fences?.closing.insert(contentsOf: more, at: fences.closing.firstIndex(of: mark.character)!)
            }
        }
        // A fence without a partner above could take a new one for it.
        var hasNewFence = drafts.contains { $0.fences != nil }
        if hasNewFence, let loose = rows[..<first].firstIndex(where: \.isLooseFence) { prepend(from: loose) }
        // The same goes for one in a quote that ended here, and doesn't any more.
        if hasLooseFenceInQuote, !hasNewFence {
            let depth = rows[first...last].reduce(Int32.max) { min($0, $1.quoteDepth) }
            if drafts.allSatisfy({ $0.quoteDepth > depth }) {
                hasNewFence = true
                let end = rows[..<first].lastIndex { $0.quoteDepth <= depth }.map { $0 + 1 } ?? 0
                if let loose = rows[end..<first].firstIndex(where: \.isLooseFence) { prepend(from: loose) }
            }
        }
        if hasNewFence { for index in drafts.indices { drafts[index].escapeFence() } }

        // Text that comes to stand above a rule must not become a heading, and the rule must stay.
        if drafts[0].isUnderline, first > 0, !rows[first - 1].isCode, draft(ofRow: first - 1).canBeUnderlined(by: drafts[0]) {
            drafts[0].separateFromTextAbove()
        }
        Self.separateUnderlines(in: &drafts)
        while last + 1 < rows.count, rows[last + 1].isUnderline {
            var next = draft(ofRow: last + 1)
            guard drafts[drafts.count - 1].canBeUnderlined(by: next) else { break }
            next.separateFromTextAbove()
            drafts.append(next)
            last += 1
        }

        // The last row of a text has no line break until another one follows.
        for index in drafts.indices.dropLast() where drafts[index].lineBreak.isEmpty { drafts[index].lineBreak = [Char.lineFeed] }

        // Whether blocks of code go on beyond the rows that are replaced.
        let before = first > 0 && rows[first - 1].isCode && !rows[first - 1].isLastOfCode ? (fences: fences(around: first - 1), lineBreak: lineBreak(ofRow: first - 1)) : nil
        let after = last + 1 < rows.count && rows[last + 1].isCode && !rows[last + 1].isFirstOfCode ? fences(around: last + 1) : nil
        let new = Self.source(of: drafts, after: before, before: after)

        let from = position(ofRow: first)
        let to = position(ofRow: last).sourceStart + Int(rows[last].source)
        let old = source.units(in: NSRange(from.sourceStart..<to))
        var same = 0
        while same < min(old.count, new.count), old[same] == new[same] { same += 1 }
        var sameEnd = 0
        while sameEnd < min(old.count, new.count) - same, old[old.count - 1 - sameEnd] == new[new.count - 1 - sameEnd] { sameEnd += 1 }

        func shown(_ place: (row: Int, unit: Int)) -> Int {
            drafts[..<place.row].reduce(from.shownStart) { $0 + $1.count + $1.lineBreak.count } + place.unit
        }
        return DocumentEdit(
            range: NSRange(from.sourceStart + same..<to - sameEnd),
            replacement: NSString(units: Array(new[same..<new.count - sameEnd])),
            selection: NSRange(shown(start)..<max(shown(start), shown(end)))
        )
    }

    private static func source(
        of drafts: [RowDraft], after before: (fences: RowDraft.Fences, lineBreak: [unichar])?, before after: RowDraft.Fences?
    ) -> [unichar] {
        var source: [unichar] = []
        if let before, drafts.first?.fences?.id != before.fences.id {
            source += before.fences.closing.dropFirstLineBreak + before.lineBreak
        }
        for (index, draft) in drafts.enumerated() {
            let isLast = index == drafts.count - 1
            let lineBreak = draft.lineBreak.isEmpty && !isLast ? [Char.lineFeed] : draft.lineBreak
            guard let fences = draft.fences else {
                source += draft.quote + draft.marks + draft.content + draft.underline + lineBreak
                continue
            }
            if (index == 0 ? before?.fences.id : drafts[index - 1].fences?.id) != fences.id { source += fences.opening }
            source += draft.quote + draft.content
            if (isLast ? after?.id : drafts[index + 1].fences?.id) != fences.id { source += fences.closing }
            source += lineBreak
        }
        if let after, drafts.last?.fences?.id != after.id { source += after.opening }
        return source
    }

    // MARK: - Text

    /// The style of text that replaces the units from `start` to `end`. `typed` has whether it's
    /// bold, italic, underlined and struck through. Links and code go on only in their middle, or there would be
    /// no way to write behind them.
    private func style(from start: Int, to end: Int, in text: LineText, typed: InlineStyle) -> InlineStyle {
        var style = typed
        if start < end {
            style.link = text.styles[start].link
            style[.code] = text.styles[start][.code]
        } else if start > 0, start < text.count {
            let left = text.styles[start - 1], right = text.styles[start]
            if left.link == right.link { style.link = left.link }
            style[.code] = left[.code] && right[.code] && left.link == right.link
        }
        return style
    }

    /// Replaces a part of the text on screen. Exactly that part changes, whatever the text is: it
    /// is never read as Markdown.
    func edit(replacing range: NSRange, with string: [unichar], typed: InlineStyle = .plain) -> DocumentEdit? {
        let ends = ends(of: range)
        guard !string.isEmpty || !ends.isOneRow || ends.start < ends.end else { return nil }
        return edit(ends, with: string.lines, typed: typed)
    }

    private func edit(_ ends: Ends, with lines: [[unichar]], typed: InlineStyle, continuesList: Bool = false) -> DocumentEdit {
        let head = ends.head, tail = ends.tail
        let rows = ends.first...ends.last
        let lineBreak = lineBreak(ofRow: ends.last)
        // What is left of the last row keeps its look if nothing is left of the first one.
        let isTail = !ends.isOneRow && !ends.hasHead && ends.hasTail && !isTitle(ends.first)

        if lines.count == 1 {
            let inserted = lines[0], place = ends.start + inserted.count
            let model = isTail ? tail : head
            if model.isRule {
                // There is no text in a rule. It goes behind it.
                if inserted.isEmpty { return edit(rows, [with(draft(ofRow: ends.first), lineBreak)], select: (0, 0)) }
                let text = with(RowDraft(quote: head.quote, LineDraft(literal: inserted)), lineBreak)
                return ends.isOneRow
                    ? edit(rows, [draft(ofRow: ends.first), text], select: (1, place)) : edit(rows, [text], select: (0, place))
            }
            var draft: RowDraft
            if model.isCode {
                draft = RowDraft(
                    code: Array(head.text.units[..<ends.start]) + inserted + Array(tail.text.units[ends.end...]),
                    in: fences(around: isTail ? ends.last : ends.first), quote: model.quote.isEmpty ? nil : model.quote
                )
            } else {
                draft = RowDraft(quote: model.quote, marks: model.marks)
                if ends.isOneRow {
                    let style = style(from: ends.start, to: ends.end, in: head.text, typed: typed)
                    draft.set(head.text.replacing(ends.start..<ends.end, with: LineDraft(literal: inserted), style: style))
                } else {
                    let joined = (head.part(0..<ends.start) + tail.part(ends.end..<tail.text.count)).resolved(after: draft.prefix)
                    let style = style(from: ends.start, to: ends.start, in: joined, typed: typed)
                    draft.set(
                        inserted.isEmpty || joined.count < ends.start ? LineDraft(joined)
                            : joined.replacing(ends.start..<ends.start, with: LineDraft(literal: inserted), style: style)
                    )
                }
            }
            return edit(rows, [with(draft, lineBreak)], select: (0, place))
        }

        // The start of the first row with the first line, and the end of the last with the last.
        var drafts: [RowDraft] = []
        let first = head.part(0..<ends.start) + LineDraft(literal: lines[0])
        let last = LineDraft(literal: lines[lines.count - 1]) + tail.part(ends.end..<tail.text.count)
        let isMoved = ends.isOneRow && !ends.hasHead && lines[0].isEmpty && ends.hasTail && head.isHeading && !isTitle(ends.first)
        let fences = head.isCode ? fences(around: ends.first) : nil
        func row(_ text: LineDraft) -> RowDraft {
            fences.map { RowDraft(code: text.units, in: $0, quote: head.quote.isEmpty ? nil : head.quote) } ?? RowDraft(quote: head.quote, text)
        }
        if head.isRule {
            drafts = ends.isOneRow ? [draft(ofRow: ends.first)] : []
            if !lines[0].isEmpty || drafts.isEmpty { drafts.append(row(first)) }
        } else {
            drafts = [head.isCode || isMoved ? row(first) : RowDraft(quote: head.quote, marks: head.marks, first)]
        }
        for line in lines[1..<lines.count - 1] { drafts.append(row(LineDraft(literal: line))) }
        if ends.isOneRow {
            if isMoved {
                drafts.append(RowDraft(quote: head.quote, marks: head.marks, last))
            } else if continuesList, head.isItem {
                drafts.append(RowDraft(quote: head.quote, marks: head.nextMarks, last))
            } else {
                drafts.append(row(last))
            }
        } else if tail.isCode {
            drafts.append(RowDraft(code: last.units, in: self.fences(around: ends.last)))
        } else {
            drafts.append(RowDraft(quote: tail.quote, marks: tail.isRule ? [] : tail.marks, last))
        }
        drafts[drafts.count - 1].lineBreak = lineBreak
        let caret = (row: drafts.count - 1, unit: lines[lines.count - 1].count)
        guard continuesList, ends.isOneRow, head.isItem else { return edit(rows, drafts, select: caret) }
        let following = renumbered(after: ends.last, following: head)
        return edit(ends.first...ends.last + following.count, drafts + following, select: caret)
    }

    private func with(_ draft: RowDraft, _ lineBreak: [unichar]) -> RowDraft {
        var draft = draft
        draft.lineBreak = lineBreak
        return draft
    }

    /// The items after a row with their new numbers, when another one has come after `item`.
    /// Skips nested lines, and ends with the last one that changes.
    private func renumbered(after row: Int, following item: Line) -> [RowDraft] {
        guard case .ordered(var number, let delimiter)? = item.item?.kind, let indent = item.item?.indent.length else { return [] }
        number += 2
        var drafts: [RowDraft] = [], changed = 0
        for next in row + 1..<max(rows.count, row + 1) {
            guard !rows[next].isCode else { break }
            let line = line(atRow: next)
            guard let found = line.item, line.quote == item.quote, found.indent.length >= indent else { break }
            var draft = draft(ofRow: next)
            if found.indent.length == indent {
                guard case .ordered(let old, delimiter) = found.kind else { break }
                if old != number {
                    draft.marks = line.numbered(number, delimiter)
                    changed = drafts.count + 1
                }
                number += 1
            }
            drafts.append(draft)
        }
        return Array(drafts[..<changed])
    }

    // MARK: - Return and backspace

    /// Return: goes on with a list, quote or code, ends it in an empty row, and makes a block of
    /// code from a fence.
    func editForNewline(replacing range: NSRange) -> DocumentEdit {
        let ends = ends(of: range), line = ends.head
        if ends.isOneRow, ends.start == ends.end, !isTitle(ends.first) {
            let units = line.text.units, rows = ends.first...ends.first
            let lineBreak = lineBreak(ofRow: ends.first)
            let isAtEnd = ends.end == units.count && line.text.styles.allSatisfy { $0 == .plain }
            if isAtEnd, line.block.kind == .paragraph, let fence = MarkdownParser.fence(units) {
                let indent = units.prefix { Char.isSpaceOrTab($0) }
                let quote = line.quote.last == Char.greaterThan ? line.quote + [Char.space] : line.quote
                let fences = RowDraft.Fences(
                    id: -1, opening: quote + units + [Char.lineFeed],
                    closing: [Char.lineFeed] + quote + indent + Array(repeating: fence.character, count: fence.count), quote: quote
                )
                return edit(rows, [with(RowDraft(code: [], in: fences), lineBreak)], select: (0, 0))
            }
            if isAtEnd, line.block.kind == .paragraph, units.count >= 3, let mark = units.first,
               mark == Char.asterisk || mark == Char.underscore, units.allSatisfy({ $0 == mark }) {
                return edit(rows, [RowDraft(rule: units, quote: line.quote), with(RowDraft(quote: line.quote), lineBreak)], select: (1, 0))
            }
            if units.allSatisfy(Char.isWhitespace) {
                if line.isItem || line.block.quoteDepth > 0 && line.block.kind == .paragraph {
                    return editRemovingBlock(ofRow: ends.first, line)
                }
                if line.isCode, self.rows[ends.first].isLastOfCode, !self.rows[ends.first].isFirstOfCode {
                    return edit(rows, [with(RowDraft(quote: line.quote), lineBreak)], select: (0, 0))
                }
            }
        }
        return edit(ends, with: [[], []], typed: .plain, continuesList: true)
    }

    /// Backspace at the start of a row takes away what the row is, before it joins two rows.
    func editForBackspace(at place: Int) -> DocumentEdit? {
        let ends = ends(of: NSRange(location: place, length: 0))
        guard ends.start == 0, !isTitle(ends.first), ends.head.block != .paragraph else { return nil }
        // Only the first line of code is at the start of something.
        guard !ends.head.isCode || rows[ends.first].isFirstOfCode else { return nil }
        return editRemovingBlock(ofRow: ends.first, ends.head)
    }

    private func editRemovingBlock(ofRow row: Int, _ line: Line) -> DocumentEdit {
        var quote = line.quote
        if line.block.kind == .paragraph { quote = Self.removingLevel(from: quote) }
        let draft = RowDraft(quote: quote, line.isRule ? LineDraft(literal: []) : line.part(0..<line.text.count))
        return edit(row...row, [with(draft, lineBreak(ofRow: row))], select: (0, 0))
    }

    private static func removingLevel(from quote: [unichar]) -> [unichar] {
        Array(quote.drop { $0 == Char.greaterThan }.isEmpty ? [] : quote[1...].drop { Char.isSpaceOrTab($0) })
    }

    // MARK: - Completing marks

    /// The edit that turns the marks that end just before `place` into formatting, once the last
    /// of them has been typed. Before that, they are text. Also the style of what is typed next.
    func editCompletingMarks(at place: Int) -> (edit: DocumentEdit, typed: InlineStyle)? {
        let ends = ends(of: NSRange(location: place, length: 0)), line = ends.head, text = line.text
        guard ends.start > 0, !line.isCode, !line.isRule, !text.isLong, !text.styles[ends.start - 1][.code] else { return nil }
        if text.units[ends.start - 1] == Char.space || text.units[ends.start - 1] == Char.hyphen {
            return isTitle(ends.first) ? nil : editCompletingBlock(ends).map { ($0, .plain) }
        }
        guard let completed = text.completingMarks(at: ends.start, after: line.prefix) else { return nil }
        let draft = draft(ofRow: ends.first, line, LineDraft(completed.text))
        return (edit(ends.first...ends.first, [draft], select: (0, completed.caret)), completed.typed)
    }

    private func editCompletingBlock(_ ends: Ends) -> DocumentEdit? {
        let line = ends.head, units = line.text.units
        guard line.block.kind == .paragraph, line.text.styles[..<ends.start].allSatisfy({ $0 == .plain }) else { return nil }
        let typed = Array(units[..<ends.start])
        let lineBreak = lineBreak(ofRow: ends.first)
        if typed.last == Char.hyphen {
            // macOS can make a dash of the first two.
            let rule = Array("---".utf16)
            guard typed.count == units.count, typed == rule || typed == Array("—-".utf16) else { return nil }
            return edit(ends.first...ends.first, [with(RowDraft(rule: rule, quote: line.quote), lineBreak)], select: (0, 0))
        }
        let source = NSString(units: typed)
        let parsed = MarkdownParser.parseLine(source, NSRange(location: 0, length: typed.count))
        // The whole of it has to be the mark, and only one of a quote.
        guard parsed.block != .rule, parsed.contentRange.location == typed.count, parsed.quoteDepth <= 1,
              parsed.quoteDepth == 0 || parsed.block == .paragraph
        else { return nil }
        let isQuote = parsed.quoteDepth == 1
        let draft = RowDraft(
            quote: isQuote ? line.quote + typed : line.quote, marks: isQuote ? [] : typed, line.text.slice(ends.start..<units.count)
        )
        return edit(ends.first...ends.first, [with(draft, lineBreak)], select: (0, 0))
    }
}

// MARK: - Commands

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

// MARK: - Copying and pasting

extension MarkdownDocument {
    /// The Markdown for a part of the text on screen. What a row is comes with it if the
    /// selection goes on behind that row; words from a heading are only words.
    func markdown(in range: NSRange) -> String {
        let ends = ends(of: range)
        guard !ends.isOneRow else {
            guard ends.start < ends.end else { return "" }
            if ends.head.isCode { return String(utf16CodeUnits: Array(ends.head.text.units[ends.start..<ends.end]), count: ends.end - ends.start) }
            let part = ends.head.text.slice(ends.start..<ends.end)
            let text = part.resolved(after: []).content
            return String(utf16CodeUnits: text, count: text.count)
        }
        // Up to the start of a row leaves out that row.
        let last = ends.end == 0 ? ends.last - 1 : ends.last
        var drafts = (ends.first...last).map { draft(ofRow: $0) }
        func cut(_ index: Int, _ line: Line, _ range: Range<Int>, keepsMarks: Bool) {
            if line.isCode {
                drafts[index].content = Array(line.text.units[range])
            } else {
                var draft = RowDraft(quote: line.quote, marks: keepsMarks ? line.marks : [], line.text.slice(range))
                draft.lineBreak = drafts[index].lineBreak
                drafts[index] = draft
            }
        }
        if ends.hasHead { cut(0, ends.head, ends.start..<ends.head.text.count, keepsMarks: false) }
        if ends.end > 0 {
            if ends.hasTail { cut(drafts.count - 1, ends.tail, 0..<ends.end, keepsMarks: true) }
            drafts[drafts.count - 1].lineBreak = []
        }
        Self.separateUnderlines(in: &drafts)
        let text = Self.source(of: drafts, after: nil, before: nil)
        return String(utf16CodeUnits: text, count: text.count)
    }

    /// Puts Markdown in place of a part of the text on screen.
    func editPasting(_ markdown: String, over range: NSRange, typed: InlineStyle = .plain) -> DocumentEdit? {
        let ends = ends(of: range), head = ends.head
        let pasted = MarkdownDocument(markdown)
        guard pasted.source.length > 0 else { return edit(replacing: range, with: []) }
        guard !head.isCode else { return edit(replacing: range, with: pasted.source.units) }

        let isInTitle = isTitle(ends.first)
        let last = pasted.rows.count - 1
        var drafts = pasted.rows.indices.map { row in
            var draft = pasted.draft(ofRow: row)
            // Not the id of a block that is here already.
            if let id = draft.fences?.id { draft.fences?.id = -2 - id }
            return draft
        }
        if (rows.contains { $0.isCode || $0.isLooseFence }) {
            for row in pasted.rows.indices where pasted.rows[row].isLooseFence { drafts[row].escapeFence() }
        }
        let firstLine = pasted.line(atRow: 0), lastLine = pasted.line(atRow: last)
        let lineBreak = lineBreak(ofRow: ends.last)
        let tailText = ends.tail.part(ends.end..<ends.tail.text.count)

        /// A line as text for the middle of another one, where its marks can't be marks.
        func inline(_ line: Line) -> LineDraft {
            line.isCode ? LineDraft(literal: line.text.units) : LineDraft(literal: line.prefix) + LineDraft(line.text)
        }

        if last == 0 {
            if head.isRule, ends.isOneRow {
                return edit(ends.first...ends.last, [draft(ofRow: ends.first), with(drafts[0], lineBreak)], select: (1, drafts[0].count))
            }
            let isText = firstLine.block == .paragraph
            if ends.hasHead || isInTitle || isText && !head.isRule {
                return editInserting(ends.hasHead || !isInTitle ? inline(firstLine) : LineDraft(firstLine.text), ends, typed: typed)
            }
            // At the start of a row, the row becomes what was pasted.
            var row = drafts[0]
            let count = row.count
            if ends.hasTail, row.fences != nil || firstLine.isRule {
                let rest = RowDraft(quote: ends.tail.quote, marks: ends.tail.marks, tailText)
                return edit(ends.first...ends.last, [row, with(rest, lineBreak)], select: (0, count))
            }
            if ends.hasTail { row.set(LineDraft(firstLine.text) + tailText) }
            return edit(ends.first...ends.last, [with(row, lineBreak)], select: (0, count))
        }

        // The first line goes on the row that it's pasted in, if both are text.
        let isFirstText = !firstLine.isCode && !firstLine.isRule
        var kept = 0
        if ends.hasHead || isInTitle {
            var row = RowDraft(quote: head.quote, marks: head.marks)
            let before = head.part(0..<ends.start)
            if isFirstText {
                row.set(before + (isInTitle && !ends.hasHead ? LineDraft(firstLine.text) : inline(firstLine)))
                row.lineBreak = drafts[0].lineBreak
                drafts[0] = row
            } else {
                row.set(before)
                drafts.insert(row, at: 0)
                kept = 1
            }
        } else if head.isRule {
            if ends.isOneRow { drafts.insert(draft(ofRow: ends.first), at: 0); kept = 1 }
        } else if firstLine.block == .paragraph, !head.marks.isEmpty || !head.quote.isEmpty, firstLine.text.count > 0 {
            var row = RowDraft(quote: head.quote, marks: head.marks, LineDraft(firstLine.text))
            row.lineBreak = drafts[0].lineBreak
            drafts[0] = row
        }

        // What was behind it goes on the last line.
        var caret = (row: last + kept, unit: drafts[last + kept].count)
        if lastLine.text.count == 0, lastLine.block == .paragraph {
            let model = !ends.isOneRow ? ends.tail : ends.hasHead || isInTitle ? nil : head
            var row = RowDraft(quote: model?.quote ?? head.quote, marks: model.map { $0.isRule ? [] : $0.marks } ?? [], tailText)
            if !ends.isOneRow, ends.tail.isCode { row = RowDraft(code: tailText.units, in: fences(around: ends.last)) }
            if !ends.hasTail, !(model.map { $0.isCode } ?? false) { row = RowDraft() }
            drafts[caret.row] = row
            caret.unit = 0
        } else if ends.hasTail {
            if lastLine.isCode || lastLine.isRule {
                drafts.append(RowDraft(quote: ends.tail.quote, marks: ends.tail.isRule ? [] : ends.tail.marks, tailText))
            } else {
                drafts[caret.row].set(LineDraft(lastLine.text) + tailText)
                caret.unit = lastLine.text.count
            }
        }
        drafts[drafts.count - 1].lineBreak = lineBreak
        return edit(ends.first...ends.last, drafts, select: caret)
    }

    private func editInserting(_ text: LineDraft, _ ends: Ends, typed: InlineStyle) -> DocumentEdit {
        let model = !ends.isOneRow && !ends.hasHead && ends.hasTail && !isTitle(ends.first) && !ends.tail.isCode ? ends.tail : ends.head
        var row = RowDraft(quote: model.quote, marks: model.marks)
        var line = ends.head.text, range = ends.start..<(ends.isOneRow ? ends.end : ends.start)
        if !ends.isOneRow {
            line = (ends.head.part(0..<ends.start) + ends.tail.part(ends.end..<ends.tail.text.count)).resolved(after: row.prefix)
            range = min(range.lowerBound, line.count)..<min(range.lowerBound, line.count)
        }
        let style = style(from: range.lowerBound, to: range.upperBound, in: line, typed: typed)
        // In code, and in the text of a link, marks can't be anything but text.
        let inserted = style[.code] || style.link != nil ? LineDraft(literal: text.candidate ?? text.units) : text
        row.set(line.replacing(range, with: inserted, style: style))
        row.lineBreak = lineBreak(ofRow: ends.last)
        return edit(ends.first...ends.last, [row], select: (0, ends.start + inserted.units.count))
    }
}

private extension [unichar] {
    /// The lines, without their line breaks.
    var lines: [[unichar]] {
        var lines: [[unichar]] = [[]]
        var previous: unichar = 0
        for unit in self {
            defer { previous = unit }
            if unit == Char.lineFeed, previous == Char.carriageReturn { continue }
            if unit == Char.lineFeed || unit == Char.carriageReturn || unit == Char.paragraphSeparator {
                lines.append([])
            } else {
                lines[lines.count - 1].append(unit)
            }
        }
        return lines
    }

    var dropLastLineBreak: [unichar] {
        var units = self
        while let last = units.last, last == Char.lineFeed || last == Char.carriageReturn || last == Char.paragraphSeparator { units.removeLast() }
        return units
    }

    var dropFirstLineBreak: [unichar] {
        Array(drop { $0 == Char.lineFeed || $0 == Char.carriageReturn || $0 == Char.paragraphSeparator })
    }
}

extension MarkdownParser {
    static func fence(_ line: [unichar]) -> Fence? { fence(length: line.count) { line[$0] } }

    static func quoteLength(_ line: [unichar]) -> Int { quote(length: line.count) { line[$0] }.length }
}
