import AppKit
import CoreText
import PDFKit
@testable import RolltopEditor
import Testing

/// Printed pages, some of them as a PDF that is only in memory. Places are from the top left of
/// the paper.
@Suite struct PrintLayoutTests {
    private static let paper = PrintPaper(size: CGSize(width: 595, height: 842), margins: .init(top: 90, left: 72, bottom: 90, right: 72))
    private static let words = "The quick brown fox jumps over the lazy dog and goes on. "

    private func pages(
        _ markdown: String, title: String = "Title", facts: [String] = [], options: PrintOptions = PrintOptions(),
        paper: PrintPaper = paper, style: EditorStyle = .standard
    ) -> PrintedPages {
        PrintLayout(PrintedText(title: title, facts: facts, markdown: markdown, style: style)).pages(on: paper, options: options)
    }

    // MARK: Reading pages

    private func pdf(_ pages: PrintedPages, paper: PrintPaper = paper) throws -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: paper.size)
        let context = try #require(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        for page in 0..<pages.count {
            context.beginPDFPage(nil)
            context.translateBy(x: 0, y: paper.size.height)
            context.scaleBy(x: 1, y: -1)
            pages.draw(page, in: context)
            context.endPDFPage()
        }
        context.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    /// Where the only occurrence of `text` is. Nil if there is none.
    private func place(of text: String, in document: PDFDocument, page index: Int = 0) throws -> CGRect? {
        let page = try #require(document.page(at: index))
        let whole = try #require(page.string) as NSString
        let range = whole.range(of: text)
        guard range.location != NSNotFound else { return nil }
        #expect(whole.range(of: text, options: .backwards) == range, "\(text) is there twice")
        let bounds = try #require(page.selection(for: range)).bounds(for: page)
        return CGRect(x: bounds.minX, y: page.bounds(for: .mediaBox).height - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    private func bitmap(_ pages: PrintedPages, page: Int = 0) throws -> [UInt8] {
        let (width, height) = (595, 842)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(.white)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            pages.draw(page, in: context)
        }
        return pixels
    }

    // MARK: What is on the page

    @Test func formattedTextHasNoMarks() throws {
        let pages = pages("""
        # A *walk*

        Up **bold** _slanted_ <u>under</u> [a link](https://example.com/x) `code`

        ## Smaller
        - One
        12. Twelve
        > Quoted

        ---
        ```swift
        let x = 1
        ```
        """)
        let document = try pdf(pages)
        #expect(document.pageCount == 1)
        let page = try #require(document.page(at: 0))
        let lines = try #require(page.string).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines == ["A walk", "Up bold slanted under a link code", "Smaller", "• One", "12. Twelve", "Quoted", "let x = 1", "1"])
        func font(_ word: String) -> String { self.font(of: word, in: pages)?.fontName ?? "" }
        #expect(font("Up").contains("SourceSerif4-Regular"))
        #expect(font("bold").contains("Bold"))
        #expect(font("slanted").contains("It"))
        #expect(font("code").contains("PlexMono"))
        #expect(font("Smaller").contains("Bold"))
        // The text of the PDF has them, too, so it isn't a picture.
        #expect(try #require(page.attributedString).length == #require(page.string).utf16.count)
    }

    private func font(of word: String, in pages: PrintedPages) -> NSFont? {
        for row in pages.rows {
            let range = (row.text.string as NSString).range(of: word)
            if range.location != NSNotFound { return row.text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont }
        }
        return nil
    }

    @Test func theUsersFontInASizeForPaper() throws {
        for (screen, size) in [(12, 9), (17, 11), (20, 13), (28, 16)] as [(CGFloat, CGFloat)] {
            #expect(PrintedText(title: "", markdown: "", style: EditorStyle(textSize: screen)).textSize == size)
        }
        let font = try #require(self.font(of: "Words", in: pages("# Title\n\nWords", style: EditorStyle(typeface: .inter, textSize: 20))))
        #expect(font.fontName.contains("Inter") && font.pointSize == 13)
    }

    @Test func pagesAreBlackOnWhiteInEveryTheme() throws {
        let pages = pages("# Title\n\nText [link](https://example.com) `code`\n\n> Quote\n\n---\n\n- One")
        var images: [[UInt8]] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                images.append((try? bitmap(pages)) ?? [])
            }
        }
        #expect(!images[0].isEmpty && images[0] == images[1])
        let pixels = stride(from: 0, to: images[0].count, by: 4).map { images[0][$0..<$0 + 3] }
        #expect(pixels.allSatisfy { $0.max()! - $0.min()! <= 1 })
        #expect(pixels.contains { $0.max()! < 20 })
        #expect(pixels[0].min() == 255)
    }

    @Test func struckText() throws {
        let plain = pages("# Title\n\nWords")
        var rows = plain.rows
        let last = rows.count - 1, text = NSMutableAttributedString(attributedString: rows[last].text)
        text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: text.length))
        rows[last].text = text
        let struck = PrintedPages(
            style: plain.style, title: nil, options: plain.options, frame: plain.frame, rows: rows,
            lines: plain.lines.dropLast() + rows[last].lines(index: last, width: plain.frame.text.width), pages: plain.pages
        )
        #expect(try bitmap(struck) != bitmap(plain))
    }

    @Test func factsAreAboveALetter() throws {
        let facts = ["From: Ben", "To: Ada", "Date: 3 December 2026 at 09:12"]
        for title in PrintOptions.Title.allCases {
            let document = try pdf(pages("# Hello\n\nDear Ada", title: "Hello", facts: facts, options: PrintOptions(title: title)))
            let places = try facts.map { try #require(try place(of: $0, in: document)).minY }
            #expect(places == places.sorted())
            #expect(try #require(try place(of: "Dear", in: document)).minY > places[2])
            let heading = try place(of: "Hello", in: document)
            switch title {
            case .off: #expect(heading == nil)
            case .firstPage: #expect(try #require(heading).minY > places[2])
            case .header: #expect(try #require(heading).maxY < places[0])
            }
        }
    }

    /// In a letter only a heading is a title, and nothing else goes away with it.
    @Test func aLetterIsPrintedAsItWasWritten() throws {
        func lines(_ markdown: String, title: String, _ option: PrintOptions.Title) -> [(text: String, isHeading: Bool)] {
            let text = PrintedText(title: title, facts: ["From: Ben"], markdown: markdown, hasTitle: false, style: .standard)
            let pages = PrintLayout(text).pages(on: Self.paper, options: PrintOptions(title: option))
            return pages.lines.map { pages.rows[$0.row] }.filter { $0.text.length > 0 }.map { ($0.text.string, $0.kind == .heading) }
        }
        for option in PrintOptions.Title.allCases {
            for start in ["", "\n\n"] {
                let untitled = lines(start + "Dear Ada\n\n# Later", title: "", option)
                #expect(untitled.map(\.text) == ["From: Ben", "Dear Ada", "Later"])
                #expect(untitled.map(\.isHeading) == [false, false, true])
                let titled = lines(start + "## Hello\n\nDear Ada", title: "Hello", option)
                #expect(titled.map(\.text) == ["From: Ben"] + (option == .firstPage ? ["Hello"] : []) + ["Dear Ada"])
            }
        }
    }

    @Test func anEmptyTextIsAPage() {
        for text in ["", "# ", "\n\n\n"] {
            for title in PrintOptions.Title.allCases { #expect(pages(text, title: "", options: PrintOptions(title: title)).count == 1) }
        }
        // Nor do empty lines at the end make one.
        #expect(pages("# A\n\nB" + String(repeating: "\n", count: 500)).count == 1)
    }

    @Test func rightToLeftTextIsOnTheRight() {
        let pages = pages("# Title\n\nשלום לכולם\n- שלום\n\nHello")
        let rows = pages.lines.map { pages.rows[$0.row] }
        #expect(rows.map(\.isRightToLeft) == [false, false, true, true, false, false])
    }

    // MARK: Options

    @Test(arguments: PrintOptions.Title.allCases, PrintOptions.Edge.allCases)
    func everyOption(title: PrintOptions.Title, edge: PrintOptions.Edge) throws {
        let body = (1...120).map { "Row \($0)." }.joined(separator: "\n")
        for hasNumbers in [true, false] {
            for alignment in PrintOptions.Alignment.allCases {
                let options = PrintOptions(title: title, hasPageNumbers: hasNumbers, numberAlignment: alignment, numberEdge: edge)
                let document = try pdf(pages("# Zebra\n\n" + body, title: "Zebra", options: options))
                #expect(document.pageCount == 4)
                for index in 0..<document.pageCount {
                    let page = try #require(document.page(at: index)?.string)
                    let lines = page.split(separator: "\n").map(String.init)
                    let heading = try place(of: "Zebra", in: document, page: index)
                    switch title {
                    case .off: #expect(heading == nil)
                    case .firstPage: #expect((heading == nil) == (index > 0))
                    case .header:
                        let heading = try #require(heading)
                        #expect(heading.maxY < 90 && heading.height < 20)
                        let isOnRight = hasNumbers && edge == .header && alignment == .left
                        #expect(abs(isOnRight ? heading.maxX - 523 : heading.minX - 72) < 1)
                    }
                    // Alone on its line in the footer, and beside the title in the header.
                    let number = try numberPlace(index + 1, in: document, page: index, above: edge == .header)
                    #expect((number != nil) == hasNumbers, "\(lines)")
                    if let number {
                        let place = switch alignment {
                        case .left: number.minX - 72
                        case .center: number.midX - 595.0 / 2
                        case .right: number.maxX - 523
                        }
                        #expect(abs(place) < 1)
                        #expect(edge == .header ? number.maxY < 90 : number.minY > 752)
                    }
                }
                let rows = try (0..<document.pageCount).flatMap { index in
                    try #require(document.page(at: index)?.string).matches(of: /Row (\d+)\./).map { Int($0.1)! }
                }
                #expect(rows == Array(1...120))
            }
        }
    }

    /// The page number in the margin above or below the text.
    private func numberPlace(_ number: Int, in document: PDFDocument, page index: Int, above: Bool) throws -> CGRect? {
        let page = try #require(document.page(at: index))
        let height = page.bounds(for: .mediaBox).height
        let string = try #require(page.string) as NSString
        for match in (string as String).ranges(of: String(number)) {
            let range = NSRange(match, in: string as String)
            guard let bounds = page.selection(for: range)?.bounds(for: page) else { continue }
            let place = CGRect(x: bounds.minX, y: height - bounds.maxY, width: bounds.width, height: bounds.height)
            if above ? place.maxY < 90 : place.minY > height - 90 { return place }
        }
        return nil
    }

    @Test(arguments: PrintOptions.Alignment.allCases)
    func aLongTitleLeavesRoomForThePageNumber(alignment: PrintOptions.Alignment) throws {
        let title = String(repeating: "Zebra ", count: 40)
        let options = PrintOptions(title: .header, numberAlignment: alignment, numberEdge: .header)
        let document = try pdf(pages("# \(title)\n\nText", title: title, options: options))
        let page = try #require(document.page(at: 0))
        let string = try #require(page.string) as NSString
        func bounds(_ text: String, _ options: NSString.CompareOptions = []) throws -> CGRect {
            try #require(page.selection(for: string.range(of: text, options: options))).bounds(for: page)
        }
        let number = try bounds("1"), start = try bounds("Zebra"), end = try bounds("Zeb", .backwards)
        #expect(start.minX >= 71 && end.maxX <= 524)
        // PDFKit doesn't tell where the "…" is, which is after `end`.
        #expect(alignment == .left ? number.maxX + 10 < start.minX : end.maxX + 20 < number.minX)
        #expect(string.contains("Text"))
    }

    @Test func smallMarginsMakeRoomForTheHeader() throws {
        let paper = PrintPaper(size: CGSize(width: 300, height: 400), margins: .init(5), unprintable: .init(12))
        let options = PrintOptions(title: .header, numberEdge: .footer)
        let pages = pages("# Zebra\n\n" + String(repeating: Self.words, count: 60), title: "Zebra", options: options, paper: paper)
        let document = try pdf(pages, paper: paper)
        #expect(pages.count > 1)
        let title = try #require(try place(of: "Zebra", in: document))
        #expect(title.minY >= 11 && title.maxY < pages.frame.text.minY && title.minX >= 12)
        #expect(pages.frame.footerTop > pages.frame.text.maxY && pages.frame.footerTop + 12 < 388)
        // Without them, the text gets the room.
        let plain = self.pages("# Zebra\n\nText", options: PrintOptions(title: .off, hasPageNumbers: false), paper: paper)
        #expect(plain.frame.text == CGRect(x: 12, y: 12, width: 276, height: 376))
    }

    // MARK: Page breaks

    /// Checks what is true of all pages.
    private func check(_ pages: PrintedPages, _ location: SourceLocation = #_sourceLocation) {
        let height = pages.frame.text.height
        var next = 0
        for (index, page) in pages.pages.enumerated() {
            let isLastPage = index == pages.count - 1
            // Only empty lines are left out.
            #expect((next..<page.lines.lowerBound).allSatisfy { pages.rows[pages.lines[$0].row].isSpace }, sourceLocation: location)
            next = page.lines.upperBound
            #expect(page.tops.count == page.lines.count, sourceLocation: location)
            var end: CGFloat = 0
            for (line, top) in zip(page.lines, page.tops) {
                #expect(top >= end - 0.001, sourceLocation: location)
                end = top + pages.lines[line].height
            }
            #expect(end <= height || page.lines.count == 1, sourceLocation: location)
            guard !isLastPage, let last = page.lines.last(where: { !pages.rows[pages.lines[$0].row].isSpace }) else { continue }
            let line = pages.lines[last], following = pages.lines[next...].first { !pages.rows[$0.row].isSpace }
            #expect(pages.rows[line.row].kind != .heading, "A heading is alone at the end of page \(index + 1)", sourceLocation: location)
            if line.isFirst, !line.isLast { Issue.record("The first line is alone on page \(index + 1)", sourceLocation: location) }
            if let following, following.isLast, !following.isFirst { Issue.record("The last line is alone on page \(index + 2)", sourceLocation: location) }
        }
        #expect(pages.lines[next...].allSatisfy { pages.rows[$0.row].isSpace }, sourceLocation: location)
    }

    @Test func pagesBreakWhereTheyShould() {
        // Everything reaches the end of a page once.
        for offset in 0..<50 {
            let text = "# Title\n" + String(repeating: "Row\n", count: offset)
                + "## Heading\n\n### Another\n\n" + String(repeating: Self.words, count: 5) + "\n\n- Item\n\n"
                + "## Code\n```\n" + String(repeating: "let x = 1\n", count: 12) + "```\n> " + String(repeating: Self.words, count: 4) + "\n"
            for title in PrintOptions.Title.allCases { check(pages(text, options: PrintOptions(title: title))) }
        }
    }

    @Test func codeStaysTogether() {
        var cuts: Set<Int> = []
        for (rows, isCut) in [(6, false), (12, true)] {
            for offset in 20..<50 {
                let text = "# T\n" + String(repeating: "Row\n", count: offset) + "```\n" + String(repeating: "x\n", count: rows) + "```\nEnd"
                let pages = pages(text)
                let counts = pages.pages.map { page in page.lines.count { pages.rows[pages.lines[$0].row].kind == .code } }.filter { $0 > 0 }
                #expect(counts.reduce(0, +) == rows)
                #expect(isCut ? counts.allSatisfy { $0 >= 2 } : counts == [rows])
                if isCut { cuts.insert(counts.count) }
            }
        }
        #expect(cuts == [1, 2])
    }

    /// What can't be kept together is cut all the same.
    @Test func nothingIsTooLongForAPage() {
        for text in [
            "# " + String(repeating: Self.words, count: 300), "## A\n" + String(repeating: "## B\n", count: 200),
            "```\n" + String(repeating: Self.words, count: 300) + "\n```", "> " + String(repeating: Self.words, count: 300),
        ] {
            let pages = pages("# T\n\n" + text)
            #expect(pages.count > 2)
            #expect(pages.pages.dropLast().allSatisfy { $0.tops.last! > pages.frame.text.height * 0.8 || $0.lines.lowerBound == 0 })
            for page in pages.pages { #expect(page.tops.last! + pages.lines[page.lines.upperBound - 1].height <= pages.frame.text.height) }
        }
        // Not even a line fits here.
        let tiny = PrintPaper(size: CGSize(width: 40, height: 20), margins: .init(8))
        #expect(pages("# T\n\none two three", paper: tiny).count > 2)
    }

    // MARK: Long lines

    @Test func longLinesAndWordsWrap() {
        for text in [String(repeating: "x", count: 3000), String(repeating: Self.words, count: 400), String(repeating: "السلام عليكم ", count: 800)] {
            for prefix in ["", "- ", "> > ", "```\n"] {
                let pages = pages("# T\n" + prefix + text + (prefix == "```\n" ? "\n```" : ""))
                let lines = pages.lines.filter { $0.row == 1 }
                let indent = pages.rows[1].paragraph.headIndent - pages.rows[1].paragraph.tailIndent
                var visible: [CGFloat] = []
                for line in lines { visible.append(line.width - CTLineGetTrailingWhitespaceWidth(line.text!)) }
                #expect(visible.allSatisfy { $0 + indent <= pages.frame.text.width + 0.5 })
                // The text is cut into pieces to lay it out, and that doesn't show.
                #expect(visible.dropLast().allSatisfy { $0 + indent > pages.frame.text.width * 0.8 })
                #expect(lines.reduce(0) { $0 + CTLineGetStringRange($1.text!).length } == pages.rows[1].text.length)
            }
        }
    }

    @Test func pagesDoNotDependOnWhatWasAskedBefore() {
        let text = PrintedText(title: "T", markdown: "# T\n\n" + String(repeating: Self.words + "\n\n", count: 200), style: .standard)
        let layout = PrintLayout(text)
        var wide = Self.paper
        wide.size = CGSize(width: 842, height: 595)
        let first = layout.pages(on: Self.paper, options: PrintOptions())
        #expect(layout.pages(on: wide, options: PrintOptions()).count != first.count)
        let again = layout.pages(on: Self.paper, options: PrintOptions())
        #expect(again.pages.map(\.lines) == first.pages.map(\.lines) && again.pages.map(\.tops) == first.pages.map(\.tops))
    }
}
