import Foundation

// Edits for typing, Return and Backspace, and for marks that are complete.

extension MarkdownDocument {
    // MARK: - Text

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
}
