import AppKit
@testable import RolltopEditor
import Testing

private var body: NSFont { NSFont(name: "Helvetica", size: 12)! }
private var bold: NSFont { NSFont(name: "Helvetica-Bold", size: 12)! }
private var italic: NSFont { NSFont(name: "Helvetica-Oblique", size: 12)! }
private var boldItalic: NSFont { NSFont(name: "Helvetica-BoldOblique", size: 12)! }

/// Builds rich text from (text, attributes) pieces.
private func rich(_ pieces: (String, [NSAttributedString.Key: Any])...) -> NSAttributedString {
    let result = NSMutableAttributedString()
    for (text, attributes) in pieces {
        var attributes = attributes
        if attributes[.font] == nil { attributes[.font] = body }
        result.append(NSAttributedString(string: text, attributes: attributes))
    }
    return result
}

private var underline: [NSAttributedString.Key: Any] { [.underlineStyle: NSUnderlineStyle.single.rawValue] }

private func underlined(_ font: NSFont) -> [NSAttributedString.Key: Any] { underline.merging([.font: font]) { $1 } }

/// The text that is bold, italic or underlined, to check that marks are read back.
private func covered(_ markdown: String, _ trait: InlineStyle.Trait) -> String {
    let text = MarkdownDocument(markdown).line(atRow: 0).text
    let units = zip(text.units, text.styles).filter { $0.1[trait] }.map(\.0)
    return String(utf16CodeUnits: units, count: units.count)
}

private func plain(_ text: String) -> (String, [NSAttributedString.Key: Any]) { (text, [:]) }

private func listStyle(_ format: NSTextList.MarkerFormat, depth: Int = 1) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.textLists = (0..<depth).map { _ in NSTextList(markerFormat: format, options: 0) }
    return style
}

private func headerStyle(_ level: Int) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.headerLevel = level
    return style
}

@Suite struct RichTextToMarkdown {
    @Test func inlineFormatting() {
        let text = rich(
            ("Bold", [.font: bold]), plain(" and "), ("italic", [.font: italic]), plain(" and "),
            ("both", [.font: boldItalic]), plain(" and "), ("a link", [.link: URL(string: "https://x.com")!])
        )
        #expect(RichTextMarkdownConverter.markdown(from: text) == "**Bold** and *italic* and ***both*** and [a link](https://x.com)")
    }

