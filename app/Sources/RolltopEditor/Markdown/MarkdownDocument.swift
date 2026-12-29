import Foundation

/// A Markdown text and how it shows: without the marks.
///
/// The text on screen has one row for each line of the source, and each UTF-16 unit of a row is
/// one of its line. What a line is, such as a list item, is an attribute of the row and has no
/// characters in it. A fenced block of code has a row for each line of code; the fences belong
/// to its first and last row. The `===` or `---` that makes a heading belongs to the row above it.
///
/// The source changes only through `apply`, which parses the lines around the change again.
/// `DocumentEdits.swift` finds the change for an edit to what shows. Two kinds of places are used
/// here, both in UTF-16 units: in the source, and "shown" ones in the text on screen.
final class MarkdownDocument {
    /// What a row is, apart from its text.
    struct Block: Equatable {
        enum Kind: Equatable {
            case paragraph
            case heading(Int)
            /// `indent` is in spaces.
            case item(marker: String, indent: Int)
            case rule
            case code(isFirst: Bool, isLast: Bool)
        }

        var quoteDepth = 0
        var kind = Kind.paragraph

        static let paragraph = Block()
    }

    /// Lengths of a row's parts. There can be hundreds of thousands, so it has only what finding
    /// a place takes, and the line is parsed again when it's needed.
    struct Row {
        /// The whole length in the source: opening fence, line, closing fence and line break.
        var source: Int32
        /// The whole length on screen, with the line break.
        var shown: Int32
        /// The opening fence with its line break, before the first line of code.
        var opening: Int32 = 0
        /// The closing fence, with the line break before it, after the last line of code. Or the
        /// line that makes a heading of the row.
        var closing: Int32 = 0
        var quoteDepth: Int32 = 0
        var lineBreak: UInt8
        var isCode = false
        /// Whether no part of the line has marks.
        var isPlain = true
        /// Whether it's a fence without a partner, which shows as text.
        var isLooseFence = false
        /// The level of a heading that has a line of `===` or `---` below it, or 0.
        var underlineLevel: UInt8 = 0
        /// Whether it would make a heading of text above it.
        var isUnderline = false
        /// Whether its fences follow each other, so that the closing one has no line break before it.
        var isWithoutLine = false

        var isFirstOfCode: Bool { isCode && opening > 0 }
        var isLastOfCode: Bool { isCode && closing > 0 }
    }

    /// Something that a change does to the text on screen.
    struct Change {
        /// What to replace, and with what.
        var range: NSRange
        var replacement: NSString
        /// The rows that may look different now, after the replacement.
        var restyled: NSRange
    }

    /// Shows an empty last row that isn't a plain paragraph. TextKit gives the end of the text no
    /// paragraph of its own, so there would be no place for a bullet.
    static let placeholder: unichar = 0x200B

    let source: NSMutableString
    private(set) var rows: [Row] = []
    /// The length of the text on screen, without the placeholder.
    private(set) var shownLength = 0
    private(set) var hasPlaceholder = false
    /// Whether the first line is a `TitleLine`, which stays a heading.
    let hasTitle: Bool
    /// Whether a quote has a fence without a partner. If a line that ends the quote changes, the
    /// fence could find one.
    private(set) var hasLooseFenceInQuote = false

    init(_ text: String, hasTitle: Bool = false) {
        source = NSMutableString(string: text)
        self.hasTitle = hasTitle
        findAllRows()
    }

    private func findAllRows() {
        rows = Self.rows(of: source, in: NSRange(location: 0, length: source.length), findsCode: true)
        finger = Position(row: 0, shownStart: 0, sourceStart: 0)
        hasLooseFenceInQuote = rows.contains { $0.isLooseFence && $0.quoteDepth > 0 }
        didChangeRows(by: rows.reduce(0) { $0 + Int($1.shown) } - shownLength)
    }

    /// The whole text as it shows, with the placeholder.
    var shownText: NSString {
        shownText(rows.indices, at: Position(row: 0, shownStart: 0, sourceStart: 0), isEnd: true)
    }

    /// Appends the text of rows as it shows, without the placeholder.
    private func append(_ range: Range<Int>, sourceStart: Int, to text: NSMutableString) {
        var start = sourceStart
        var plainStart = start
        func flush(to end: Int) {
            if end > plainStart { text.append(source.substring(with: NSRange(location: plainStart, length: end - plainStart))) }
        }
        for index in range {
            let row = rows[index], end = start + Int(row.source)
            // Most rows are the same as their source, so copy many at once.
            if row.shown != row.source {
                flush(to: start)
                let parsed = line(at: index, sourceStart: start)
                text.append(NSString(units: parsed.text.units) as String)
                if row.lineBreak > 0 { text.append(source.substring(with: NSRange(location: end - Int(row.lineBreak), length: Int(row.lineBreak)))) }
                plainStart = end
            }
            start = end
        }
        flush(to: start)
    }

