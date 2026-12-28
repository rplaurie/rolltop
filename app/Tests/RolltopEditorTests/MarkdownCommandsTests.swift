import Foundation
@testable import RolltopEditor
import Testing

// Selections are written inline: "⟨" and "⟩" mark the selection, and "⟨⟩" is a caret.

private func parse(_ marked: String) -> (String, NSRange) {
    let ns = marked as NSString
    let open = ns.range(of: "⟨")
    let close = ns.range(of: "⟩")
    precondition(open.location != NSNotFound && close.location != NSNotFound, "mark the selection")
    let text = marked.replacingOccurrences(of: "⟨", with: "").replacingOccurrences(of: "⟩", with: "")
    return (text, NSRange(location: open.location, length: close.location - open.location - open.length))
}

private func mark(_ text: String, _ selection: NSRange) -> String {
    let ns = text as NSString
    return ns.substring(to: selection.location) + "⟨" + ns.substring(with: selection) + "⟩"
        + ns.substring(from: NSMaxRange(selection))
}

/// Runs a command on marked text and returns the marked result, or nil.
private func run(_ command: EditorCommand, _ marked: String, url: String? = nil) -> String? {
    let (text, selection) = parse(marked)
    guard let edit = MarkdownCommands.edit(for: command, in: text, selection: selection, suggestedURL: url) else { return nil }
    return mark(edit.applied(to: text), edit.selection)
}

private func enter(_ marked: String) -> String? {
    let (text, selection) = parse(marked)
    guard let edit = MarkdownCommands.insertNewline(in: text, selection: selection) else { return nil }
    return mark(edit.applied(to: text), edit.selection)
}

@Suite struct BoldAndItalic {
    @Test func wrapsSelection() {
        #expect(run(.bold, "hello ⟨world⟩") == "hello **⟨world⟩**")
        #expect(run(.italic, "hello ⟨world⟩") == "hello *⟨world⟩*")
    }

    @Test func leavesSurroundingSpacesOutside() {
        #expect(run(.bold, "⟨hello ⟩world") == "**⟨hello⟩** world")
        #expect(run(.bold, "⟨   ⟩") == nil)
    }

    @Test func unwrapsWhenSelectionIsInsideOrIncludesMarks() {
        #expect(run(.bold, "hello **⟨world⟩**") == "hello ⟨world⟩")
        #expect(run(.bold, "hello ⟨**world**⟩") == "hello ⟨world⟩")
        #expect(run(.bold, "**hel⟨lo⟩ world**") == "hel⟨lo⟩ world")
        #expect(run(.italic, "_⟨it⟩_") == "⟨it⟩")
    }

    @Test func caretInsideEmphasisUnwraps() {
        #expect(run(.bold, "**wo⟨⟩rld**") == "wo⟨⟩rld")
        #expect(run(.italic, "a *wo⟨⟩rd* b") == "a wo⟨⟩rd b")
    }

    @Test func caretInsideWordWrapsWord() {
        #expect(run(.bold, "say wo⟨⟩rd now") == "say **wo⟨⟩rd** now")
    }

    @Test func caretElsewhereInsertsPairThenRemovesIt() {
        #expect(run(.bold, "word ⟨⟩") == "word **⟨⟩**")
        #expect(run(.bold, "word **⟨⟩**") == "word ⟨⟩")
        #expect(run(.italic, "word⟨⟩") == "word*⟨⟩*")
        #expect(run(.italic, "*⟨⟩*") == "⟨⟩")
    }

    @Test func boldAndItalicCombine() {
        #expect(run(.italic, "**a ⟨b⟩ c**") == "**a *⟨b⟩* c**")
        #expect(run(.italic, "***⟨x⟩***") == "**⟨x⟩**")
        #expect(run(.bold, "***⟨x⟩***") == "*⟨x⟩*")
    }

    @Test func wrappingAbsorbsInnerEmphasisOfSameKind() {
        #expect(run(.bold, "⟨a **b** c⟩") == "**⟨a b c⟩**")
    }

    @Test func multiLineSelectionWrapsEachLine() {
        #expect(run(.bold, "⟨one\ntwo⟩") == "**⟨one**\n**two⟩**")
        #expect(run(.bold, "- ⟨one\n- two⟩") == "- **⟨one**\n- **two⟩**")
        #expect(run(.bold, "⟨one\n\ntwo⟩") == "**⟨one**\n\n**two⟩**")
        #expect(run(.bold, "**⟨one**\n**two⟩**") == "⟨one\ntwo⟩")
    }

