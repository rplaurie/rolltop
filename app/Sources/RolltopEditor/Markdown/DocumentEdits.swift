import Foundation

// What all edits share: a draft of the rows as they will be, and the change to the source that
// writes them. The edits are in `DocumentTyping.swift`, `DocumentCommands.swift` and
// `DocumentClipboard.swift`.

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
struct RowDraft {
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
struct Ends {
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

extension MarkdownDocument.Line {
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
    func ends(of range: NSRange) -> Ends {
        let start = min(range.location, shownLength), end = min(NSMaxRange(range), shownLength)
        let first = row(atShown: start), last = row(atShown: end)
        let head = line(atRow: first.row), tail = line(atRow: last.row)
        return Ends(
            first: first.row, last: last.row, start: min(start - first.shownStart, head.text.count),
            end: min(end - last.shownStart, tail.text.count), head: head, tail: tail
        )
    }

    func isTitle(_ row: Int) -> Bool { hasTitle && row == 0 }

    // MARK: - Writing rows

    func draft(ofRow row: Int) -> RowDraft {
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

    func lineBreak(ofRow row: Int) -> [unichar] {
        let start = position(ofRow: row).sourceStart, length = Int(rows[row].lineBreak)
        return source.units(in: NSRange(location: start + Int(rows[row].source) - length, length: length))
    }

    func fences(around row: Int) -> RowDraft.Fences {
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
    func draft(ofRow row: Int, _ line: Line, _ text: LineDraft) -> RowDraft {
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
    static func separateUnderlines(in drafts: inout [RowDraft]) {
        for index in drafts.indices.dropFirst() where drafts[index].isUnderline && drafts[index - 1].canBeUnderlined(by: drafts[index]) {
            drafts[index].separateFromTextAbove()
        }
    }

    /// The change that puts `drafts` in place of rows. The selection is in places in the text of
    /// the drafts.
    func edit(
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

    static func source(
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

    func with(_ draft: RowDraft, _ lineBreak: [unichar]) -> RowDraft {
        var draft = draft
        draft.lineBreak = lineBreak
        return draft
    }

    static func removingLevel(from quote: [unichar]) -> [unichar] {
        Array(quote.drop { $0 == Char.greaterThan }.isEmpty ? [] : quote[1...].drop { Char.isSpaceOrTab($0) })
    }

    /// The style of text that replaces the units from `start` to `end`. `typed` has whether it's
    /// bold, italic, underlined and struck through. Links and code go on only in their middle, or there would be
    /// no way to write behind them.
    func style(from start: Int, to end: Int, in text: LineText, typed: InlineStyle) -> InlineStyle {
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
}

private extension [unichar] {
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
