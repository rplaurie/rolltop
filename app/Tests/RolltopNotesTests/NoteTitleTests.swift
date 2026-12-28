@testable import RolltopNotes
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
        ("# <u></u>", ""),
        ("<u>Unclosed <b>tag</b>", "<u>Unclosed <b>tag</b>"),
        (#"\<u>Escaped\</u>"#, "<u>Escaped</u>"),
        ("- item", "item"),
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

    @Test(arguments: [
        ("", "New", "# New"),
        ("# \nBody", "New", "# New\nBody"),
        ("# Old\nBody", "New", "# New\nBody"),
        ("Old\nBody", "New", "# New\nBody"),
        ("\n## **Old** one\nBody", "New", "# New\nBody"),
        ("- Old\n- Other", "New", "# New\n- Other"),
        ("# Old", "- New", "# - New"),
    ])
    func replacesTheTitle(body: String, title: String, expected: String) {
        #expect(NoteTitle.replacingTitle(of: body, with: title) == expected)
    }
}