    // MARK: - Finding rows

    struct Position {
        var row: Int
        /// Where the row starts.
        var shownStart: Int
        var sourceStart: Int
    }

    /// The row found last, from which the next one mostly isn't far.
    private var finger = Position(row: 0, shownStart: 0, sourceStart: 0)

    /// The row with a place on screen. The place after a line break is in the next row.
    func row(atShown place: Int) -> Position {
        find { $0.shownStart <= place }
    }

    func row(atSource place: Int) -> Position {
        find { $0.sourceStart <= place }
    }

    func position(ofRow row: Int) -> Position {
        find { $0.row <= row }
    }

    /// The last row that `isBefore` allows.
    private func find(_ isBefore: (Position) -> Bool) -> Position {
        while finger.row > 0, !isBefore(finger) {
            finger.row -= 1
            finger.shownStart -= Int(rows[finger.row].shown)
            finger.sourceStart -= Int(rows[finger.row].source)
        }
        while finger.row + 1 < rows.count {
            var next = finger
            next.shownStart += Int(rows[next.row].shown)
            next.sourceStart += Int(rows[next.row].source)
            next.row += 1
            guard isBefore(next) else { break }
            finger = next
        }
        return finger
    }

    // MARK: - Reading rows

    struct Line {
        var block: Block
        /// The marks before the text, without an opening fence.
        var prefix: [unichar]
        var text: LineText
        /// What the marks after a quote's are.
        var item: MarkdownListItem?
        var quoteLength = 0
        /// See `Row`. The prefix has no marks for it.
        var underlineLevel = 0
    }

    private var lineCache: [(row: Int, line: Line)] = []

    /// The line of a row, parsed.
    func line(atRow row: Int) -> Line {
        if let known = lineCache.first(where: { $0.row == row }) { return known.line }
        let line = line(at: row, sourceStart: position(ofRow: row).sourceStart)
        if lineCache.count > 3 { lineCache.removeFirst() }
        lineCache.append((row, line))
        return line
    }

    private func line(at index: Int, sourceStart: Int) -> Line {
        let row = rows[index]
        let range = NSRange(
            location: sourceStart + Int(row.opening),
            length: Int(row.source) - Int(row.opening) - Int(row.closing) - Int(row.lineBreak)
        )
        guard !row.isCode else {
            let units = source.units(in: range)
            let quote = MarkdownParser.quote(length: units.count, limit: Int(row.quoteDepth)) { units[$0] }.length
            return Line(
                block: Self.codeBlock(row), prefix: Array(units[..<quote]), text: LineText(literal: Array(units[quote...])), quoteLength: quote
            )
        }
        var line = Self.line(MarkdownParser.parseLine(source, range), in: source)
        if row.underlineLevel > 0 {
            line.underlineLevel = Int(row.underlineLevel)
            line.block.kind = .heading(line.underlineLevel)
        }
        return line
    }

    private static func codeBlock(_ row: Row) -> Block {
        Block(quoteDepth: Int(row.quoteDepth), kind: .code(isFirst: row.isFirstOfCode, isLast: row.isLastOfCode))
    }

    static func line(_ line: MarkdownLine, in text: NSString) -> Line {
        let prefix = NSRange(location: line.range.location, length: line.contentRange.location - line.range.location)
        return Line(
            block: block(of: line, in: text), prefix: text.units(in: prefix), text: LineText(line, in: text), item: line.listItem,
            quoteLength: line.quote.length
        )
    }

    private static func block(of line: MarkdownLine, in text: NSString) -> Block {
        let kind: Block.Kind
        switch line.block {
        case .paragraph: kind = .paragraph
        case .heading(let heading): kind = .heading(heading.level)
        case .rule: kind = .rule
        case .listItem(let item):
            let indent = text.units(in: item.indent).reduce(0) { $0 + ($1 == Char.tab ? 4 : 1) }
            let marker = item.isOrdered ? text.substring(with: item.marker) : "•"
            kind = .item(marker: marker, indent: indent)
        }
        return Block(quoteDepth: line.quoteDepth, kind: kind)
    }

