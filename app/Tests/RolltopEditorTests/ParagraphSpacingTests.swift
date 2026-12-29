import AppKit
@testable import RolltopEditor
import Testing

/// Where the lines are with each paragraph spacing.
@MainActor
@Suite struct ParagraphSpacingTests {
    private func makeTextView(_ text: String, spacing: CGFloat, size: CGFloat = 20) -> MarkdownTextView {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        textView.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        textView.configure(style: EditorStyle(textSize: size, paragraphSpacing: spacing))
        textView.markdown = text
        return textView
    }

    /// The space between the lines with these letters, which come one after the other.
    private func space(between first: Character, and second: Character, in textView: MarkdownTextView) throws -> CGFloat {
        let layout = try #require(textView.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        let text = textView.string as NSString
        let above = try #require(textView.lineFrame(at: text.range(of: String(first)).location))
        let below = try #require(textView.lineFrame(at: text.range(of: String(second)).location))
        return below.minY - above.maxY
    }

    @Test(arguments: [(0.0, 0.0), (0.15, 3.0), (0.5, 11.0), (1, 21)])
    func isBetweenParagraphs(spacing: Double, points: Double) throws {
        // The space above and the one below are whole points each, so it can be one off.
        let textView = makeTextView("a\nb", spacing: spacing)
        #expect(abs(try space(between: "a", and: "b", in: textView) - points) <= 1)
    }

    @Test func growsWithTheText() throws {
        let small = try space(between: "a", and: "b", in: makeTextView("a\nb", spacing: 1, size: 12))
        let large = try space(between: "a", and: "b", in: makeTextView("a\nb", spacing: 1, size: 28))
        #expect(abs(small - 12) <= 1 && abs(large - 28) <= 1)
    }

    @Test func theStandardOneIsAsItAlwaysWas() throws {
        let standard = EditorStyle.standard
        #expect(standard.rowSpacing == 3 && standard.spaceAroundParagraphs == 0)
        for block in [MarkdownDocument.Block.paragraph, .init(kind: .item(marker: "•", indent: 0)), .init(quoteDepth: 1), .init(kind: .rule)] {
            let paragraph = try #require(Looks(standard).look(of: block).attributes[.paragraphStyle] as? NSParagraphStyle)
            #expect(paragraph.paragraphSpacing == 3 && paragraph.paragraphSpacingBefore == 0)
        }
        let heading = try #require(Looks(standard).look(of: .init(kind: .heading(1))).attributes[.paragraphStyle] as? NSParagraphStyle)
        #expect(heading.paragraphSpacing == 3 && heading.paragraphSpacingBefore == 4)
    }

    @Test(arguments: ["- a\n- b", "1. a\n2. b", "- a\n  - b", "> a\n> b", "> - a\n> - b", "> # a\n> b", "```\na\nb\n```"])
    func doesNotTearApart(text: String) throws {
        let standard = try space(between: "a", and: "b", in: makeTextView(text, spacing: EditorStyle.standardParagraphSpacing))
        #expect(try space(between: "a", and: "b", in: makeTextView(text, spacing: 1)) == standard)
        #expect(try space(between: "a", and: "b", in: makeTextView(text, spacing: 0)) <= standard)
    }

    /// There is some around a list, a quote and code, on both sides.
    @Test(arguments: ["a\n- b\n\nc", "a\n> b\n\nc", "a\n```\nb\n```\nc", "# a\n- b\n# c", "a\n---\nc"])
    func isAroundThem(text: String) throws {
        let textView = { makeTextView(text, spacing: $0) }
        let before = try space(between: "a", and: text.contains("b") ? "b" : "c", in: textView(0.15))
        #expect(try space(between: "a", and: text.contains("b") ? "b" : "c", in: textView(1)) > before + 5)
        let after = try space(between: text.contains("b") ? "b" : "a", and: "c", in: textView(0.15))
        #expect(try space(between: text.contains("b") ? "b" : "a", and: "c", in: textView(1)) > after + 5)
    }

    @Test func isNotInsideAParagraph() throws {
        let words = String(repeating: "word ", count: 60)
        func height(_ spacing: CGFloat) throws -> [CGFloat] {
            let textView = makeTextView(words, spacing: spacing)
            let layout = try #require(textView.textLayoutManager)
            layout.ensureLayout(for: layout.documentRange)
            let fragment = try #require(layout.textLayoutFragment(for: layout.documentRange.location))
            return fragment.textLineFragments.map(\.typographicBounds.height)
        }
        #expect(try height(1).count > 2)
        #expect(try height(1) == height(0))
    }

    /// The pieces of a very long line are one paragraph.
    @Test func isNotBetweenThePiecesOfALongLine() throws {
        func heights(_ spacing: CGFloat) throws -> (total: CGFloat, pieces: Int) {
            let textView = makeTextView(String(repeating: "some words ", count: 1000), spacing: spacing)
            let layout = try #require(textView.textLayoutManager)
            layout.ensureLayout(for: layout.documentRange)
            var pieces = 0
            layout.enumerateTextLayoutFragments(from: nil) { _ in
                pieces += 1
                return true
            }
            return (layout.usageBoundsForTextContainer.height, pieces)
        }
        let none = try heights(0), roomy = try heights(1)
        #expect(none.pieces > 3 && none.pieces == roomy.pieces)
        // Only above the first and below the last.
        #expect(roomy.total - none.total <= 24)
    }

    @Test func changesInAnOpenNote() throws {
        let textView = makeTextView("a\nb", spacing: 0.15)
        let before = try space(between: "a", and: "b", in: textView)
        textView.setStyle(EditorStyle(textSize: 20, paragraphSpacing: 1))
        #expect(try space(between: "a", and: "b", in: textView) > before + 10)
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        textView.insertNewline(nil)
        textView.insertText("c", replacementRange: textView.selectedRange())
        #expect(try abs(space(between: "b", and: "c", in: textView) - space(between: "a", and: "b", in: textView)) < 0.01)
    }
}