    @Test func headingMarkerStaysOutside() {
        #expect(run(.bold, "⟨# Title⟩") == "# **⟨Title⟩**")
    }
}

@Suite struct Underline {
    @Test func wrapsAndUnwrapsASelection() {
        #expect(run(.underline, "hello ⟨world⟩") == "hello <u>⟨world⟩</u>")
        #expect(run(.underline, "⟨hello ⟩world") == "<u>⟨hello⟩</u> world")
        #expect(run(.underline, "hello <u>⟨world⟩</u>") == "hello ⟨world⟩")
        #expect(run(.underline, "hello ⟨<u>world</u>⟩") == "hello ⟨world⟩")
        #expect(run(.underline, "<U>hel⟨lo⟩ world</U>") == "hel⟨lo⟩ world")
        #expect(run(.underline, "⟨   ⟩") == nil)
    }

    @Test func atTheCaret() {
        #expect(run(.underline, "say wo⟨⟩rd now") == "say <u>wo⟨⟩rd</u> now")
        #expect(run(.underline, "say <u>wo⟨⟩rd</u> now") == "say wo⟨⟩rd now")
        #expect(run(.underline, "word ⟨⟩") == "word <u>⟨⟩</u>")
        #expect(run(.underline, "word <u>⟨⟩</u>") == "word ⟨⟩")
        #expect(run(.underline, "⟨⟩") == "<u>⟨⟩</u>")
    }

    @Test func eachLineIsWrappedSeparately() {
        #expect(run(.underline, "⟨one\n\n- two⟩") == "<u>⟨one</u>\n\n- <u>two⟩</u>")
        #expect(run(.underline, "<u>⟨one</u>\n\n- <u>two⟩</u>") == "⟨one\n\n- two⟩")
        #expect(run(.underline, "⟨# One⟩") == "# <u>⟨One⟩</u>")
        // Underlined and plain lines together become underlined.
        #expect(run(.underline, "<u>o⟨ne</u>\ntwo⟩") == "<u>o⟨ne</u>\n<u>two⟩</u>")
    }

    @Test func joinsUnderlinesInTheSelection() {
        #expect(run(.underline, "⟨a <u>b</u> c⟩") == "<u>⟨a b c⟩</u>")
        #expect(run(.underline, "⟨a <u>b⟩ c</u> d") == "<u>⟨a b⟩ c</u> d")
        #expect(run(.underline, "<u>a ⟨b</u> c⟩") == "<u>a ⟨b c⟩</u>")
    }

    @Test func goesOutsideBoldAndItalic() {
        // `un**<u>der</u>**ed` isn't bold in CommonMark.
        #expect(run(.underline, "un**⟨der⟩**ed") == "un<u>**⟨der⟩**</u>ed")
        #expect(run(.underline, "un**d⟨⟩er**ed") == "un<u>**d⟨⟩er**</u>ed")
        #expect(run(.underline, "***⟨x⟩***") == "<u>***⟨x⟩***</u>")
        #expect(run(.underline, "**⟨⟩**") == "<u>**⟨⟩**</u>")
        #expect(run(.underline, "**a ⟨b⟩ c**") == "**a <u>⟨b⟩</u> c**")
    }

    @Test func boldAndItalicGoInside() {
        #expect(run(.bold, "un<u>⟨der⟩</u>ed") == "un<u>**⟨der⟩**</u>ed")
        #expect(run(.bold, "un⟨<u>der</u>⟩ed") == "un<u>**⟨der⟩**</u>ed")
        #expect(run(.italic, "<u>⟨⟩</u>") == "<u>*⟨⟩*</u>")
        #expect(run(.italic, "⟨a <u>b</u>⟩") == "*⟨a <u>b</u>⟩*")
    }

    @Test func eachMarkComesOffAlone() {
        #expect(run(.bold, "<u>**⟨x⟩**</u>") == "<u>⟨x⟩</u>")
        #expect(run(.bold, "⟨<u>**x**</u>⟩") == "<u>⟨x⟩</u>")
        #expect(run(.underline, "<u>**⟨x⟩**</u>") == "**⟨x⟩**")
        #expect(run(.underline, "**⟨<u>x</u>⟩**") == "**⟨x⟩**")
        #expect(run(.underline, "⟨**<u>x</u>**⟩") == "**⟨x⟩**")
        #expect(run(.underline, "<u>**⟨⟩**</u>") == "**⟨⟩**")
        #expect(run(.bold, "<u>**⟨⟩**</u>") == "<u>⟨⟩</u>")
    }

