import AppKit
import CoreText
import Synchronization

/// Lays out a note or letter for paper.
///
/// Three steps, each of which needs the one before: reading the Markdown, breaking it into
/// lines, and filling pages. The first two take a moment for a very long text, so call
/// `prepare` off the main thread. Lines depend only on the paper's width, and so a changed
/// option only fills the pages again. Works on any thread, and nothing changes the text.
public final class PrintLayout: @unchecked Sendable {
    let style: EditorStyle
    private let title: String
    private let rows: [PrintRow]
    /// The title in `rows`, with the empty rows around it. Empty if there is none.
    private let titleRows: Range<Int>
    /// The lines for the width that was asked for last.
    private let lines = Mutex<(width: CGFloat, lines: [PrintLine])>((-1, []))

    public init(_ text: PrintedText) {
        style = text.style
        title = text.title
        let facts = PrintRow.rows(ofFacts: text.facts, style: style)
        rows = facts + PrintRow.rows(of: text.markdown, hasTitle: text.hasTitle, style: style)
        var end = facts.count
        if !text.hasTitle {
            while end < rows.count, rows[end].isSpace { end += 1 }
            guard end < rows.count, rows[end].kind == .heading, !text.title.isEmpty else {
                titleRows = 0..<0
                return
            }
        }
        end = min(end + 1, rows.count)
        while end < rows.count, rows[end].isSpace { end += 1 }
        titleRows = facts.count..<end
    }

    /// Breaks the text into lines for `paper`, so that `pages` is fast.
    public func prepare(for paper: PrintPaper) {
        _ = lines(width: PageFrame(paper, style: style, hasHeader: false, hasFooter: false).text.width)
    }

    /// The pages with `options`.
    public func pages(on paper: PrintPaper, options: PrintOptions) -> PrintedPages {
        let hasNumber = options.hasPageNumbers
        let hasTitle = options.title == .header && !title.isEmpty
        let frame = PageFrame(
            paper, style: style, hasHeader: hasTitle || (hasNumber && options.numberEdge == .header),
            hasFooter: hasNumber && options.numberEdge == .footer
        )
        var lines = lines(width: frame.text.width)
        if options.title != .firstPage { lines.removeAll { titleRows.contains($0.row) } }
        return PrintedPages(
            style: style, title: hasTitle ? title : nil, options: options, frame: frame, rows: rows, lines: lines,
            pages: fill(lines, height: frame.text.height)
        )
    }

    private func lines(width: CGFloat) -> [PrintLine] {
        lines.withLock { known in
            if known.width != width { known = (width, rows.lines(width: width)) }
            return known.lines
        }
    }

    // MARK: Pages

    /// Around the lines of a block of code, inside of its background.
    static func codePadding(_ style: EditorStyle) -> (top: CGFloat, bottom: CGFloat) {
        ((style.textSize * 0.35).rounded(), (style.textSize * 0.55).rounded())
    }

    private func fill(_ lines: [PrintLine], height: CGFloat) -> [PrintedPages.Page] {
        let padding = Self.codePadding(style)
        func isCode(_ line: Int) -> Bool { rows[lines[line].row].kind == .code }
        var pages: [PrintedPages.Page] = []
        var start = 0
        while true {
            while start < lines.count, rows[lines[start].row].isSpace { start += 1 }
            guard start < lines.count else { break }
            var tops: [CGFloat] = []
            var bottom: CGFloat = isCode(start) ? padding.top : 0
            var end = start
            while end < lines.count {
                let line = lines[end], row = rows[line.row]
                var top = bottom
                if end > start, line.isFirst { top += rows[lines[end - 1].row].paragraph.paragraphSpacing + row.paragraph.paragraphSpacingBefore }
                let needed = top + line.height + (row.kind == .code ? padding.bottom : 0)
                // The first one goes on the page even if there is no room for it.
                if end > start, needed > height { break }
                tops.append(top)
                bottom = top + line.height
                end += 1
            }
            if end < lines.count {
                // Unless nothing on the page could begin the next one.
                var next = end
                while next > start, !lines[next].canStartPage { next -= 1 }
                if next > start { end = next }
            }
            pages.append(PrintedPages.Page(lines: start..<end, tops: Array(tops.prefix(end - start))))
            start = end
        }
        // Also an empty text has a page.
        return pages.isEmpty ? [PrintedPages.Page(lines: 0..<0, tops: [])] : pages
    }
}

/// Where the text, the header and the footer go. From the top left of the paper.
struct PageFrame: Equatable {
    var text: CGRect
    /// Where the line of the header begins, and the one of the footer.
    var headerTop: CGFloat
    var footerTop: CGFloat

    static func smallSize(_ style: EditorStyle) -> CGFloat { (style.textSize * 0.85 * 2).rounded() / 2 }

    /// They are in the margins. If those are too small, the text makes room.
    init(_ paper: PrintPaper, style: EditorStyle, hasHeader: Bool, hasFooter: Bool) {
        let margins = paper.margins, unprintable = paper.unprintable
        let line = (Self.smallSize(style) * 1.4).rounded(.up), gap = (style.textSize * 1.5).rounded()
        let top = max(margins.top, unprintable.top + (hasHeader ? line + gap : 0))
        let bottom = max(margins.bottom, unprintable.bottom + (hasFooter ? line + gap : 0))
        let left = max(margins.left, unprintable.left), right = max(margins.right, unprintable.right)
        text = CGRect(
            x: left, y: top,
            width: max(paper.size.width - left - right, style.textSize), height: max(paper.size.height - top - bottom, style.textSize)
        )
        headerTop = top - gap - line
        footerTop = text.maxY + gap
    }
}