    @Test func spacesStayOutsideDelimiters() {
        let text = rich(plain("say"), (" hello ", [.font: bold]), plain("now"))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "say **hello** now")
    }

    @Test func adjacentBoldRunsMerge() {
        let text = rich(("one", [.font: bold]), (" ", [:]), ("two", [.font: bold]))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "**one two**")
    }

    @Test func italicInsideBoldNests() {
        let text = rich(("a ", [.font: bold]), ("b", [.font: boldItalic]), (" c", [.font: bold]))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "**a *b* c**")
    }

    @Test func italicCrossingBoldIsSplit() {
        let text = rich(("a ", [.font: italic]), ("b", [.font: boldItalic]), (" c", [.font: bold]))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "*a* ***b* c**")
    }

    @Test func formattedLinkText() {
        let link: [NSAttributedString.Key: Any] = [.link: "https://x.com/a b", .font: bold]
        let text = rich(plain("go "), ("here", link))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "go [**here**](<https://x.com/a b>)")
    }

    @Test func underlines() {
        #expect(RichTextMarkdownConverter.markdown(from: rich(plain("say"), (" hello ", underline), plain("now"))) == "say <u>hello</u> now")
        #expect(RichTextMarkdownConverter.markdown(from: rich(("one", underline), plain(" "), ("two", underline))) == "<u>one two</u>")
        #expect(RichTextMarkdownConverter.markdown(from: rich(("a\nb", underline))) == "<u>a</u>\n<u>b</u>")
        #expect(RichTextMarkdownConverter.markdown(from: rich(("Title", [.paragraphStyle: headerStyle(1)].merging(underline) { $1 }))) == "# <u>Title</u>")
    }

    @Test func underlinesNestWithBoldAndItalic() {
        func converted(_ pieces: (String, [NSAttributedString.Key: Any])...) -> String {
            let text = NSMutableAttributedString()
            for piece in pieces { text.append(rich(piece)) }
            return RichTextMarkdownConverter.markdown(from: text)
        }
        #expect(converted(("x", underlined(boldItalic))) == "<u>***x***</u>")
        #expect(converted(("a ", [.font: bold]), ("b", underlined(bold)), (" c", [.font: bold])) == "**a <u>b</u> c**")
        #expect(converted(("a ", underline), ("b", underlined(italic)), (" c", underline)) == "<u>a *b* c</u>")
        // Bold crossing or longer than the underline is split.
        #expect(converted(("a ", underline), ("b", underlined(bold)), (" c", [.font: bold])) == "<u>a **b**</u> **c**")
        #expect(converted(("a", underlined(bold)), (" b", [.font: bold])) == "<u>**a**</u> **b**")
    }

    /// Every style combination in the middle of a word is read back as it was.
    @Test func formattingInsideWordsIsReadBack() {
        let fonts = [body, bold, italic, boldItalic]
        for first in 0..<8 {
            for second in 0..<8 {
                let pieces = [("a", 0), ("b", first), ("c", second), ("d", 0)]
                let text = NSMutableAttributedString()
                for (letter, style) in pieces { text.append(rich((letter, style & 4 != 0 ? underlined(fonts[style & 3]) : [.font: fonts[style & 3]]))) }
                let markdown = RichTextMarkdownConverter.markdown(from: text)
                // Bold next to italic mid-word was ambiguous before underlines.
                guard first & 4 != 0 || second & 4 != 0 else { continue }
                for (style, bit) in [(InlineStyle.Trait.bold, 1), (.italic, 2), (.underline, 4)] {
                    let letters = covered(markdown, style)
                    let expected = pieces.filter { $0.1 & bit != 0 }.map(\.0).joined()
                    #expect(letters == expected, "\(style) in \(markdown)")
                }
            }
        }
    }

    @Test func linksKeepOnlyTheirOwnUnderline() {
        let link: [NSAttributedString.Key: Any] = underline.merging([.link: "https://x.com"]) { $1 }
        #expect(RichTextMarkdownConverter.markdown(from: rich(plain("see "), ("docs", link))) == "see [docs](https://x.com)")
        #expect(RichTextMarkdownConverter.markdown(from: rich(("see ", underline), ("docs", link))) == "<u>see</u> [docs](https://x.com)")
    }

    @Test func escapesUnderlineTags() {
        let text = rich(("x", [.font: bold]), plain(" <u>a</U> <b> 1 < 2"))
        #expect(RichTextMarkdownConverter.markdown(from: text) == #"**x** \<u>a\</U> <b> 1 < 2"#)
        // Highlighted code has a colour for each part of a tag.
        let red: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.red]
        let code = rich(("x", [.font: bold]), plain(" "), ("<", red), plain("u"), (">", red), plain("a"))
        #expect(RichTextMarkdownConverter.markdown(from: code) == #"**x** \<u>a"#)
    }

    @MainActor
    @Test func underlinesFromHTML() throws {
        let html = #"<p><u>one</u> <span style="text-decoration: underline">two</span> <a href="https://example.com/a">three</a> <b><u>four</u></b></p>"#
        let attributed = try #require(PasteboardMarkdown.attributedString(fromHTML: Data(html.utf8)))
        #expect(RichTextMarkdownConverter.markdown(from: attributed) == "<u>one two</u> [three](https://example.com/a) <u>**four**</u>")
    }

    @Test func headingsFromHeaderLevel() {
        let text = rich(
            ("Title\n", [.paragraphStyle: headerStyle(1)]),
            ("Sub\n", [.paragraphStyle: headerStyle(3)]),
            ("Deep\n", [.paragraphStyle: headerStyle(5)]),
            plain("Body")
        )
        #expect(RichTextMarkdownConverter.markdown(from: text) == "# Title\n### Sub\nDeep\nBody")
    }

    @Test func headingsFromFontSize() {
        let text = rich(
            ("Big\n", [.font: NSFont(name: "Helvetica-Bold", size: 24)!]),
            ("Medium\n", [.font: NSFont(name: "Helvetica-Bold", size: 17)!]),
            ("Small\n", [.font: NSFont(name: "Helvetica-Bold", size: 14)!]),
            plain("Body text is the most common size here.")
        )
        #expect(RichTextMarkdownConverter.markdown(from: text) == "# Big\n## Medium\n### Small\nBody text is the most common size here.")
    }

    @Test func lists() {
        let bullets = listStyle(.disc)
        let numbers = listStyle(.decimal)
        let text = rich(
            ("\t•\tone\n", [.paragraphStyle: bullets]),
            ("\t•\ttwo\n", [.paragraphStyle: bullets]),
            plain("between\n"),
            ("\t1.\tfirst\n", [.paragraphStyle: numbers]),
            ("\t2.\tsecond", [.paragraphStyle: numbers])
        )
        #expect(RichTextMarkdownConverter.markdown(from: text) == "- one\n- two\nbetween\n1. first\n2. second")
    }

    @Test func nestedLists() {
        let text = rich(
            ("\t1.\touter\n", [.paragraphStyle: listStyle(.decimal)]),
            ("\t◦\tinner\n", [.paragraphStyle: listStyle(.circle, depth: 2)]),
            ("\t2.\tnext", [.paragraphStyle: listStyle(.decimal)])
        )
        #expect(RichTextMarkdownConverter.markdown(from: text) == "1. outer\n   - inner\n2. next")
    }

    @Test func bulletCharacterParagraphs() {
        let text = rich(("• one\n", [.font: bold]), plain("• two"))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "- **one**\n- two")
    }

    @Test func struckText() {
        let struck: [NSAttributedString.Key: Any] = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
        #expect(RichTextMarkdownConverter.markdown(from: rich(plain("a"), (" b ", struck), plain("c"))) == "a ~~b~~ c")
        #expect(RichTextMarkdownConverter.markdown(from: rich(plain("a ~~b~~\n===\n~~~"))) == "a \\~\\~b\\~\\~\n\\===\n\\~\\~\\~")
        #expect(RichTextMarkdownConverter.hasFormatting(rich(("x", struck))))
        let text = MarkdownText.attributedString(for: "a **~~b~~** ~~*c*~~", style: .standard, purpose: .pasteboard)
        #expect(RichTextMarkdownConverter.markdown(from: text) == "a ~~**b** *c*~~")
    }

    @Test func escapesMarkdownCharacters() {
        let text = rich(("x", [.font: bold]), plain(" 2 * 3 [a] snake_case\n# not a heading\n1. not a list"))
        #expect(RichTextMarkdownConverter.markdown(from: text)
            == "**x** 2 \\* 3 \\[a\\] snake\\_case\n\\# not a heading\n1\\. not a list")
    }

    @Test func dropsAttachments() {
        let text = rich(("a\u{FFFC}b", [.font: bold]))
        #expect(RichTextMarkdownConverter.markdown(from: text) == "**ab**")
    }

    @Test func trimsTrailingBlankLines() {
        #expect(RichTextMarkdownConverter.markdown(from: rich(("a", [.font: bold]), plain("\n\n"))) == "**a**")
    }

    @Test func plainRichTextHasNoFormatting() {
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        #expect(!RichTextMarkdownConverter.hasFormatting(rich(("let x = **y**", [.font: mono, .foregroundColor: NSColor.red]))))
        #expect(RichTextMarkdownConverter.hasFormatting(rich(plain("a "), ("b", [.font: bold]))))
        #expect(RichTextMarkdownConverter.hasFormatting(rich(("x", [.link: "https://x.com"]))))
        #expect(RichTextMarkdownConverter.hasFormatting(rich(("x", underline))))
        #expect(!RichTextMarkdownConverter.hasFormatting(rich(plain("a"), (" ", underline))))
    }

    @MainActor
    @Test func convertsHTML() throws {
        let html = """
        <h1>Title</h1>
        <p><b>bold</b> and <em>italic</em> and <a href="https://example.com">a link</a></p>
        <ul><li>one</li><li>two</li></ul>
        <ol><li>first</li><li>second</li></ol>
        """
        let attributed = try #require(PasteboardMarkdown.attributedString(fromHTML: Data(html.utf8)))
        let markdown = RichTextMarkdownConverter.markdown(from: attributed)
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        #expect(lines == [
            "# Title",
            "**bold** and *italic* and [a link](https://example.com/)",
            "- one", "- two",
            "1. first", "2. second",
        ])
    }

    @Test func sanitizerRemovesRemoteContent() {
        let html = #"<p style="background:url(https://t.example/p.gif)">a<img src="https://t.example/x.png">b</p><script>x()</script><link rel=stylesheet href="https://t.example/s.css">"#
        let safe = HTMLSanitizer.removingRemoteContent(html)
        #expect(!safe.contains("t.example"))
        #expect(safe.contains("a"))
        #expect(safe.contains("b</p>"))
    }
}
