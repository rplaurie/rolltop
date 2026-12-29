import Foundation
@testable import RolltopEditor
import Testing

// See `Shown` for how selections are written.

/// Runs a command, or returns nil if it does nothing to the text.
private func run(_ command: EditorCommand, _ marked: String, hasTitle: Bool = false) -> Shown? {
    let (document, selection) = open(marked, hasTitle: hasTitle)
    guard case .edit(let edit) = document.result(of: command, in: selection) else { return nil }
    return document.making(edit)
}

/// The style that typing has after a command with nothing to change.
private func typing(_ command: EditorCommand, _ marked: String, typed: InlineStyle = .plain) -> InlineStyle? {
    let (document, selection) = open(marked)
    guard case .typing(let style) = document.result(of: command, in: selection, typed: typed) else { return nil }
    return style
}

private func enter(_ marked: String) -> Shown? {
    let (document, selection) = open(marked)
    return document.making(document.editForNewline(replacing: selection))
}

private func backspace(_ marked: String, hasTitle: Bool = false) -> Shown? {
    let (document, selection) = open(marked, hasTitle: hasTitle)
    return document.making(document.editForBackspace(at: selection.location))
}

@Suite struct BoldAndItalic {
    @Test func formatsTheSelection() {
        #expect(run(.bold, "hello ⟨world⟩") == Shown("hello **world**", "hello ⟨world⟩"))
        #expect(run(.italic, "hello ⟨world⟩") == Shown("hello *world*", "hello ⟨world⟩"))
    }

    @Test func leavesSurroundingSpacesOutside() {
        #expect(run(.bold, "⟨hello ⟩world") == Shown("**hello** world", "⟨hello⟩ world"))
        #expect(run(.bold, "⟨   ⟩") == nil)
    }

    @Test func takesTheFormattingOff() {
        #expect(run(.bold, "hello **⟨world⟩**") == Shown("hello world", "hello ⟨world⟩"))
        #expect(run(.bold, "hello ⟨**world**⟩") == Shown("hello world", "hello ⟨world⟩"))
        #expect(run(.italic, "_⟨it⟩_") == Shown("it", "⟨it⟩"))
        // Only where it's selected.
        #expect(run(.bold, "**hello ⟨big⟩ world**") == Shown("**hello** big **world**", "hello ⟨big⟩ world"))
    }

    @Test func atTheCursor() {
        #expect(run(.bold, "say wo⟨⟩rd now") == Shown("say **word** now", "say wo⟨⟩rd now"))
        #expect(run(.bold, "**two wo⟨⟩rds** more") == Shown("two words more", "two wo⟨⟩rds more"))
        #expect(run(.italic, "a *wo⟨⟩rd* b") == Shown("a word b", "a wo⟨⟩rd b"))
    }

    @Test func elsewhereItIsForWhatIsTypedNext() {
        #expect(typing(.bold, "word ⟨⟩") == InlineStyle(.bold))
        #expect(typing(.bold, "word⟨⟩") == InlineStyle(.bold))
        #expect(typing(.bold, "word ⟨⟩", typed: InlineStyle(.bold)) == .plain)
        #expect(typing(.bold, "⟨⟩") == InlineStyle(.bold))
    }

    @Test func boldAndItalicCombine() {
        #expect(run(.italic, "**a ⟨b⟩ c**") == Shown("**a *b* c**", "a ⟨b⟩ c"))
        #expect(run(.italic, "***⟨x⟩***") == Shown("**x**", "⟨x⟩"))
        #expect(run(.bold, "***⟨x⟩***") == Shown("*x*", "⟨x⟩"))
        #expect(run(.bold, "⟨a **b** c⟩") == Shown("**a b c**", "⟨a b c⟩"))
    }

    @Test func eachLineHasItsOwnMarks() {
        #expect(run(.bold, "⟨one\ntwo⟩") == Shown("**one**\n**two**", "⟨one\ntwo⟩"))
        #expect(run(.bold, "- ⟨one\n- two⟩") == Shown("- **one**\n- **two**", "⟨one\ntwo⟩"))
        #expect(run(.bold, "⟨one\n\ntwo⟩") == Shown("**one**\n\n**two**", "⟨one\n\ntwo⟩"))
        #expect(run(.bold, "⟨**one**\n**two**⟩") == Shown("one\ntwo", "⟨one\ntwo⟩"))
        #expect(run(.bold, "⟨# Title⟩") == Shown("# **Title**", "⟨Title⟩"))
        #expect(run(.bold, "> ⟨# Title⟩") == Shown("> # **Title**", "⟨Title⟩"))
    }

