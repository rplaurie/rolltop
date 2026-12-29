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

/// What a part of a line can be, for compact assertions.
private enum Part: Equatable {
    case bold, italic, underline, strikethrough, code, link(destination: String)
    /// Doesn't show.
    case mark
}

private func underlined(_ text: String) -> [String] { covered(text, { $0 == .underline }) }

private func links(_ text: String) -> [MarkdownLink] {
    MarkdownParser.parse(text).flatMap(\.inlines).compactMap {
        if case .link(let l) = $0 { l } else { nil }
    }
}

/// The source of each part of a kind.
private func covered(_ text: String, _ match: (Part) -> Bool) -> [String] {
    let parts = MarkdownParser.parse(text).flatMap(\.inlines).flatMap { inline -> [(Part, NSRange)] in
        switch inline {
        case .emphasis(let e): [(.mark, e.opening), (e.strong ? .bold : .italic, e.content), (.mark, e.closing)]
        case .underline(let u): [(.mark, u.opening), (.underline, u.content), (.mark, u.closing)]
        case .strikethrough(let s): [(.mark, s.opening), (.strikethrough, s.content), (.mark, s.closing)]
        case .code(let c): [(.mark, c.opening), (.code, c.content), (.mark, c.closing)]
        case .link(let l): [(.mark, l.opening), (.link(destination: l.destination), l.text), (.mark, l.closing)]
        case .escape(let range): [(.mark, range)]
        }
    }
    return parts.filter { match($0.0) }.map { (text as NSString).substring(with: $0.1) }
}

@Suite struct HeadingParsing {
    @Test func levels() {
        #expect(line("# One").heading == MarkdownHeading(level: 1, marker: r(0, 2), content: r(2, 3)))
        #expect(line("## Two").heading?.level == 2)
        #expect(line("###### Six").heading?.level == 6)
        // Only one space is a mark. The others show, so that they can be deleted.
        #expect(line("###   Three").heading == MarkdownHeading(level: 3, marker: r(0, 4), content: r(4, 7)))
        #expect(line("# ").heading == MarkdownHeading(level: 1, marker: r(0, 2), content: r(2, 0)))
    }

    @Test(arguments: ["#", "####### Seven", "#hashtag", " # indented", "\\# no"])
    func otherLinesStayParagraphs(text: String) {
        #expect(line(text).block == .paragraph)
    }
}

@Suite struct QuoteAndRuleParsing {
    @Test func quotes() {
        #expect(line("> a").quote == r(0, 2))
        #expect(line("> a").contentRange == r(2, 1))
        #expect(line("> > a").quoteDepth == 2)
        #expect(line("> ## a").heading?.level == 2)
        #expect(line("> - a").listItem?.content == r(4, 1))
        // Without a space, as other apps write it.
        #expect(line(">a").contentRange == r(1, 1))
        #expect(line(">").quoteDepth == 1)
        #expect(line(">>  a").contentRange == r(3, 2))
        #expect(line("a > b").quoteDepth == 0)
        #expect(line("\\> a").quoteDepth == 0)
    }

    @Test(arguments: ["---", "***", "___", "- - -", "-----", "> ---"])
    func rules(text: String) {
        #expect(line(text).block == .rule)
    }

    @Test(arguments: ["--", "-- -a", "**", "--- a", "-*-", "\\---"])
    func notRules(text: String) {
        #expect(line(text).block != .rule)
    }
}

@Suite struct CodeParsing {
    @Test func spans() {
        #expect(covered("a `b` c", { $0 == .code }) == ["b"])
        #expect(covered("``a ` b``", { $0 == .code }) == ["a ` b"])
        #expect(covered("`a *b*`", { $0 == .italic }).isEmpty)
        #expect(covered("*a `b*` c*", { $0 == .italic }) == ["a `b*` c"])
        #expect(covered("`[a](u)`", { $0 == .link(destination: "u") }).isEmpty)
    }

    @Test func notCode() {
        for text in ["`a", "``a`", "\\`a`", "`"] { #expect(covered(text, { $0 == .code }).isEmpty, "\(text)") }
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

    @Test func charactersHaveAllTheirStyles() {
        let text = MarkdownDocument("a **b *c* <u>[d](u)</u>** `e`").line(atRow: 0).text
        #expect(String(utf16CodeUnits: text.units, count: text.count) == "a b c d e")
        #expect(text.styles[0] == .plain)
        #expect(text.styles[2] == InlineStyle(.bold))
        #expect(text.styles[4] == InlineStyle(.bold, .italic))
        #expect(text.styles[6].typed == InlineStyle(.bold, .underline))
        #expect(text.styles[6].link == 0 && text.links[0].destination == "u")
        #expect(text.styles[8] == InlineStyle(.code))
    }

    @Test func marksDoNotShow() {
        #expect(covered("a **b** c", { $0 == .mark }) == ["**", "**"])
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
        #expect(covered(#"\*not\*"#, { $0 == .mark }) == [#"\"#, #"\"#])
        #expect(emphases(#"a\b"#).isEmpty)
        #expect(covered(#"a\b"#, { $0 == .mark }).isEmpty)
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
        #expect(covered(text, { $0 == .mark }) == ["[", "](https://example.com)"])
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
    @Test func tagsAroundUnderlinedText() {
        #expect(line("a <u>b c</u> d").inlines == [
            .underline(MarkdownUnderline(opening: r(2, 3), content: r(5, 3), closing: r(8, 4))),
        ])
        #expect(underlined("a <u>b c</u> d") == ["b c"])
        #expect(covered("a <u>b c</u> d", { $0 == .mark }) == ["<u>", "</u>"])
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
        #expect(covered(#"\<u>a"#, { $0 == .mark }) == [#"\"#])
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
        let styles: [Part] = marks.count == 3 ? [.bold, .italic] : [marks.count == 2 ? .bold : .italic]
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

@Suite struct StrikethroughParsing {
    private func struck(_ text: String) -> [String] { covered(text, { $0 == .strikethrough }) }

    @Test func twoTildesOnEachSide() {
        #expect(struck("a ~~b c~~ d") == ["b c"])
        #expect(struck("~~a~~ ~~b~~") == ["a", "b"])
        #expect(struck("a~~b~~c") == ["b"])
        #expect(struck("# ~~a~~") == ["a"])
        #expect(struck("**a ~~b~~** ~~*c*~~") == ["b", "*c*"])
        #expect(struck("[~~a~~](b)") == ["a"])
    }

    @Test(arguments: ["~a~", "~~a", "a~~", "~~ a ~~", "~~~a~~~", "\\~~a~~", "~~a\nb~~", "`~~a~~`", "~~a~", "~~~~", "[~~a](b)~~", "about ~5 or ~~6"])
    func otherTildesAreText(text: String) {
        #expect(struck(text).isEmpty)
    }

    @Test func crossingMarksDontPair() {
        #expect(struck("**a ~~b** c~~").isEmpty)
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
        #expect(MarkdownParser.parse("") == [MarkdownLine(range: r(0, 0), quote: r(0, 0), quoteDepth: 0, block: .paragraph, inlines: [])])
    }
}