    /// Goes through the rows that `range` on screen touches. `range` is that of the row, with its
    /// line break and the placeholder.
    func forEachRow(in range: NSRange, _ body: (_ range: NSRange, _ block: Block, _ text: LineText?) -> Void) {
        var position = row(atShown: range.location)
        repeat {
            let row = rows[position.row]
            let isLast = position.row == rows.count - 1
            let shown = NSRange(location: position.shownStart, length: Int(row.shown) + (isLast && hasPlaceholder ? 1 : 0))
            if row.isCode {
                body(shown, Self.codeBlock(row), nil)
            } else if row.isPlain, row.shown == row.source {
                body(shown, .paragraph, nil)
            } else if row.isPlain {
                let contents = NSRange(location: position.sourceStart, length: Int(row.source) - Int(row.closing) - Int(row.lineBreak))
                var block = Self.block(of: MarkdownParser.parseLine(source, contents, limit: -1), in: source)
                if row.underlineLevel > 0 { block.kind = .heading(Int(row.underlineLevel)) }
                body(shown, block, nil)
            } else {
                let line = line(at: position.row, sourceStart: position.sourceStart)
                body(shown, line.block, line.text)
            }
            position.shownStart += Int(row.shown)
            position.sourceStart += Int(row.source)
            position.row += 1
        } while position.row < rows.count && position.shownStart < NSMaxRange(range)
    }

    /// The parts of the rows that `range` on screen touches that are code, in order.
    func code(in range: NSRange) -> [NSRange] {
        var code: [NSRange] = []
        forEachRow(in: range) { row, block, text in
            if case .code = block.kind { return code.append(row) }
            guard let text else { return }
            var start: Int?
            for index in 0...text.count {
                let isCode = index < text.count && text.styles[index][.code]
                if isCode, start == nil { start = index }
                if !isCode, let from = start {
                    code.append(NSRange(location: row.location + from, length: index - from))
                    start = nil
                }
            }
        }
        return code
    }

    // MARK: - Places

    /// Where a place on screen is in the source. At the edge of marks, this is before them.
    func sourcePlace(ofShown place: Int) -> Int {
        let place = min(place, shownLength)
        let position = row(atShown: place)
        let line = line(atRow: position.row)
        let index = place - position.shownStart
        let content = position.sourceStart + Int(rows[position.row].opening) + line.prefix.count
        if index == 0 { return content }
        return content + line.text.places[min(index, line.text.count) - 1] + 1
    }

    /// The nearest place on screen for one in the source.
    func shownPlace(ofSource place: Int) -> Int {
        let position = row(atSource: min(place, source.length))
        let line = line(atRow: position.row)
        let inContent = place - position.sourceStart - Int(rows[position.row].opening) - line.prefix.count
        return position.shownStart + line.text.index(at: max(0, inContent))
    }

    // MARK: - Changing the source