    @Test func notInACodeBlock() {
        #expect(run(.bold, "```\n⟨code⟩\n```") == nil)
        #expect(run(.bold, "⟨a\n```\ncode\n```\nb⟩") == Shown("**a**\n```\ncode\n```\n**b**", "⟨a\ncode\nb⟩"))
    }
}

@Suite struct Underline {
    @Test func onAndOff() {
        #expect(run(.underline, "hello ⟨world⟩") == Shown("hello <u>world</u>", "hello ⟨world⟩"))
        #expect(run(.underline, "⟨hello ⟩world") == Shown("<u>hello</u> world", "⟨hello⟩ world"))
        #expect(run(.underline, "hello ⟨<u>world</u>⟩") == Shown("hello world", "hello ⟨world⟩"))
        #expect(run(.underline, "say <u>wo⟨⟩rd</u> now") == Shown("say word now", "say wo⟨⟩rd now"))
        #expect(typing(.underline, "word ⟨⟩") == InlineStyle(.underline))
    }

    @Test func overSeveralLines() {
        #expect(run(.underline, "⟨one\n\n- two⟩") == Shown("<u>one</u>\n\n- <u>two</u>", "⟨one\n\ntwo⟩"))
        #expect(run(.underline, "<u>o⟨ne</u>\ntwo⟩") == Shown("<u>one</u>\n<u>two</u>", "o⟨ne\ntwo⟩"))
    }

    @Test func joinsUnderlinesInTheSelection() {
        #expect(run(.underline, "⟨a <u>b</u> c⟩") == Shown("<u>a b c</u>", "⟨a b c⟩"))
        #expect(run(.underline, "⟨a <u>b⟩ c</u> d") == Shown("<u>a b c</u> d", "⟨a b⟩ c d"))
    }

    @Test func nestsWithBoldAndLinks() {
        // `un**<u>der</u>**ed` isn't bold in CommonMark.
        #expect(run(.underline, "un**⟨der⟩**ed") == Shown("un<u>**der**</u>ed", "un⟨der⟩ed"))
        #expect(run(.bold, "un<u>⟨der⟩</u>ed") == Shown("un<u>**der**</u>ed", "un⟨der⟩ed"))
        #expect(run(.bold, "<u>**⟨x⟩**</u>") == Shown("<u>x</u>", "⟨x⟩"))
        #expect(run(.underline, "<u>**⟨x⟩**</u>") == Shown("**x**", "⟨x⟩"))
        #expect(run(.underline, "⟨[docs](u)⟩")?.screen == "⟨docs⟩")
        #expect(run(.bold, "⟨a [docs](u) b⟩") == Shown("**a [docs](u) b**", "⟨a docs b⟩"))
    }
}

@Suite struct Code {
    @Test func onAndOff() {
        #expect(run(.code, "run ⟨ls -l⟩ now") == Shown("run `ls -l` now", "run ⟨ls -l⟩ now"))
        #expect(run(.code, "run `⟨ls -l⟩` now") == Shown("run ls -l now", "run ⟨ls -l⟩ now"))
        #expect(run(.code, "run `l⟨⟩s -l` now") == Shown("run ls -l now", "run l⟨⟩s -l now"))
    }

    @Test func marksInCodeNeedNoEscape() {
        #expect(run(.code, "⟨2 \\* 3⟩") == Shown("`2 * 3`", "⟨2 * 3⟩"))
        #expect(run(.code, "`⟨*a*⟩`") == Shown("\\*a\\*", "⟨*a*⟩"))
        #expect(run(.code, "⟨a \\` b⟩") == Shown("``a ` b``", "⟨a ` b⟩"))
    }
}

@Suite struct Links {
    private func link(_ marked: String, to address: String?) -> Shown? {
        let (document, selection) = open(marked)
        return document.making(document.editSettingLink(address, in: selection))
    }

    private func address(_ marked: String) -> String? {
        let (document, selection) = open(marked)
        return document.link(at: selection)?.destination
    }

    @Test func addsChangesAndRemoves() {
        #expect(link("see ⟨docs⟩", to: "https://x.com") == Shown("see [docs](https://x.com)", "see ⟨docs⟩"))
        #expect(link("see [do⟨⟩cs](u) now", to: "https://x.com") == Shown("see [docs](https://x.com) now", "see do⟨⟩cs now"))
        #expect(link("see [do⟨⟩cs](u) now", to: nil) == Shown("see docs now", "see do⟨⟩cs now"))
        #expect(link("<u>⟨docs⟩</u>", to: "u")?.screen == "⟨docs⟩")
    }