    @Test func worksWithLinks() {
        #expect(run(.underline, "[⟨docs⟩](u)") == "[<u>⟨docs⟩</u>](u)")
        #expect(run(.underline, "⟨[docs](u)⟩") == "<u>⟨[docs](u)⟩</u>")
        #expect(run(.link, "<u>⟨docs⟩</u>", url: "https://x.com") == "<u>[docs](https://x.com)⟨⟩</u>")
        #expect(run(.link, "[<u>do⟨⟩cs</u>](u)") == "<u>do⟨⟩cs</u>")
    }

    @Test func neverSplitsATag() {
        #expect(run(.underline, "<⟨⟩u>word</u>") == "⟨⟩word")
        #expect(run(.underline, "<u>word</⟨⟩u>") == "word⟨⟩")
        #expect(run(.bold, "<u>a b</⟨⟩u>") == "<u>a b**⟨⟩**</u>")
        #expect(run(.bold, "⟨a <⟩u>b</u>") == "**⟨a⟩** <u>b</u>")
        #expect(run(.bold, "<u>a</⟨u> b⟩") == "<u>a</u> **⟨b⟩**")
        #expect(run(.bold, "<⟨u>a</⟩u>") == "<u>**⟨a⟩**</u>")
        #expect(run(.bold, "⟨<u⟩>a</u>") == nil)
    }

    @Test func worksInATitle() throws {
        func title(_ marked: String) throws -> String {
            let (text, selection) = parse(marked)
            let edit = try #require(MarkdownCommands.edit(for: .underline, in: text, selection: selection, hasTitle: true))
            return mark(edit.applied(to: text), edit.selection)
        }
        #expect(try title("# ⟨⟩") == "# <u>⟨⟩</u>")
        #expect(try title("⟨# Title⟩") == "# <u>⟨Title⟩</u>")
        #expect(try title("# <u>Ti⟨⟩tle</u>") == "# Ti⟨⟩tle")
        #expect(try title("⟨# Title\nbody⟩") == "# <u>⟨Title</u>\n<u>body⟩</u>")
    }
}

@Suite struct Links {
    @Test func selectedTextBecomesLinkText() {
        #expect(run(.link, "see ⟨docs⟩") == "see [docs](⟨⟩)")
        #expect(run(.link, "see ⟨docs⟩", url: "https://x.com") == "see [docs](https://x.com)⟨⟩")
    }

    @Test func selectedURLBecomesDestination() {
        #expect(run(.link, "⟨https://x.com/a⟩") == "[⟨⟩](https://x.com/a)")
    }

    @Test func caretInsertsEmptyLink() {
        #expect(run(.link, "a ⟨⟩") == "a [⟨⟩]()")
        #expect(run(.link, "a ⟨⟩", url: "https://x.com") == "a [⟨⟩](https://x.com)")
        #expect(run(.link, "a ⟨⟩", url: "not a url") == "a [⟨⟩]()")
    }

    @Test func insideLinkRemovesIt() {
        #expect(run(.link, "a [do⟨⟩cs](https://x.com) b") == "a do⟨⟩cs b")
        #expect(run(.link, "⟨[docs](u)⟩") == "⟨docs⟩")
    }

    @Test func refusesMultiLineSelection() {
        #expect(run(.link, "⟨a\nb⟩") == nil)
    }

    @Test func urlDetection() {
        #expect(MarkdownCommands.looksLikeURL("https://example.com"))
        #expect(MarkdownCommands.looksLikeURL("mailto:a@b.c"))
        #expect(MarkdownCommands.looksLikeURL("www.example.com"))
        #expect(!MarkdownCommands.looksLikeURL("example"))
        #expect(!MarkdownCommands.looksLikeURL("https://a b"))
    }
}

@Suite struct Headings {
    @Test func setsLevel() {
        #expect(run(.heading(1), "Ti⟨⟩tle") == "# Ti⟨⟩tle")
        #expect(run(.heading(2), "# Ti⟨⟩tle") == "## Ti⟨⟩tle")
        #expect(run(.heading(3), "⟨⟩Title") == "### ⟨⟩Title")
    }

