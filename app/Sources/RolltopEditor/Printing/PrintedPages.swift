import AppKit
import CoreText

/// Pages that are ready to be drawn, on any thread.
public struct PrintedPages: @unchecked Sendable {
    struct Page {
        var lines: Range<Int>
        /// Where they begin, from the top of the text.
        var tops: [CGFloat]
    }

    let style: EditorStyle
    /// For the header.
    let title: String?
    let options: PrintOptions
    let frame: PageFrame
    let rows: [PrintRow]
    let lines: [PrintLine]
    let pages: [Page]

    public var count: Int { pages.count }

    /// Draws page `index`, from 0, with the top left of the paper at the origin and y downwards.
    public func draw(_ index: Int, in context: CGContext) {
        guard pages.indices.contains(index) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // The text stands upright although y goes down.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        drawHeaderAndFooter(index, in: context)
        let page = pages[index]
        drawCode(page, in: context)
        drawQuoteBars(page, in: context)
        for (line, top) in zip(page.lines, page.tops) { draw(lines[line], top: frame.text.minY + top, in: context) }
    }

    // MARK: Text

    private func draw(_ line: PrintLine, top: CGFloat, in context: CGContext) {
        let row = rows[line.row], column = frame.text
        let baseline = top + line.above
        if row.kind == .rule {
            let indent = CGFloat(row.quoteDepth) * (row.decoration?.quoteStep ?? 0)
            context.setFillColor(style.ruleColor.cgColor)
            context.fill(CGRect(x: row.isRightToLeft ? column.minX : column.minX + indent, y: baseline - row.font.xHeight / 2, width: column.width - indent, height: 0.75))
            return
        }
        let indent = row.paragraph.headIndent
        if line.isFirst, case .marker(let marker, let trailing) = row.decoration?.kind {
            let text = label(marker, font: style.bodyFont)
            let x = row.isRightToLeft ? column.maxX - indent + trailing : column.minX + indent - trailing - width(of: text)
            draw(text, x: x, baseline: baseline, in: context)
        }
        guard let text = line.text else { return }
        let x = row.isRightToLeft ? column.maxX - indent - line.width : column.minX + indent
        drawBackgrounds(of: text, x: x, baseline: baseline, in: context)
        draw(text, x: x, baseline: baseline, in: context)
        drawStrikethrough(of: text, x: x, baseline: baseline, in: context)
    }