    @Test func withoutTextTheAddressIsTheText() {
        #expect(link("see ⟨⟩", to: "https://x.com") == Shown("see [https://x.com](https://x.com)", "see https://x.com⟨⟩"))
    }

    @Test func addressesCanHaveAnything() {
        #expect(link("⟨a⟩", to: "https://x.com/a_(b)")?.source.isEmpty == false)
        for address in ["https://x.com/a_(b)", "a b", "a)b", "<x>", "a\\b", "*x*"] {
            let (document, selection) = open("**⟨a⟩**")
            _ = document.making(document.editSettingLink(address, in: selection)) as Shown?
            #expect(document.text == "a")
            #expect(document.link(at: NSRange(location: 0, length: 1))?.destination.removingPercentEncoding == address.removingPercentEncoding)
        }
    }

    @Test func findsTheLinkAtTheCursor() {
        #expect(address("a [do⟨⟩cs](u) b") == "u")
        #expect(address("a ⟨[docs](u)⟩ b") == "u")
        #expect(address("⟨a [docs](u)⟩ b") == nil)
        #expect(address("⟨⟩a [docs](u) b") == nil)
    }

    @Test func notOverSeveralLinesOrInCode() {
        #expect(link("⟨a\nb⟩", to: "u") == nil)
        #expect(link("```\n⟨a⟩\n```", to: "u") == nil)
    }