    /// Replaces a part of the source.
    func apply(_ range: NSRange, _ replacement: NSString) -> Change {
        let delta = replacement.length - range.length
        var first = row(atSource: range.location)
        // A line break could become half of another one.
        while first.row > 0, first.sourceStart == range.location, source.character(at: first.sourceStart - 1) == Char.carriageReturn {
            first = position(ofRow: first.row - 1)
        }
        var last = row(atSource: NSMaxRange(range))
        var end = last.sourceStart + Int(rows[last.row].source)

        let isInCode = isInCode(range, first, last)
        let opening = isInCode ? Int(rows[first.row].opening) : 0
        let closing = isInCode ? Int(rows[last.row].closing) + Int(rows[last.row].lineBreak) : 0
        // The lines around the change as they will be, without the fences that stay.
        let lines = NSMutableString(string: source.substring(with: NSRange(first.sourceStart + opening..<range.location)))
        lines.append(replacement as String)
        lines.append(source.substring(with: NSRange(NSMaxRange(range)..<end - closing)))

        let newLines = Self.lines(of: lines, in: NSRange(location: 0, length: lines.length), isEnd: true)
        let changesFences = !isInCode && (first.row...last.row).contains { rows[$0].isCode || rows[$0].isLooseFence }
        // A quote with code in it can have ended, or go on where it ended before.
        let depth = (first.row...last.row).reduce(Int32.max) { min($0, rows[$1].quoteDepth) }
        let newDepth = newLines.reduce(Int32.max) { min($0, $1.quoteDepth) }
        let changesQuotes = isInCode ? newDepth < depth : hasLooseFenceInQuote && newDepth != depth
        if changesFences || changesQuotes || newLines.contains(where: { $0.fence != nil }) {
            // What is code can change anywhere below.
            let before = shownText
            source.replaceCharacters(in: range, with: replacement as String)
            findAllRows()
            let after = shownText
            return Change(from: before, to: after, at: 0, restyled: NSRange(location: 0, length: after.length))
        }

        if !isInCode {
            // The first line can make a heading of the one above it, and the last one can become one.
            if newLines[0].underlineLevel > 0, first.row > 0, !rows[first.row - 1].isCode { first = position(ofRow: first.row - 1) }
            if last.row + 1 < rows.count, rows[last.row + 1].isUnderline {
                last = position(ofRow: last.row + 1)
                end = last.sourceStart + Int(rows[last.row].source)
            }
        }
        let isEnd = last.row == rows.count - 1
        let before = shownText(first.row..<last.row + 1, at: first, isEnd: isEnd)
        source.replaceCharacters(in: range, with: replacement as String)
        let region = NSRange(first.sourceStart + opening..<end + delta - closing)
        var new: [Row]
        if isInCode {
            new = Self.lines(of: source, in: region, isEnd: true).map { Self.codeRow($0, in: source, quoteDepth: depth) }
            new[0].opening = Int32(opening)
            new[0].source += Int32(opening)
            let lastRow = rows[last.row]
            new[new.count - 1].closing = lastRow.closing
            new[new.count - 1].lineBreak = lastRow.lineBreak
            new[new.count - 1].source += lastRow.closing + Int32(lastRow.lineBreak)
            new[new.count - 1].shown += Int32(lastRow.lineBreak)
        } else {
            new = Self.rows(of: source, in: region, isEnd: isEnd, findsCode: false)
        }
        let shownDelta = new.reduce(0) { $0 + Int($1.shown) } - rows[first.row...last.row].reduce(0) { $0 + Int($1.shown) }
        rows.replaceSubrange(first.row...last.row, with: new)
        finger = first
        didChangeRows(by: shownDelta)
        let after = shownText(first.row..<first.row + new.count, at: first, isEnd: isEnd)
        return Change(
            from: before, to: after, at: first.shownStart, restyled: NSRange(location: first.shownStart, length: after.length)
        )
    }

    private func didChangeRows(by delta: Int) {
        lineCache.removeAll(keepingCapacity: true)
        shownLength += delta
        hasPlaceholder = rows.last.map { $0.shown == 0 && $0.source > 0 } ?? false
    }

    private func shownText(_ range: Range<Int>, at start: Position, isEnd: Bool) -> NSString {
        let text = NSMutableString()
        append(range, sourceStart: start.sourceStart, to: text)
        if isEnd, hasPlaceholder { text.append(Self.placeholder) }
        return text
    }

    /// Whether `range` is only in the lines of one block of code, and not in its fences.
    private func isInCode(_ range: NSRange, _ first: Position, _ last: Position) -> Bool {
        guard rows[first.row].isCode, rows[last.row].isCode, range.location >= first.sourceStart + Int(rows[first.row].opening),
              !hasEmptyFences(first.row)
        else { return false }
        let lastRow = rows[last.row]
        guard NSMaxRange(range) <= last.sourceStart + Int(lastRow.source) - Int(lastRow.closing) - Int(lastRow.lineBreak) else { return false }
        return !rows[first.row..<last.row].contains(where: \.isLastOfCode)
    }

    /// Whether the row is a block of code without a line, whose fences follow each other.
    func hasEmptyFences(_ row: Int) -> Bool {
        let row = rows[row]
        guard row.isFirstOfCode, row.isLastOfCode else { return false }
        return row.isWithoutLine
    }

    // MARK: - Finding rows in a text

    private struct SourceLine {
        var range: NSRange
        var lineBreak: Int
        var hasMarks: Bool
        var quoteDepth: Int32
        /// Both inside of a quote, too.
        var fence: MarkdownParser.Fence?
        var underlineLevel: Int
    }

