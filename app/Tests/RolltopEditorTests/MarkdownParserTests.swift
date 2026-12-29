import Foundation
@testable import RolltopEditor
import Testing

private func r(_ location: Int, _ length: Int) -> NSRange { NSRange(location: location, length: length) }

private func line(_ text: String) -> MarkdownLine {
    let lines = MarkdownParser.parse(text)
    #expect(lines.count == 1)
    return lines[0]
}

private func emphases(_ text: String) -> [MarkdownEmphasis] {
    MarkdownParser.parse(text).flatMap(\.inlines).compactMap {
        if case .emphasis(let e) = $0 { e } else { nil }
    }
}

private func underlined(_ text: String) -> [String] { covered(text, { $0 == .underline }) }

private func links(_ text: String) -> [MarkdownLink] {
    MarkdownParser.parse(text).flatMap(\.inlines).compactMap {
        if case .link(let l) = $0 { l } else { nil }
    }
}

/// The text each span of a style covers, for compact assertions.
private func covered(_ text: String, _ match: (MarkdownStyleSpan.Style) -> Bool) -> [String] {
    let string = text as NSString
    return MarkdownParser.parse(text).flatMap(\.styleSpans).filter { match($0.style) }.map { string.substring(with: $0.range) }
}

@Suite struct HeadingParsing {
    @Test func levelsOneToThree() {
        #expect(line("# One").heading == MarkdownHeading(level: 1, marker: r(0, 2), content: r(2, 3)))
        #expect(line("## Two").heading?.level == 2)
        #expect(line("###   Three").heading == MarkdownHeading(level: 3, marker: r(0, 6), content: r(6, 5)))
        #expect(line("#").heading == MarkdownHeading(level: 1, marker: r(0, 1), content: r(1, 0)))
    }

    @Test func otherLinesStayParagraphs() {
        #expect(line("#### Four").block == .paragraph)
        #expect(line("#hashtag").block == .paragraph)
        #expect(line(" # indented").block == .paragraph)
    }

    @Test func styleSpans() {
        let spans = line("## Hi *there*").styleSpans
        #expect(spans.first == MarkdownStyleSpan(.heading(level: 2), r(0, 13)))
        #expect(spans.contains(MarkdownStyleSpan(.syntax, r(0, 3))))
        #expect(spans.contains(MarkdownStyleSpan(.italic, r(7, 5))))
    }
}

@Suite struct ListParsing {
    @Test func bullets() {
        let item = line("- item").listItem
        #expect(item == MarkdownListItem(kind: .bullet("-"), indent: r(0, 0), marker: r(0, 1), prefix: r(0, 2), content: r(2, 4)))
        #expect(line("* star").listItem?.kind == .bullet("*"))
        #expect(line("+ plus").listItem?.kind == .bullet("+"))
    }

    @Test func numbered() {
        let item = line("12) twelve").listItem
        #expect(item?.kind == .ordered(number: 12, delimiter: ")"))
        #expect(item?.marker == r(0, 3))
        #expect(item?.content == r(4, 6))
        #expect(line("1. one").listItem?.kind == .ordered(number: 1, delimiter: "."))
    }

    @Test func nestedKeepsIndent() {
        let item = line("    - nested").listItem
        #expect(item?.indent == r(0, 4))
        #expect(item?.marker == r(4, 1))
        #expect(item?.prefix == r(0, 6))
    }

    @Test func emptyItemNeedsTheSpace() {
        #expect(line("- ").listItem?.content == r(2, 0))
        #expect(line("-").block == .paragraph)
        #expect(line("-no").block == .paragraph)
        #expect(line("1.no").block == .paragraph)
        #expect(line("**bold**").block == .paragraph)
    }

    @Test func styleSpansHaveHangingIndentAndDimmedMarker() {
        let spans = line("10. **x**").styleSpans
        #expect(spans.first == MarkdownStyleSpan(.listItem(prefixLength: 4), r(0, 9)))
        #expect(spans.contains(MarkdownStyleSpan(.syntax, r(0, 3))))
        #expect(spans.contains(MarkdownStyleSpan(.bold, r(6, 1))))
    }
}

