import Foundation

// The Markdown to copy, and the edit for pasting it.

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