    /// The lines in `range`. With `isEnd`, a line break at the end has an empty line after it.
    private static func lines(of text: NSString, in range: NSRange, isEnd: Bool) -> [SourceLine] {
        var lines: [SourceLine] = []
        text.units(in: range).withUnsafeBufferPointer { units in
            var start = 0
            while true {
                let quote = MarkdownParser.quote(length: units.count - start) { units[start + $0] }
                let text = start + quote.length
                var end = text, hasMarks = false
                /// The first unit that isn't a space.
                var mark: unichar = 0
                while end < units.count {
                    let c = units[end]
                    if c == Char.lineFeed || c == Char.carriageReturn || c == Char.paragraphSeparator { break }
                    switch c {
                    case Char.backslash, Char.asterisk, Char.underscore, Char.tilde, Char.backtick, Char.openBracket, Char.lessThan: hasMarks = true
                    default: break
                    }
                    if mark == 0, !Char.isSpaceOrTab(c) { mark = c }
                    end += 1
                }
                var lineBreak = 0
                if end < units.count {
                    lineBreak = units[end] == Char.carriageReturn && end + 1 < units.count && units[end + 1] == Char.lineFeed ? 2 : 1
                }
                lines.append(SourceLine(
                    range: NSRange(location: range.location + start, length: end - start), lineBreak: lineBreak, hasMarks: hasMarks,
                    quoteDepth: Int32(quote.depth),
                    fence: mark == Char.backtick || mark == Char.tilde ? MarkdownParser.fence(length: end - text) { units[text + $0] } : nil,
                    underlineLevel: mark == Char.equals || mark == Char.hyphen
                        ? MarkdownParser.underlineLevel(length: end - text) { units[text + $0] } : 0
                ))
                start = end + lineBreak
                if lineBreak == 0 || start == units.count && !isEnd { break }
            }
        }
        return lines
    }

    private static func rows(of text: NSString, in range: NSRange, isEnd: Bool = true, findsCode: Bool) -> [Row] {
        let lines = lines(of: text, in: range, isEnd: isEnd)
        var rows: [Row] = []
        rows.reserveCapacity(lines.count)
        var next = 0
        for (opening, closing) in findsCode ? pairs(of: lines) : [] {
            append(lines[next..<opening], in: text, to: &rows)
            let first = rows.count, depth = lines[opening].quoteDepth
            for line in lines[opening + 1..<closing] { rows.append(codeRow(line, in: text, quoteDepth: depth)) }
            let fence = Int32(lines[opening].range.length + lines[opening].lineBreak)
            let end = lines[closing]
            if rows.count == first {
                rows.append(Row(
                    source: fence + Int32(end.range.length + end.lineBreak), shown: Int32(end.lineBreak), opening: fence,
                    closing: Int32(end.range.length), quoteDepth: depth, lineBreak: UInt8(end.lineBreak), isCode: true, isWithoutLine: true
                ))
            } else {
                rows[first].opening = fence
                rows[first].source += fence
                // The last line's own break is hidden with the fence after it, and the fence's shows.
                let last = rows.count - 1
                rows[last].closing = Int32(rows[last].lineBreak) + Int32(end.range.length)
                rows[last].source += Int32(end.range.length + end.lineBreak)
                rows[last].shown += Int32(end.lineBreak) - Int32(rows[last].lineBreak)
                rows[last].lineBreak = UInt8(end.lineBreak)
            }
            next = closing + 1
        }
        append(lines[next...], in: text, to: &rows)
        return rows
    }

    /// Appends the rows of lines that aren't code.
    private static func append(_ lines: ArraySlice<SourceLine>, in text: NSString, to rows: inout [Row]) {
        var index = lines.startIndex
        while index < lines.endIndex {
            let line = lines[index]
            var row = row(line, in: text)
            index += 1
            if index < lines.endIndex, lines[index].underlineLevel > 0, lines[index].quoteDepth == line.quoteDepth,
               MarkdownParser.canBeUnderlined(text, line.range) {
                // As with a fence, the line's own break is hidden, and the one behind it shows.
                let underline = lines[index]
                row.closing = Int32(line.lineBreak + underline.range.length)
                row.source += Int32(underline.range.length + underline.lineBreak)
                row.shown += Int32(underline.lineBreak - line.lineBreak)
                row.lineBreak = UInt8(underline.lineBreak)
                row.underlineLevel = UInt8(underline.underlineLevel)
                index += 1
            }
            rows.append(row)
        }
    }