@Suite struct EmphasisParsing {
    @Test func boldAndItalic() {
        #expect(emphases("**bold** and *it*") == [
            MarkdownEmphasis(strong: true, opening: r(0, 2), content: r(2, 4), closing: r(6, 2)),
            MarkdownEmphasis(strong: false, opening: r(13, 1), content: r(14, 2), closing: r(16, 1)),
        ])
        #expect(covered("__b__ _i_", { $0 == .bold }) == ["b"])
        #expect(covered("__b__ _i_", { $0 == .italic }) == ["i"])
    }

    @Test func boldItalicTogether() {
        #expect(covered("***both***", { $0 == .bold }) == ["both"])
        #expect(covered("***both***", { $0 == .italic }) == ["**both**"])
        #expect(covered("**a *b* c**", { $0 == .italic }) == ["b"])
        #expect(covered("*a **b** c*", { $0 == .bold }) == ["b"])
    }

    @Test func runsHaveAllStylesOfTheirCharacters() {
        let text = "a **b *c* <u>[d](u)</u>**"
        let runs = line(text).styleRuns
        func style(of part: String) -> MarkdownStyleRun.Style? {
            let range = (text as NSString).range(of: part)
            return runs.first { $0.range.contains(range) }?.style
        }
        #expect(style(of: "a") == nil)
        #expect(style(of: "b") == .init(isBold: true))
        #expect(style(of: "c") == .init(isBold: true, isItalic: true))
        #expect(style(of: "d") == .init(isBold: true, isUnderlined: true, destination: "u"))
        #expect(style(of: "](u)") == .init(isBold: true, isUnderlined: true, isSyntax: true))
        for (run, next) in zip(runs, runs.dropFirst()) { #expect(NSMaxRange(run.range) <= next.range.location) }
    }

    @Test func syntaxMarksAreDimmed() {
        #expect(covered("a **b** c", { $0 == .syntax }) == ["**", "**"])
    }

    @Test func flankingRules() {
        #expect(emphases("2 * 3 * 4").isEmpty)
        #expect(emphases("** not bold **").isEmpty)
        #expect(emphases("snake_case_name").isEmpty)
        #expect(covered("in*side*word", { $0 == .italic }) == ["side"])
        #expect(emphases("*unclosed").isEmpty)
        #expect(covered("**unbalanced*", { $0 == .italic }) == ["unbalanced"])
    }

    @Test func escapes() {
        #expect(emphases(#"\*not\*"#).isEmpty)
        #expect(covered(#"\*not\*"#, { $0 == .syntax }) == [#"\"#, #"\"#])
        #expect(emphases(#"a\b"#).isEmpty)
        #expect(covered(#"a\b"#, { $0 == .syntax }).isEmpty)
    }

    @Test func emphasisDoesNotCrossLines() {
        #expect(emphases("*a\nb*").isEmpty)
        #expect(emphases("**a**\n**b**").count == 2)
    }

    @Test func rangesAreUTF16() {
        let text = "😀 **b**"
        #expect(emphases(text) == [MarkdownEmphasis(strong: true, opening: r(3, 2), content: r(5, 1), closing: r(6, 2))])
    }
}

@Suite struct LinkParsing {
    @Test func basicLink() {
        let text = "see [docs](https://example.com) now"
        #expect(links(text) == [MarkdownLink(
            opening: r(4, 1), text: r(5, 4), closing: r(9, 22),
            destinationRange: r(11, 19), destination: "https://example.com"
        )])
        #expect(covered(text, { $0 == .link(destination: "https://example.com") }) == ["docs"])
        #expect(covered(text, { $0 == .syntax }) == ["[", "](https://example.com)"])
    }

    @Test func destinations() {
        #expect(links("[a](https://x.y/a_(b))").first?.destination == "https://x.y/a_(b)")
        #expect(links(#"[a](u "title")"#).first?.destination == "u")
        #expect(links("[a](<with space>)").first?.destination == "with space")
        #expect(links("[a]()").first?.destination == "")
        #expect(links(#"[a](x\)y)"#).first?.destination == "x)y")
    }

    @Test func notLinks() {
        #expect(links("[just brackets]").isEmpty)
        #expect(links("[a] (u)").isEmpty)
        #expect(links("[a](unclosed").isEmpty)
        #expect(links("[a](u v)").isEmpty)
        #expect(links("[a](u (b (c))").isEmpty)
    }

    @Test func parenthesesInDestinations() {
        func link(_ depth: Int) -> String {
            "[a](" + String(repeating: "(", count: depth) + "b" + String(repeating: ")", count: depth) + ")"
        }
        #expect(links(link(32)).count == 1)
        #expect(links(link(33)).isEmpty)
    }

    @Test func emphasisInsideLinkText() {
        let text = "[**b**](u)"
        #expect(covered(text, { $0 == .bold }) == ["b"])
        #expect(covered(text, { $0 == .link(destination: "u") }) == ["**b**"])
    }

    @Test func emphasisCannotPairAcrossLinkBoundary() {
        #expect(emphases("*[a*](u)").isEmpty)
        #expect(links("*[a*](u)").count == 1)
    }

    @Test func linksDoNotNest() {
        let found = links("[a [b](u) c](v)")
        #expect(found.map(\.destination) == ["u"])
    }
}