    private func draw(_ line: CTLine, x: CGFloat, baseline: CGFloat, in context: CGContext) {
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, context)
    }

    /// Code between text has a background.
    private func drawBackgrounds(of line: CTLine, x: CGFloat, baseline: CGFloat, in context: CGContext) {
        forEachRun(of: line, x: x) { attributes, run in
            guard let color = attributes[NSAttributedString.Key.printedBackground] else { return }
            context.setFillColor(color as! CGColor)
            context.fill(CGRect(x: run.x, y: baseline - run.ascent, width: run.width, height: run.ascent + run.descent))
        }
    }

    /// Core Text underlines text, but doesn't strike it through.
    private func drawStrikethrough(of line: CTLine, x: CGFloat, baseline: CGFloat, in context: CGContext) {
        forEachRun(of: line, x: x) { attributes, run in
            guard let style = attributes[NSAttributedString.Key.strikethroughStyle] as? Int, style != 0,
                  let font = attributes[NSAttributedString.Key.font] as? NSFont
            else { return }
            let thickness = max(font.underlineThickness, 0.5)
            context.setFillColor(.black)
            context.fill(CGRect(x: run.x, y: baseline - (font.xHeight + thickness) / 2, width: run.width, height: thickness))
        }
    }

    private func forEachRun(
        of line: CTLine, x: CGFloat, _ body: (NSDictionary, (x: CGFloat, width: CGFloat, ascent: CGFloat, descent: CGFloat)) -> Void
    ) {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return }
        for run in runs {
            var ascent: CGFloat = 0, descent: CGFloat = 0, start = CGPoint.zero
            let width = CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, nil)
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &start)
            body(CTRunGetAttributes(run), (x + start.x, width, ascent, descent))
        }
    }

    // MARK: Around the text

    private func drawCode(_ page: Page, in context: CGContext) {
        let padding = PrintLayout.codePadding(style)
        context.setFillColor(style.codeBackgroundColor.cgColor)
        var start = 0
        while start < page.tops.count {
            guard rows[lines[page.lines.lowerBound + start].row].kind == .code else {
                start += 1
                continue
            }
            var end = start + 1
            while end < page.tops.count {
                let line = lines[page.lines.lowerBound + end], row = rows[line.row]
                // Another block can follow at once.
                if row.kind != .code || (row.codeEnds.isFirst && line.isFirst) { break }
                end += 1
            }
            let top = page.tops[start] - padding.top
            let bottom = page.tops[end - 1] + lines[page.lines.lowerBound + end - 1].height + padding.bottom
            // Beside the bars of a quote.
            let row = rows[lines[page.lines.lowerBound + start].row]
            let indent = CGFloat(row.quoteDepth) * (row.decoration?.quoteStep ?? 0)
            let rect = CGRect(
                x: frame.text.minX + (row.isRightToLeft ? 0 : indent), y: frame.text.minY + top,
                width: frame.text.width - indent, height: bottom - top
            )
            let radius = min(4, rect.width / 2, rect.height / 2)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
            start = end
        }
    }

    private func drawQuoteBars(_ page: Page, in context: CGContext) {
        context.setFillColor(style.quoteBarColor.cgColor)
        let depths = page.lines.map { rows[lines[$0].row].quoteDepth }
        for level in 0..<(depths.max() ?? 0) {
            var start = 0
            while let first = depths[start...].firstIndex(where: { $0 > level }) {
                // One bar for all lines of the quote, so that there are no gaps.
                let end = depths[first...].firstIndex { $0 <= level } ?? depths.count
                let top = page.tops[first], bottom = page.tops[end - 1] + lines[page.lines.lowerBound + end - 1].height
                let row = rows[lines[page.lines.lowerBound + first].row]
                let x = CGFloat(level) * (row.decoration?.quoteStep ?? 0)
                context.fill(CGRect(
                    x: row.isRightToLeft ? frame.text.maxX - x - 2 : frame.text.minX + x, y: frame.text.minY + top, width: 2, height: bottom - top
                ))
                start = end
            }
        }
    }

    // MARK: Header and footer

    /// The title is on the left of the header, and on the right if the page number is on the
    /// left. It ends before it reaches the number.
    private func drawHeaderAndFooter(_ index: Int, in context: CGContext) {
        let font = style.typeface.font(size: PageFrame.smallSize(style))
        let column = frame.text
        var room = column.width
        if options.hasPageNumbers {
            let number = label(String(index + 1), font: font)
            let width = width(of: number)
            let x = switch options.numberAlignment {
            case .left: column.minX
            case .center: column.midX - width / 2
            case .right: column.maxX - width
            }
            let top = options.numberEdge == .header ? frame.headerTop : frame.footerTop
            draw(number, x: x, baseline: top + font.ascender, in: context)
            if options.numberEdge == .header {
                room = (options.numberAlignment == .center ? (room - width) / 2 : room - width) - style.textSize * 1.5
            }
        }
        guard let title, room > 0 else { return }
        let whole = label(title, font: font)
        guard let shown = CTLineCreateTruncatedLine(whole, room, .end, label("…", font: font)) else { return }
        let isOnRight = options.hasPageNumbers && options.numberEdge == .header && options.numberAlignment == .left
        draw(shown, x: isOnRight ? column.maxX - width(of: shown) : column.minX, baseline: frame.headerTop + font.ascender, in: context)
    }

    private func label(_ text: String, font: NSFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .printedColor: CGColor.black,
        ]))
    }

    private func width(of line: CTLine) -> CGFloat { CTLineGetTypographicBounds(line, nil, nil, nil) }
}
