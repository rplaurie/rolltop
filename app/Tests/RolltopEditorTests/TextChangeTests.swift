import Foundation
@testable import RolltopEditor
@testable import RolltopTestSupport
import Testing

@Suite struct TextChangeTests {
    /// Where the selection, marked with brackets, goes when `old` becomes `new`.
    private func moved(_ old: String, to new: String) throws -> String {
        let marked = old as NSString
        let start = marked.range(of: "[").location, end = marked.range(of: "]").location - 1
        let plain = old.filter { $0 != "[" && $0 != "]" }
        let edit = try #require(TextChange(from: plain, to: new).edit(keeping: NSRange(location: start, length: end - start)))
        #expect(edit.applied(to: plain).isIdentical(to: new))
        let result = NSMutableString(string: new)
        result.insert("]", at: NSMaxRange(edit.selection))
        result.insert("[", at: edit.selection.location)
        return result as String
    }

    @Test(arguments: [
        // Changes before, after and on both sides of the cursor.
        ("one\ntw[]o\nthree", "zero\none\ntwo\nthree", "zero\none\ntw[]o\nthree"),
        ("one\ntw[]o\nthree", "one\ntwo\n3\nfour", "one\ntw[]o\n3\nfour"),
        ("one\ntw[]o\nthree", "1\n1b\ntwo\n3", "1\n1b\ntw[]o\n3"),
        // In the same line.
        ("one two[] three", "one 2 two three", "one 2 two[] three"),
        ("a [selected] word", "a longer selected word", "a longer [selected] word"),
        // At the start of a line, and at the end of the text.
        ("one\n[]two", "one\nnew\ntwo", "one\nnew\n[]two"),
        ("one[]", "one\ntwo", "one[]\ntwo"),
        ("on[e]", "one\ntwo", "on[e]\ntwo"),
        // The text it was in is gone.
        ("one\ntw[]o\nthree", "one\nthree", "one\n[]three"),
        ("all [of] it", "", "[]"),
    ])
    func theSelectionStaysWithItsText(old: String, new: String, expected: String) throws {
        #expect(try moved(old, to: new) == expected)
    }

    @Test func theSameTextIsNoChange() {
        #expect(TextChange(from: "one\ntwo", to: "one\ntwo").edit(keeping: NSRange(location: 1, length: 0)) == nil)
        // These are equal as Swift strings.
        #expect(TextChange(from: "caf\u{E9}", to: "cafe\u{301}").edit(keeping: NSRange(location: 0, length: 0)) != nil)
    }

    @Test func randomChangesGiveTheNewText() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["a", "b", "\n", "\n", "😀", "😃", "e\u{301}", "\r\n", " "]
        func text() -> [String] { (0..<Int.random(in: 0...30, using: &random)).map { _ in pieces.randomElement(using: &random)! } }
        for _ in 0..<3000 {
            var changed = text()
            let old = changed.joined()
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                let place = Int.random(in: 0...changed.count, using: &random)
                changed.replaceSubrange(place..<Int.random(in: place...changed.count, using: &random), with: text().prefix(3))
            }
            let new = changed.joined()
            let length = (old as NSString).length
            let start = Int.random(in: 0...length, using: &random)
            let selection = NSRange(location: start, length: Int.random(in: 0...(length - start), using: &random))
            guard let edit = TextChange(from: old, to: new).edit(keeping: selection) else {
                #expect(old.isIdentical(to: new))
                continue
            }
            #expect(edit.applied(to: old).isIdentical(to: new), "\(old.debugDescription) → \(new.debugDescription)")
            #expect(NSMaxRange(edit.selection) <= (new as NSString).length)
        }
    }

    /// A long note where every line has changed.
    @Test func aLongTextIsQuick() {
        let old = (0..<30_000).map { "line \($0)" }.joined(separator: "\n")
        let new = (0..<30_000).map { "Line \($0)" }.joined(separator: "\n")
        let time = processorTime { _ = TextChange(from: old, to: new).edit(keeping: NSRange(location: 9, length: 0)) }
        #expect(time < .seconds(1))
    }
}
