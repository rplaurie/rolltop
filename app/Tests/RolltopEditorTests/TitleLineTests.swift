import Foundation
@testable import RolltopEditor
import Testing

@Suite struct TitleLineTests {
    @Test(arguments: [
        ("", "# "),
        ("Plain\nBody", "# Plain\nBody"),
        ("# Title\nBody", "# Title\nBody"),
        ("# ", "# "),
        ("# \nBody", "# \nBody"),
        ("#\tTabbed", "#\tTabbed"),
        ("## Two", "# Two"),
        ("### **Bold** three", "# **Bold** three"),
        ("###### Six", "# Six"),
        ("####### Seven", "# ####### Seven"),
        ("#hashtag", "# #hashtag"),
        ("- item\n- other", "# item\n- other"),
        ("  2. item", "# item"),
        ("> quote", "# quote"),
        ("---\nBody", "# ---\nBody"),
        ("\n \n  First\n\nBody", "# First\n\nBody"),
        ("First\r\nSecond", "# First\r\nSecond"),
        ("\n\n", "# \n\n"),
    ])
    func addsTheHeading(text: String, expected: String) {
        #expect(TitleLine.added(to: text) == expected)
        #expect(TitleLine.added(to: expected) == expected)
        #expect(MarkdownParser.parse(expected).first?.heading?.level == 1)
    }

    /// Replaces a range on screen in a document with a title.
    private func replace(_ range: NSRange, in source: String, with text: String) -> Shown? {
        let document = MarkdownDocument(source, hasTitle: true)
        return document.making(document.edit(replacing: range, with: Array(text.utf16)))
    }

    @Test func editsKeepTheMark() {
        #expect(replace(NSRange(location: 0, length: 10), in: "# Title\nBody", with: "") == Shown("# ", "⟨⟩"))
        #expect(replace(NSRange(location: 0, length: 10), in: "# Title\nBody", with: "- New") == Shown("# - New", "- New⟨⟩"))
        #expect(replace(NSRange(location: 0, length: 0), in: "# Title", with: "A ") == Shown("# A Title", "A ⟨⟩Title"))
        #expect(replace(NSRange(location: 5, length: 1), in: "# Title\n- one", with: "") == Shown("# Titleone", "Title⟨⟩one"))
    }

    @Test(arguments: [
        ("# ", NSRange(location: 0, length: 0), "# Pasted\nBody", "# Pasted\nBody"),
        ("# ", NSRange(location: 0, length: 0), "## Pasted", "# Pasted"),
        ("# ", NSRange(location: 0, length: 0), "- one\n- two", "# one\n- two"),
        ("# Title\nBody", NSRange(location: 0, length: 5), "New", "# New\nBody"),
        ("# Title\nBody", NSRange(location: 0, length: 10), "### New\ntext", "# New\ntext"),
        ("# Title", NSRange(location: 2, length: 0), "a\nb", "# Tia\nbtle"),
        // Elsewhere the pasted text stays as it is.
        ("# Title\n", NSRange(location: 6, length: 0), "## Sub", "# Title\n## Sub"),
    ])
    func pastes(text: String, range: NSRange, pasted: String, expected: String) {
        let document = MarkdownDocument(text, hasTitle: true)
        #expect(document.making(document.editPasting(pasted, over: range)) == expected)
    }

    // MARK: Commands

    private func run(_ command: EditorCommand, _ marked: String) -> Shown? {
        let (document, selection) = open(marked, hasTitle: true)
        guard case .edit(let edit) = document.result(of: command, in: selection) else { return nil }
        return document.making(edit)
    }

    @Test(arguments: [EditorCommand.heading(0), .heading(1), .heading(2), .heading(3), .bulletList, .numberedList, .quote])
    func blockCommandsSkipTheTitle(command: EditorCommand) {
        #expect(run(command, "# Ti⟨⟩tle") == nil)
        #expect(run(command, "# ⟨⟩") == nil)
        #expect(run(command, "⟨# Title\n⟩Body") == nil)
    }

    @Test func blockCommandsApplyBelowTheTitle() {
        #expect(run(.bulletList, "⟨# Title\none\ntwo⟩")?.source == "# Title\n- one\n- two")
        #expect(run(.heading(2), "# Title\n⟨⟩one")?.source == "# Title\n## one")
    }

    @Test func inlineCommandsWorkInTheTitle() {
        #expect(run(.bold, "⟨# Title⟩") == Shown("# **Title**", "⟨Title⟩"))
        #expect(run(.italic, "# Ti⟨⟩tle") == Shown("# *Title*", "Ti⟨⟩tle"))
    }

    /// The line that made the title a heading would be text below it.
    @Test(arguments: [
        ("Title\n===\nBody", "# Title\nBody"), ("Title\n---", "# Title\n"), ("\n Title\r\n---\r\n\r\nBody", "# Title\r\n\r\nBody"),
        ("Title\n\n---\nBody", "# Title\n\n---\nBody"), ("- Title\n---\nBody", "# Title\n---\nBody"), ("Title\n--", "# Title\n--"),
        ("# Title\n===", "# Title\n==="),
    ])
    func takesALineBelowAway(text: String, expected: String) {
        #expect(TitleLine.added(to: text) == expected)
    }
}
