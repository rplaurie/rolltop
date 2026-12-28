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
        ("#", "# "),
        ("- item\n- other", "# item\n- other"),
        ("  2. item", "# item"),
        ("\n \n  First\n\nBody", "# First\n\nBody"),
        ("First\r\nSecond", "# First\r\nSecond"),
        ("\n\n", "# \n\n"),
    ])
    func addsTheHeading(text: String, expected: String) {
        #expect(TitleLine.added(to: text) == expected)
        #expect(TitleLine.added(to: expected) == expected)
        #expect(MarkdownParser.parse(expected).first?.heading?.level == 1)
    }

    private func check(_ text: String, _ edits: (NSRange, String)...) -> TitleLine.Verdict {
        TitleLine.check(replacing: edits.map(\.0), with: edits.map(\.1), in: text as NSString)
    }

    @Test func editsAfterTheMarkAreAllowed() {
        #expect(check("# Title", (NSRange(location: 2, length: 5), "")) == .allowed)
        #expect(check("# Title\nBody", (NSRange(location: 7, length: 1), "")) == .allowed)
        #expect(check("# ", (NSRange(location: 2, length: 0), "x")) == .allowed)
        // Without a title there's no mark to keep.
        #expect(check("Text", (NSRange(location: 0, length: 4), "")) == .allowed)
    }

    @Test func editsOfOnlyTheMarkAreRefused() {
        #expect(check("# Title", (NSRange(location: 1, length: 1), "")) == .refused)
        #expect(check("# Title", (NSRange(location: 0, length: 2), "- ")) == .refused)
        #expect(check("# ", (NSRange(location: 0, length: 2), "")) == .refused)
    }

    @Test(arguments: [
        // Deleting everything, or part of the mark and some text.
        ("# Title\nBody", NSRange(location: 0, length: 12), "", "# ", 2),
        ("# Title\nBody", NSRange(location: 1, length: 4), "", "# le\nBody", 2),
        ("# Title\nBody", NSRange(location: 0, length: 12), "- New\n- Body", "# New\n- Body", 12),
        ("# Title", NSRange(location: 0, length: 0), "A ", "# A Title", 4),
    ])
    func editsAcrossTheMarkKeepIt(text: String, range: NSRange, replacement: String, expected: String, caret: Int) throws {
        guard case .changed(let edit) = check(text, (range, replacement)) else {
            Issue.record("not changed")
            return
        }
        #expect(edit.applied(to: text) == expected)
        #expect(edit.selection == NSRange(location: caret, length: 0))
    }

    @Test func replacingEverywhereSkipsTheMark() {
        let text = "# a # b\n# c"
        let hashes = [0, 4, 8].map { (NSRange(location: $0, length: 1), "+") }
        guard case .changed(let edit) = check(text, hashes[0], hashes[1], hashes[2]) else {
            Issue.record("not changed")
            return
        }
        #expect(edit.applied(to: text) == "# a + b\n+ c")
    }

    @Test(arguments: [
        ("# ", NSRange(location: 2, length: 0), "# Pasted\nBody", "# Pasted\nBody"),
        ("# ", NSRange(location: 2, length: 0), "## Pasted", "# Pasted"),
        ("# ", NSRange(location: 2, length: 0), "\n\n- one\n- two", "# one\n- two"),
        ("# Title\nBody", NSRange(location: 0, length: 7), "New", "# New\nBody"),
        ("# Title\nBody", NSRange(location: 0, length: 12), "### New\ntext", "# New\ntext"),
        ("# Title", NSRange(location: 4, length: 0), "a\nb", "# Tia\nbtle"),
        // Elsewhere the pasted text stays as it is.
        ("# Title\n", NSRange(location: 8, length: 0), "## Sub", "# Title\n## Sub"),
    ])
    func pastes(text: String, range: NSRange, pasted: String, expected: String) {
        let edit = TitleLine.paste(pasted, over: range, in: text as NSString)
        #expect(edit.applied(to: text) == expected)
    }

    // MARK: Commands

    private func apply(_ command: EditorCommand, _ text: String, _ selection: NSRange) -> (text: String, selection: NSRange)? {
        MarkdownCommands.edit(for: command, in: text, selection: selection, hasTitle: true)
            .map { ($0.applied(to: text), $0.selection) }
    }

    @Test(arguments: [EditorCommand.heading(0), .heading(1), .heading(2), .heading(3), .bulletList, .numberedList])
    func blockCommandsSkipTheTitle(command: EditorCommand) {
        #expect(apply(command, "# Title", NSRange(location: 4, length: 0)) == nil)
        #expect(apply(command, "# ", NSRange(location: 2, length: 0)) == nil)
        #expect(apply(command, "# Title\nBody", NSRange(location: 0, length: 8)) == nil)
    }

    @Test func blockCommandsApplyBelowTheTitle() throws {
        let list = try #require(apply(.bulletList, "# Title\none\ntwo", NSRange(location: 0, length: 15)))
        #expect(list.text == "# Title\n- one\n- two")
        #expect(list.selection == NSRange(location: 0, length: 19))
        let heading = try #require(apply(.heading(2), "# Title\none", NSRange(location: 8, length: 0)))
        #expect(heading.text == "# Title\n## one")
    }

    @Test func inlineCommandsWorkInTheTitle() throws {
        #expect(try #require(apply(.bold, "# Title", NSRange(location: 0, length: 7))).text == "# **Title**")
        #expect(try #require(apply(.italic, "# Title", NSRange(location: 4, length: 0))).text == "# *Title*")
        #expect(try #require(apply(.link, "# Title", NSRange(location: 0, length: 7))).text == "# [Title]()")
    }
}
