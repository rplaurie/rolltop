import Foundation
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@Suite struct NoteTitleTests {
    @Test(arguments: [
        ("", ""),
        (" \n\t\n", ""),
        ("Plain", "Plain"),
        ("\n\n  First\nSecond", "First"),
        ("First\r\nSecond", "First"),
        ("# Heading", "Heading"),
        ("### **Bold** and *italic*", "Bold and italic"),
        ("***Both***", "Both"),
        ("# <u>Under</u>lined **<U>bold</U>**", "Underlined bold"),
        ("[<u>site</u>](https://example.com)", "site"),
        ("# <u></u>", "<u></u>"),
        ("# `code` and ![a picture](x.png)", "code and a picture"),
        ("> quote", "quote"),
        ("<u>Unclosed <b>tag</b>", "<u>Unclosed <b>tag</b>"),
        (#"\<u>Escaped\</u>"#, "<u>Escaped</u>"),
        ("- item", "item"),
        ("~~Old~~ new", "Old new"),
        ("Title\n===\nText", "Title"),
        ("**Title**\n---", "Title"),
        ("~a~ # 2 * 3 * 4", "~a~ # 2 * 3 * 4"),
        ("2. item", "item"),
        ("See [the site](https://example.com) now", "See the site now"),
        (#"2 \* 3"#, "2 * 3"),
        ("snake_case_name", "snake_case_name"),
        // The title line is empty, whatever comes below it.
        ("# ", ""),
        ("# \n- \nText", ""),
        ("# - item", "- item"),
        ("a \t b", "a b"),
        ("日本語 👩‍👩‍👧", "日本語 👩‍👩‍👧"),
    ])
    func derivesTheTitle(body: String, title: String) {
        #expect(NoteTitle.title(of: body) == title)
    }

    @Test func limitsTheLength() {
        #expect(NoteTitle.title(of: String(repeating: "é", count: 5000)).count == NoteTitle.maxLength)
        // One character made of very many bytes.
        let stacked = "a" + String(repeating: "\u{301}", count: 100_000)
        #expect(NoteTitle.title(of: stacked).utf8.count <= NoteTitle.maxLength * 8)
    }

    @Test func cutsBetweenWordsToo() {
        let words = Array(repeating: "a", count: 300)
        #expect(NoteTitle.title(of: words.joined(separator: " \t ")) == String(words.joined(separator: " ").prefix(NoteTitle.maxLength)))
        let long = String(repeating: "b", count: NoteTitle.maxLength - 1)
        for (body, title) in [("\(long) cd", "\(long) "), ("\(long)c d", "\(long)c"), ("\(long)  ", long)] {
            #expect(NoteTitle.title(of: body) == title)
        }
    }

    /// The title is made with every save, so its line must not take long, whatever is in it.
    @Test(arguments: ["The **quick** fox. ", "x* ", "[](", "[a](b)", "<u>", "\\*", " ", "a", "\u{301}", "السلام "])
    func aVeryLongLineIsQuick(unit: String) {
        for length in [1 << 12, 1 << 14, 1 << 17, 1 << 20] {
            let body = "# " + String(repeating: unit, count: length / unit.utf8.count)
            let time = processorTime { _ = NoteTitle.title(of: body) }
            guard time < .seconds(1) else {
                Issue.record("\(length) bytes of \(unit) took \(time)")
                return
            }
        }
    }

    @Test(arguments: ["*New*", "~~New~~", "===", "a_b_ `c`", "[x](y)", "<u>x</u>", "\\*", "#"])
    func aTitleShowsAsItWasWritten(title: String) {
        #expect(NoteTitle.title(of: NoteTitle.replacingTitle(of: "# **Old**\nBody", with: title)) == title)
    }

    @Test(arguments: [
        ("", "New", "# New"),
        ("# \nBody", "New", "# New\nBody"),
        ("# Old\nBody", "New", "# New\nBody"),
        ("Old\nBody", "New", "# New\nBody"),
        ("\n## **Old** one\nBody", "New", "# New\nBody"),
        ("- Old\n- Other", "New", "# New\n- Other"),
        ("# Old", "- New", "# - New"),
        // What the user writes in a title field isn't Markdown.
        ("# Old", "2 * 3 * 4", "# 2 * 3 * 4"),
    ])
    func replacesTheTitle(body: String, title: String, expected: String) {
        #expect(NoteTitle.title(of: expected) == title)
        #expect(NoteTitle.replacingTitle(of: body, with: title) == expected)
    }
}
