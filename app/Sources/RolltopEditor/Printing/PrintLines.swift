import AppKit
import CoreText

/// A line on paper. Core Text's objects can be used on any thread, and this one never changes.
struct PrintLine: @unchecked Sendable {
    /// Nil for an empty one.
    var text: CTLine?
    /// Its row.
    var row: Int
    var isFirst: Bool
    var isLast: Bool
    var width: CGFloat
    /// From the top of the line to its baseline, and from there to its end.
    var above: CGFloat
    var below: CGFloat
    /// Whether a page may begin with it.
    var canStartPage = true

    var height: CGFloat { above + below }
}

extension PrintRow {
    /// Breaks the row into lines for a column of `width`.
    func lines(index: Int, width: CGFloat) -> [PrintLine] {
        let natural = font.ascender - font.descender + font.leading
        let base = natural * max(paragraph.lineHeightMultiple, 0.1)
        func line(_ text: CTLine?) -> PrintLine {
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = text.map { CTLineGetTypographicBounds($0, &ascent, &descent, nil) } ?? 0
            // Lines are the same distance apart, also with emoji in them, unless one needs more.
            return PrintLine(
                text: text, row: index, isFirst: false, isLast: false, width: width,
                above: max(base + font.descender, ascent), below: max(-font.descender, descent)
            )
        }

        var lines: [PrintLine] = []
        // On very narrow paper the text rather leaves the column than having no room at all.
        let column = max(width - paragraph.headIndent + paragraph.tailIndent, font.pointSize * 3)
        let string = text.string as NSString
        var start = 0
        while start < text.length {
            // In pieces, for the reason that `LongLineContentStorage` has.
            let end = LongLineContentStorage.pieceEnd(from: start, to: text.length, in: string)
            let isWhole = start == 0 && end == text.length
            let piece = isWhole ? text : text.attributedSubstring(from: NSRange(start..<end))
            let typesetter = CTTypesetterCreateWithAttributedString(piece)
            var location = 0
            while location < piece.length {
                var count = CTTypesetterSuggestLineBreak(typesetter, location, column)
                if count <= 0 { count = (piece.string as NSString).rangeOfComposedCharacterSequence(at: location).length }
                // The last line of a piece isn't full. It begins the next piece instead.
                if location > 0, location + count >= piece.length, end < text.length { break }
                lines.append(line(CTTypesetterCreateLine(typesetter, CFRange(location: location, length: count))))
                location += count
            }
            start += location
        }
        if lines.isEmpty { lines.append(line(nil)) }
        lines[0].isFirst = true
        lines[lines.count - 1].isLast = true
        return lines
    }
}

extension [PrintRow] {
    /// A block of code with at most this many rows is never cut.
    private static var shortCode: Int { 6 }

    /// All lines for a column of `width`. Uses all cores, because the user can wait for this.
    func lines(width: CGFloat) -> [PrintLine] {
        let size = 64
        let chunks = (count + size - 1) / size
        let rows = self
        let results = UnsafeMutableBufferPointer<[PrintLine]>.allocate(capacity: chunks)
        results.initialize(repeating: [])
        defer {
            results.deinitialize()
            results.deallocate()
        }
        nonisolated(unsafe) let slots = results
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let range = chunk * size..<Swift.min((chunk + 1) * size, rows.count)
            slots[chunk] = range.flatMap { rows[$0].lines(index: $0, width: width) }
        }
        var lines = Array<PrintLine>(results.joined())
        findPageStarts(in: &lines)
        return lines
    }

    /// Says which lines a page may begin with.
    private func findPageStarts(in lines: inout [PrintLine]) {
        var isAfterHeading = false
        var code = 0..<0
        var start = 0
        while start < lines.count {
            let index = lines[start].row, row = self[index]
            var end = start
            while !lines[end].isLast { end += 1 }
            let count = end - start + 1

            var canStart = !isAfterHeading
            if row.kind == .code {
                if !code.contains(index) {
                    var last = index
                    while !self[last].codeEnds.isLast, last + 1 < self.count, self[last + 1].kind == .code, !self[last + 1].codeEnds.isFirst { last += 1 }
                    code = index..<last + 1
                }
                if index > code.lowerBound {
                    // Two rows at least on each page.
                    canStart = code.count > Self.shortCode && index - code.lowerBound >= 2 && code.upperBound - index >= 2
                }
            }
            lines[start].canStartPage = canStart
            for line in 1..<Swift.max(count, 1) {
                // Two lines at least on each page. A line of code is rather not cut at all.
                let isCut = line >= 2 && count - line >= 2 && !(row.kind == .code && count <= 3)
                lines[start + line].canStartPage = isCut && row.kind != .heading
            }
            isAfterHeading = row.kind == .heading || (isAfterHeading && row.isSpace)
            start = end + 1
        }
    }
}