    @Test func urlDetection() {
        for url in ["https://example.com", "mailto:a@b.c", "www.example.com"] { #expect(LinkPolicy.looksLikeURL(url)) }
        for text in ["example", "https://a b", ""] { #expect(!LinkPolicy.looksLikeURL(text)) }
    }
}

@Suite struct Headings {
    @Test func setsLevel() {
        #expect(run(.heading(1), "Ti⟨⟩tle") == Shown("# Title", "Ti⟨⟩tle"))
        #expect(run(.heading(2), "# Ti⟨⟩tle") == Shown("## Title", "Ti⟨⟩tle"))
        #expect(run(.heading(3), "⟨⟩Title") == Shown("### Title", "⟨⟩Title"))
        #expect(run(.heading(2), "⟨⟩") == Shown("## ", "⟨⟩"))
    }

    @Test func turnsItOff() {
        #expect(run(.heading(1), "# Ti⟨⟩tle") == Shown("Title", "Ti⟨⟩tle"))
        #expect(run(.heading(0), "### Ti⟨⟩tle") == Shown("Title", "Ti⟨⟩tle"))
        #expect(run(.heading(0), "Ti⟨⟩tle") == nil)
    }

    @Test func replacesAListItemButNotAQuote() {
        #expect(run(.heading(2), "- it⟨⟩em") == Shown("## item", "it⟨⟩em"))
        #expect(run(.heading(2), "> it⟨⟩em") == Shown("> ## item", "it⟨⟩em"))
    }

    @Test func eachSelectedLine() {
        #expect(run(.heading(3), "⟨a\nb⟩") == Shown("### a\n### b", "⟨a\nb⟩"))
        #expect(run(.heading(1), "⟨a\n⟩b")?.source == "# a\nb")
    }

    /// What was text must not become a mark when the mark before it goes.
    @Test func textStaysText() {
        #expect(run(.heading(0), "# - it⟨⟩em") == Shown("\\- item", "- it⟨⟩em"))
        #expect(run(.heading(0), "# 1. it⟨⟩em") == Shown("1\\. item", "1. it⟨⟩em"))
    }
}

@Suite struct Quotes {
    @Test func onAndOff() {
        #expect(run(.quote, "wo⟨⟩rds") == Shown("> words", "wo⟨⟩rds"))
        #expect(run(.quote, "> wo⟨⟩rds") == Shown("words", "wo⟨⟩rds"))
        #expect(run(.quote, "⟨a\n- b⟩") == Shown("> a\n> - b", "⟨a\nb⟩"))
        // All of a block of code goes along.
        #expect(run(.quote, "```\na\n⟨b⟩\n```\nc") == Shown("> ```\n> a\n> b\n> ```\nc", "a\n⟨b⟩\nc"))
        #expect(run(.quote, "> ```\n> a⟨⟩\n> ```\nc") == Shown("```\na\n```\nc", "a⟨⟩\nc"))
    }
}

@Suite struct Lists {
    @Test func bulletToggles() {
        #expect(run(.bulletList, "it⟨⟩em") == Shown("- item", "it⟨⟩em"))
        #expect(run(.bulletList, "- it⟨⟩em") == Shown("item", "it⟨⟩em"))
        #expect(run(.bulletList, "⟨⟩") == Shown("- ", "⟨⟩"))
    }

    @Test func numbersEachLineSkippingBlankOnes() {
        #expect(run(.numberedList, "⟨a\nb\n\nc⟩") == Shown("1. a\n2. b\n\n3. c", "⟨a\nb\n\nc⟩"))
    }

    @Test func switchesKind() {
        #expect(run(.numberedList, "- ⟨a\n- b⟩") == Shown("1. a\n2. b", "⟨a\nb⟩"))
        #expect(run(.bulletList, "1. ⟨a\n2. b⟩") == Shown("- a\n- b", "⟨a\nb⟩"))
        #expect(run(.bulletList, "# ⟨⟩x") == Shown("- x", "⟨⟩x"))
        #expect(run(.bulletList, "- ⟨a\nb⟩") == Shown("- a\n- b", "⟨a\nb⟩"))
    }

    @Test func continuesNumberingFromLineAbove() {
        #expect(run(.numberedList, "1. a\n⟨⟩b") == Shown("1. a\n2. b", "a\n⟨⟩b"))
    }

    @Test func keepsNestedIndent() {
        #expect(run(.numberedList, "  - ⟨⟩x") == Shown("  1. x", "⟨⟩x"))
    }

    @Test func tabChangesTheLevel() {
        func tab(_ marked: String, isOut: Bool = false) -> Shown? {
            let (document, selection) = open(marked)
            return document.making(document.editIndenting(isOut: isOut, in: selection))
        }
        #expect(tab("- a\n- ⟨⟩b") == Shown("- a\n  - b", "a\n⟨⟩b"))
        #expect(tab("- a\n  - ⟨⟩b", isOut: true) == Shown("- a\n- b", "a\n⟨⟩b"))
        #expect(tab("- a\n- b⟨⟩") == nil)
        #expect(tab("⟨⟩b") == nil)
    }
}

@Suite struct EnterKey {
    @Test func continuesBullets() {
        #expect(enter("- one⟨⟩") == Shown("- one\n- ", "one\n⟨⟩"))
        #expect(enter("* one⟨⟩") == Shown("* one\n* ", "one\n⟨⟩"))
        #expect(enter("  - one⟨⟩") == Shown("  - one\n  - ", "one\n⟨⟩"))
        #expect(enter("- on⟨⟩e") == Shown("- on\n- e", "on\n⟨⟩e"))
        #expect(enter("- o⟨n⟩e") == Shown("- o\n- e", "o\n⟨⟩e"))
    }

    @Test func continuesNumbers() {
        #expect(enter("1. a⟨⟩") == Shown("1. a\n2. ", "a\n⟨⟩"))
        #expect(enter("9) a⟨⟩") == Shown("9) a\n10) ", "a\n⟨⟩"))
        #expect(enter("1. a⟨⟩\n2. b\n3. c")?.source == "1. a\n2. \n3. b\n4. c")
        #expect(enter("1. a⟨⟩\n   - nested\n2. b")?.source == "1. a\n2. \n   - nested\n3. b")
        #expect(enter("1. a⟨⟩\n2. b\n\n2. other list")?.source == "1. a\n2. \n3. b\n\n2. other list")
    }

    @Test func emptyItemEndsList() {
        #expect(enter("- ⟨⟩") == Shown("", "⟨⟩"))
        #expect(enter("- a\n- ⟨⟩") == Shown("- a\n", "a\n⟨⟩"))
        #expect(enter("1. a\n2. ⟨⟩") == Shown("1. a\n", "a\n⟨⟩"))
        #expect(enter("> a\n> ⟨⟩") == Shown("> a\n", "a\n⟨⟩"))
    }

    @Test func otherLines() {
        #expect(enter("ab⟨⟩c") == Shown("ab\nc", "ab\n⟨⟩c"))
        #expect(enter("# Heading⟨⟩") == Shown("# Heading\n", "Heading\n⟨⟩"))
        #expect(enter("> quo⟨⟩te") == Shown("> quo\n> te", "quo\n⟨⟩te"))
        // Half of something bold is bold.
        #expect(enter("**one ⟨⟩two**")?.screen == "one \n⟨⟩two")
        #expect(enter("**one⟨⟩two**") == Shown("**one**\n**two**", "one\n⟨⟩two"))
        #expect(enter("[one⟨⟩two](u)")?.screen == "one\n⟨⟩two")
    }

    @Test func aFenceBecomesCode() {
        #expect(enter("```⟨⟩") == Shown("```\n\n```", "⟨⟩"))
        #expect(enter("> ```⟨⟩") == Shown("> ```\n>\n> ```", "⟨⟩") || enter("> ```⟨⟩") == Shown("> ```\n> \n> ```", "⟨⟩"))
        #expect(enter("> ```\n> a⟨⟩\n> ```\nb")?.source == "> ```\n> a\n> \n> ```\nb")
        #expect(enter("a\n~~~swift⟨⟩\nb") == Shown("a\n~~~swift\n\n~~~\nb", "a\n⟨⟩\nb"))
        #expect(enter("```\nco⟨⟩de\n```") == Shown("```\nco\nde\n```", "co\n⟨⟩de"))
    }

    @Test func stayingText() {
        // The second line must not become a list item.
        #expect(enter("a⟨⟩- b") == Shown("a\n\\- b", "a\n⟨⟩- b"))
    }
}

@Suite struct BackspaceKey {
    @Test func takesTheFormattingOffFirst() {
        #expect(backspace("# ⟨⟩Title") == Shown("Title", "⟨⟩Title"))
        #expect(backspace("a\n- ⟨⟩item") == Shown("a\nitem", "a\n⟨⟩item"))
        #expect(backspace("> ⟨⟩quote") == Shown("quote", "⟨⟩quote"))
        #expect(backspace("> - ⟨⟩item") == Shown("> item", "⟨⟩item"))
        #expect(backspace("- ⟨⟩") == Shown("", "⟨⟩"))
    }

    @Test func elsewhereItOnlyDeletes() {
        #expect(backspace("- i⟨⟩tem") == nil)
        #expect(backspace("a\n⟨⟩b") == nil)
        #expect(backspace("# ⟨⟩Title", hasTitle: true) == nil)
    }
}

@Suite struct LinkOpening {
    @Test func allowsWebAndMail() {
        #expect(LinkPolicy.openableURL(for: "https://example.com/a")?.absoluteString == "https://example.com/a")
        #expect(LinkPolicy.openableURL(for: "mailto:a@b.c")?.absoluteString == "mailto:a@b.c")
        #expect(LinkPolicy.openableURL(for: "example.com/page")?.absoluteString == "https://example.com/page")
        #expect(LinkPolicy.openableURL(for: "www.example.com")?.absoluteString == "https://www.example.com")
    }

    @Test func refusesOtherSchemes() {
        #expect(LinkPolicy.openableURL(for: "file:///etc/passwd") == nil)
        #expect(LinkPolicy.openableURL(for: "javascript:alert(1)") == nil)
        #expect(LinkPolicy.openableURL(for: "someapp://do") == nil)
        #expect(LinkPolicy.openableURL(for: "notes") == nil)
        #expect(LinkPolicy.openableURL(for: "") == nil)
    }
}

@Suite struct StrikethroughCommand {
    @Test func strikesAndUnstrikes() {
        #expect(run(.strikethrough, "a ⟨word⟩ b") == Shown("a ~~word~~ b", "a ⟨word⟩ b"))
        #expect(run(.strikethrough, "a wo⟨⟩rd b") == Shown("a ~~word~~ b", "a wo⟨⟩rd b"))
        #expect(run(.strikethrough, "a ~~⟨word⟩~~ b") == Shown("a word b", "a ⟨word⟩ b"))
        #expect(run(.strikethrough, "**⟨a⟩ b**")?.source == "**~~a~~ b**")
        #expect(run(.strikethrough, "⟨a\n- b⟩")?.source == "~~a~~\n- ~~b~~")
        #expect(typing(.strikethrough, "a ⟨⟩")?[.strikethrough] == true)
    }

    @Test func aHeadingWithALineBelowGetsAMark() {
        #expect(run(.strikethrough, "⟨a⟩ b\n===\nc")?.source == "# ~~a~~ b\nc")
        #expect(run(.heading(3), "⟨⟩a\n---\nc")?.source == "### a\nc")
        #expect(run(.heading(0), "⟨⟩a\n---\nc")?.source == "a\nc")
        #expect(run(.quote, "⟨⟩a\n---\nc")?.source == "> ## a\nc")
        #expect(backspace("⟨⟩a\n===\nc")?.source == "a\nc")
        #expect(enter("a⟨⟩\n===\nc")?.source == "# a\n\nc")
    }

    @Test func bodyTextAboveARuleKeepsTheRule() {
        #expect(run(.heading(0), "# ⟨⟩a\n---\nc")?.source == "a\n***\nc")
    }
}
