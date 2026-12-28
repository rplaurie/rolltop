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