@Suite struct UnderlineParsing {
    @Test func tagsAreDimmedAroundUnderlinedText() {
        #expect(line("a <u>b c</u> d").inlines == [
            .underline(MarkdownUnderline(opening: r(2, 3), content: r(5, 3), closing: r(8, 4))),
        ])
        #expect(underlined("a <u>b c</u> d") == ["b c"])
        #expect(covered("a <u>b c</u> d", { $0 == .syntax }) == ["<u>", "</u>"])
    }

    @Test func eitherCase() {
        #expect(underlined("<U>a</U> <u>b</U>") == ["a", "b"])
    }

    @Test func strayTagsStayPlain() {
        for text in ["<u>a", "a</u>", "</u>a<u>", "<u>a\nb</u>"] {
            #expect(MarkdownParser.parse(text).allSatisfy { $0.inlines.isEmpty }, "\(text)")
        }
        #expect(underlined("<u>a <u>b</u>") == ["b"])
        #expect(underlined("<u>a</u> b</u>") == ["a"])
        #expect(underlined("<u>a <u>b</u> c</u>") == ["a <u>b</u> c", "b"])
    }

    @Test func escapedTagsStayPlain() {
        #expect(underlined(#"\<u>a</u>"#).isEmpty)
        #expect(underlined(#"<u>a\</u>"#).isEmpty)
        #expect(covered(#"\<u>a"#, { $0 == .syntax }) == [#"\"#])
        // An escaped backslash doesn't escape the tag.
        #expect(underlined(#"\\<u>a</u>"#) == ["a"])
    }

    @Test func otherHTMLHasNoMeaning() {
        for text in ["<b>a</b>", "<ul>a</ul>", "<u >a</u >", #"<u class="x">a</u>"#, "< u>a</ u>", "<u/>a", "<u", "<", "<ins>a</ins>"] {
            #expect(line(text).inlines.isEmpty, "\(text)")
        }
    }

    @Test(arguments: ["**", "*", "__", "_", "***"])
    func nestsWithBoldAndItalic(marks: String) {
        let styles: [MarkdownStyleSpan.Style] = marks.count == 3 ? [.bold, .italic] : [marks.count == 2 ? .bold : .italic]
        for text in ["\(marks)<u>a</u>\(marks)", "<u>\(marks)a\(marks)</u>", "\(marks)a <u>b</u>\(marks)", "<u>a \(marks)b\(marks) c</u>"] {
            #expect(underlined(text).count == 1, "\(text)")
            for style in styles { #expect(covered(text, { $0 == style }).count == 1, "\(text)") }
        }
    }

    @Test func nestsWithLinks() {
        #expect(underlined("[<u>a</u>](u)") == ["a"])
        #expect(links("[<u>a</u>](u)").count == 1)
        #expect(underlined("<u>[a](u) b</u>") == ["[a](u) b"])
        #expect(links("<u>[a](u) b</u>").count == 1)
        // The tags in a link's destination aren't tags.
        #expect(underlined("[a](<u>)</u>").isEmpty)
        #expect(underlined("<u>[a]</u>") == ["[a]"])
    }

    @Test func tagsCannotPairAcrossALinkBoundary() {
        for text in ["<u>[a</u>](u)", "[<u>a](u)</u>"] {
            #expect(underlined(text).isEmpty)
            #expect(links(text).count == 1)
        }
    }

    @Test func inHeadingsAndLists() {
        #expect(underlined("# <u>a</u>") == ["a"])
        #expect(underlined("- <u>a</u>") == ["a"])
        #expect(underlined("<u>a</u>\n<u>b</u>") == ["a", "b"])
    }

    @Test func rangesAreUTF16() {
        #expect(line("😀<u>😀</u>").inlines == [
            .underline(MarkdownUnderline(opening: r(2, 3), content: r(5, 2), closing: r(7, 4))),
        ])
    }
}

@Suite struct DocumentParsing {
    @Test func lineRangesAcrossDocument() {
        let lines = MarkdownParser.parse("# T\n\n- a\ntext")
        #expect(lines.map(\.range) == [r(0, 3), r(4, 0), r(5, 3), r(9, 4)])
        #expect(lines[2].listItem?.content == r(7, 1))
    }

    @Test func parsesOnlyTouchedLines() {
        let text = "one\n**two**\nthree" as NSString
        let lines = MarkdownParser.parse(text, in: r(6, 1))
        #expect(lines.map(\.range) == [r(4, 7)])
        #expect(lines[0].inlines.count == 1)
    }

    @Test func emptyDocument() {
        #expect(MarkdownParser.parse("") == [MarkdownLine(range: r(0, 0), block: .paragraph, inlines: [])])
    }
}