    /// The fences that start and end blocks of code. One that nothing closes is ordinary text:
    /// it's probably being typed, and would make everything below it code. A block in a quote
    /// can't go on where the quote ends, which is a line with fewer marks.
    private static func pairs(of lines: [SourceLine]) -> [(opening: Int, closing: Int)] {
        let fences = lines.indices.filter { lines[$0].fence != nil }
        guard fences.count > 1 else { return [] }
        // For each fence, the longest one after it that can close one of its kind in the same
        // quote. So nothing is searched twice.
        var longest = [Int](repeating: 0, count: fences.count)
        /// For the quotes around a line, from the outermost to the innermost.
        var open: [(depth: Int32, backtick: Int, tilde: Int)] = []
        var next = fences.count - 1
        for index in (fences[0]...fences[next]).reversed() {
            let depth = lines[index].quoteDepth
            while let last = open.last, last.depth > depth { open.removeLast() }
            guard let fence = lines[index].fence else { continue }
            if open.last?.depth != depth { open.append((depth, 0, 0)) }
            let isBacktick = fence.character == Char.backtick, place = open.count - 1
            longest[next] = isBacktick ? open[place].backtick : open[place].tilde
            next -= 1
            guard !fence.hasInfo else { continue }
            if isBacktick {
                open[place].backtick = max(open[place].backtick, fence.count)
            } else {
                open[place].tilde = max(open[place].tilde, fence.count)
            }
        }
        var pairs: [(Int, Int)] = []
        var index = 0
        while index < fences.count {
            let opening = lines[fences[index]].fence!, depth = lines[fences[index]].quoteDepth
            guard longest[index] >= opening.count else {
                index += 1
                continue
            }
            var closing = index + 1
            while lines[fences[closing]].quoteDepth != depth || !lines[fences[closing]].fence!.closes(opening) { closing += 1 }
            pairs.append((fences[index], fences[closing]))
            index = closing + 1
        }
        return pairs
    }

    private static func codeRow(_ line: SourceLine, in text: NSString, quoteDepth: Int32) -> Row {
        let length = line.range.length + line.lineBreak
        let quote = quoteDepth == 0 ? 0
            : MarkdownParser.quote(length: line.range.length, limit: Int(quoteDepth)) { text.character(at: line.range.location + $0) }.length
        return Row(
            source: Int32(length), shown: Int32(length - quote), quoteDepth: quoteDepth, lineBreak: UInt8(line.lineBreak), isCode: true
        )
    }

    private static func row(_ line: SourceLine, in text: NSString) -> Row {
        let parsed = MarkdownParser.parseLine(text, line.range, limit: line.hasMarks ? MarkdownParser.longestStyledLine : -1)
        var shown = parsed.contentRange.length + line.lineBreak
        for inline in parsed.inlines {
            switch inline {
            case .emphasis(let mark): shown -= mark.opening.length + mark.closing.length
            case .strikethrough(let mark): shown -= mark.opening.length + mark.closing.length
            case .underline(let mark): shown -= mark.opening.length + mark.closing.length
            case .code(let mark): shown -= mark.opening.length + mark.closing.length
            case .link(let mark): shown -= mark.opening.length + mark.closing.length
            case .escape: shown -= 1
            }
        }
        return Row(
            source: Int32(line.range.length + line.lineBreak), shown: Int32(shown), quoteDepth: line.quoteDepth,
            lineBreak: UInt8(line.lineBreak), isPlain: parsed.inlines.isEmpty, isLooseFence: line.fence != nil,
            isUnderline: line.underlineLevel > 0
        )
    }
}

extension MarkdownDocument.Change {
    /// The difference between two versions of a part of the text on screen.
    fileprivate init(from old: NSString, to new: NSString, at location: Int, restyled: NSRange) {
        let shorter = min(old.length, new.length)
        let old = old.units, new = new.units
        var start = 0
        while start < shorter, old[start] == new[start] { start += 1 }
        // Never between the halves of an emoji.
        if start > 0, UTF16.isLeadSurrogate(old[start - 1]) { start -= 1 }
        var end = 0
        while end < shorter - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        if end > 0, UTF16.isTrailSurrogate(old[old.count - end]) { end -= 1 }
        self.init(
            range: NSRange(location: location + start, length: old.count - start - end),
            replacement: NSString(units: Array(new[start..<new.count - end])), restyled: restyled
        )
    }
}

extension NSString {
    func units(in range: NSRange) -> [unichar] {
        [unichar](unsafeUninitializedCapacity: range.length) { buffer, count in
            if let start = buffer.baseAddress { getCharacters(start, range: range) }
            count = range.length
        }
    }

    var units: [unichar] { units(in: NSRange(location: 0, length: length)) }

    /// Also for half an emoji, which one of Swift's own strings can't hold.
    convenience init(units: [unichar]) {
        self.init(characters: units, length: units.count)
    }
}

extension NSMutableString {
    func append(_ unit: unichar) { append(NSString(units: [unit]) as String) }
}
