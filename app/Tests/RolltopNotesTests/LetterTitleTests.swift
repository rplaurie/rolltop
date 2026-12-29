import Foundation
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@Suite struct LetterTitleTests {
    @Test(arguments: [
        ("", ""),
        (" \n\t\n", ""),
        ("# Hello\n\nBen", "Hello"),
        ("\n\n### **Dear** *Ben*\nText", "Dear Ben"),
        ("Hello\n===\nText", "Hello"),
        ("**Hello**\r\n---", "Hello"),
        (#"# 2 \* 3"#, "2 * 3"),
        // The first line is only a title if it is a heading.
        ("Hello\n\nBen", ""),
        ("Hello\n# Ben", ""),
        ("Hello\n\n===", ""),
        ("#Hello", ""),
        ("- Hello", ""),
        ("> # Hello", ""),
        ("> Hello\n===", ""),
        ("---\n# Hello", ""),
        ("```\n# Hello\n```", ""),
        ("# \n\nBen", ""),
        ("#", ""),
    ])
    func onlyAHeadingAtTheStartIsATitle(body: String, title: String) {
        #expect(LetterTitle.title(of: body) == title)
        // A note always takes its first line.
        if !title.isEmpty { #expect(NoteTitle.title(of: body) == title) }
    }

    @Test(arguments: [
        ("", ""),
        ("# \n\n", ""),
        ("Dear **Ben**,\n\nhow *are* `you`?", "Dear Ben, how are you?"),
        ("# \n\n- One\n- [Two](https://example.com)\n1. Three", "One Two Three"),
        ("> Hello\r\n> Ben\n\n---\n\n## Bye", "Hello Ben Bye"),
        ("```swift\nlet a = 1\n```\nText", "let a = 1 Text"),
        // Its end is further down than what the vault hands over.
        ("```swift\nlet a = 1", "let a = 1"),
        (#"2 \* 3 & 2 * 3"#, "2 * 3 & 2 * 3"),
    ])
    func aPreviewHasNoMarks(start: String, preview: String) {
        #expect(LetterTitle.preview(of: start) == preview)
    }

    /// The lists and the question before deleting use it.
    @Test func aLetterIsNamedByItsTitleOrItsStart() {
        let bodies = [("Hello", "# Hello\n\nBen"), ("", "Dear **Ben**,\n\nhi"), ("", " \n")]
        #expect(bodies.map { MailboxModel.Row.letter(letter($0, body: $1).entry).shownTitle } == ["Hello", "Dear Ben, hi", "Letter without a title"])
        #expect(bodies.map { MailboxModel.Row.waiting(waitingLetter($0, body: $1)).shownTitle } == ["Hello", "Dear Ben, hi", "Letter without a title"])
    }

    @Test func aPreviewIsShort() {
        #expect(LetterTitle.preview(of: String(repeating: "word\n", count: 5000)).count == NoteTitle.maxLength)
        let stacked = "a" + String(repeating: "\u{301}", count: 30_000)
        #expect(LetterTitle.preview(of: stacked).utf8.count <= NoteTitle.maxLength * 8)
    }

    /// Anyone can send many letters, and the vault makes the previews of all of them when it
    /// opens. The core hands over 32 KB at most. The limit is far above what a debug build takes.
    @Test(arguments: [
        "The **quick** fox. ", "x* ", "*x ", "*a_ ", "[](", "[a](b)", "<u>", "\\*", "`` ` ", " ", "a", "> ", "- ", "\u{301}", "السلام ", "a\n",
        "```\n", "> ```\n", "a\n===\n",
    ])
    func aHostilePreviewIsQuick(unit: String) {
        for length in [7900, 32 * 1024] {
            let start = String(repeating: unit, count: length / unit.utf8.count)
            let time = ContinuousClock().measure { _ = LetterTitle.preview(of: start) }
            #expect(time < .milliseconds(500), "\(length) bytes of \(unit.debugDescription)")
        }
    }

    @Test(arguments: ["The **quick** fox. ", "x* ", "[](", " ", "\n", "a", "=", "\u{301}"])
    func theTitleOfAVeryLongLetterIsQuick(unit: String) {
        for start in ["", "# "] {
            let body = start + String(repeating: unit, count: (1 << 20) / unit.utf8.count)
            #expect(ContinuousClock().measure { _ = LetterTitle.title(of: body) } < .seconds(1), "\(start)\(unit.debugDescription)")
        }
    }
}