    @Test func sameLevelTogglesOff() {
        #expect(run(.heading(1), "# Ti⟨⟩tle") == "Ti⟨⟩tle")
    }

    @Test func bodyTextRemovesHeading() {
        #expect(run(.heading(0), "### Ti⟨⟩tle") == "Ti⟨⟩tle")
        #expect(run(.heading(0), "Ti⟨⟩tle") == nil)
    }

    @Test func replacesListMarker() {
        #expect(run(.heading(2), "- it⟨⟩em") == "## it⟨⟩em")
    }

    @Test func caretInMarkerMovesAfterIt() {
        #expect(run(.heading(2), "#⟨⟩ Title") == "## ⟨⟩Title")
    }

    @Test func eachSelectedLine() {
        #expect(run(.heading(3), "⟨a\nb⟩") == "### ⟨a\n### b⟩")
        #expect(run(.heading(1), "⟨a\n⟩b") == "# ⟨a\n⟩b")
    }
}

@Suite struct Lists {
    @Test func bulletToggles() {
        #expect(run(.bulletList, "it⟨⟩em") == "- it⟨⟩em")
        #expect(run(.bulletList, "- it⟨⟩em") == "it⟨⟩em")
        #expect(run(.bulletList, "⟨⟩") == "- ⟨⟩")
    }

    @Test func numbersEachLineSkippingBlankOnes() {
        #expect(run(.numberedList, "⟨a\nb\n\nc⟩") == "1. ⟨a\n2. b\n\n3. c⟩")
    }

    @Test func switchesKind() {
        #expect(run(.numberedList, "- ⟨a\n- b⟩") == "1. ⟨a\n2. b⟩")
        #expect(run(.bulletList, "1. ⟨a\n2. b⟩") == "- ⟨a\n- b⟩")
        #expect(run(.bulletList, "# ⟨⟩x") == "- ⟨⟩x")
    }

    @Test func mixedSelectionBecomesOneList() {
        #expect(run(.bulletList, "- ⟨a\nb⟩") == "- ⟨a\n- b⟩")
    }

    @Test func continuesNumberingFromLineAbove() {
        #expect(run(.numberedList, "1. a\n⟨⟩b") == "1. a\n2. ⟨⟩b")
    }

    @Test func keepsNestedIndent() {
        #expect(run(.numberedList, "  - ⟨⟩x") == "  1. ⟨⟩x")
    }
}

@Suite struct EnterKey {
    @Test func continuesBullets() {
        #expect(enter("- one⟨⟩") == "- one\n- ⟨⟩")
        #expect(enter("* one⟨⟩") == "* one\n* ⟨⟩")
        #expect(enter("  - one⟨⟩") == "  - one\n  - ⟨⟩")
    }

    @Test func splitsItemAtCaret() {
        #expect(enter("- on⟨⟩e") == "- on\n- ⟨⟩e")
        #expect(enter("- o⟨n⟩e") == "- o\n- ⟨⟩e")
    }

    @Test func continuesNumbers() {
        #expect(enter("1. a⟨⟩") == "1. a\n2. ⟨⟩")
        #expect(enter("9) a⟨⟩") == "9) a\n10) ⟨⟩")
    }

    @Test func renumbersFollowingItems() {
        #expect(enter("1. a⟨⟩\n2. b\n3. c") == "1. a\n2. ⟨⟩\n3. b\n4. c")
        #expect(enter("1. a⟨⟩\n   - nested\n2. b") == "1. a\n2. ⟨⟩\n   - nested\n3. b")
        #expect(enter("1. a⟨⟩\n2. b\n\n2. other list") == "1. a\n2. ⟨⟩\n3. b\n\n2. other list")
    }

    @Test func emptyItemEndsList() {
        #expect(enter("- ⟨⟩") == "⟨⟩")
        #expect(enter("- a\n- ⟨⟩") == "- a\n⟨⟩")
        #expect(enter("1. a\n2. ⟨⟩") == "1. a\n⟨⟩")
    }

    @Test func ordinaryLinesUseDefaultBehaviour() {
        #expect(enter("abc⟨⟩") == nil)
        #expect(enter("# Heading⟨⟩") == nil)
        #expect(enter("⟨⟩- a") == nil)
        #expect(enter("⟨- a\nb⟩") == nil)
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
