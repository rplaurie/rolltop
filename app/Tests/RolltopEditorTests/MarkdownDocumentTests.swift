import AppKit
@testable import RolltopEditor
import Testing

/// Random numbers that are the same in each run.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Text that is mostly marks.
enum RandomText {
    static let pieces = [
        "a", "b", "word", "two words", " ", " ", "\n", "\n", ">\n", ">a\n", "*", "**", "_", "__", "`", "``", "[", "]", "(", ")", "<u>", "</u>", "\\", "!",
        "# ", "## ", "- ", "1. ", "2) ", "> ", ">", "---", "***", "~~~", "```", "```swift\n", "\n```\n", "**bold**", "*it*", "_it_",
        "[link](http://x.y/a_b)", "![img](u)", "`code`", "<u>under</u>", "***both***", "\\*", "👩‍👩‍👧", "é", "\r\n", "\t", "  - ", "#", "-", "1.", ".", "+ ",
    ]

    static func make(_ random: inout SeededRandom, pieces count: Int) -> String {
        (0..<count).map { _ in pieces.randomElement(using: &random)! }.joined()
    }
}

/// Checks random edits against a simple model: what is on screen is an array of characters, and
/// an edit replaces some of them. The source must be Markdown that shows exactly that.
@Suite struct RandomEdits {
    @Test(arguments: 0..<8) func keepTheText(part: Int) {
        for seed in part * 300..<(part + 1) * 300 {
            guard edits(seed: UInt64(seed)) else { return }
        }
    }

    private func styles(_ document: MarkdownDocument) -> [InlineStyle] {
        var styles: [InlineStyle] = []
        for row in document.rows.indices {
            styles += document.line(atRow: row).text.styles + Array(repeating: .plain, count: Int(document.rows[row].lineBreak))
        }
        return styles
    }

    /// Returns whether everything was right.
    private func edits(seed: UInt64) -> Bool {
        var random = SeededRandom(state: seed)
        let hasTitle = seed % 3 == 0
        let start = RandomText.make(&random, pieces: Int.random(in: 0...12, using: &random))
        let document = MarkdownDocument(hasTitle ? "# " + start : start, hasTitle: hasTitle)
        func isBreak(_ unit: unichar) -> Bool { unit == Char.lineFeed || unit == Char.carriageReturn }

        for _ in 0..<12 {
            let source = document.source.copy() as! NSString
            let old = Array(document.shownText.units.prefix(document.shownLength)), oldText = document.shownText
            /// The cursor can't be in the middle of a line break.
            func place(_ index: Int) -> Int { index > 0 && index < old.count && old[index - 1] == Char.carriageReturn && old[index] == Char.lineFeed ? index - 1 : index }
            let start = place(Int.random(in: 0...old.count, using: &random))
            let end = Bool.random(using: &random) ? start : max(start, place(min(old.count, start + Int.random(in: 0...8, using: &random))))
            let range = NSRange(start..<end)
            let typed = Int.random(in: 0..<4, using: &random) == 0 ? InlineStyle(.bold) : document.typedStyle(at: range, from: nil)
            let isRule = if case .rule = document.line(atRow: document.row(atShown: start).row).block.kind { true } else { false }

            var edit: DocumentEdit?, model: [unichar]?, name: String
            switch Int.random(in: 0..<16, using: &random) {
            case 0..<8:
                let text = Bool.random(using: &random) ? [] : Array(RandomText.pieces.randomElement(using: &random)!.utf16)
                name = "replace with \(text)"
                edit = document.edit(replacing: range, with: text, typed: typed)
                // Typing on a rule goes to a line of its own.
                if !isRule, !text.contains(where: isBreak) { model = old[..<start] + text + old[end...] }
            case 8:
                name = "newline"
                edit = document.editForNewline(replacing: range)
            case 9:
                name = "backspace"
                edit = document.editForBackspace(at: start)
                model = old
            case 10...13:
                let commands: [EditorCommand] = [.bold, .italic, .underline, .code, .heading(2), .heading(0), .quote, .bulletList, .numberedList]
                let command = commands.randomElement(using: &random)!
                name = "\(command)"
                if case .edit(let found) = document.result(of: command, in: range, typed: typed) { edit = found }
                model = old
            case 14:
                name = "indent"
                edit = document.editIndenting(isOut: Bool.random(using: &random), in: range)
                model = old
            default:
                let text = RandomText.make(&random, pieces: 4)
                name = "paste \(text.debugDescription)"
                edit = document.editPasting(text, over: range, typed: typed)
            }
            guard let edit else { continue }

            let removed = source.substring(with: edit.range) as NSString
            let change = document.apply(edit.range, edit.replacement)
            let now = Array(document.shownText.units.prefix(document.shownLength))
            var problems: [String] = []
            // The rows that were worked out from the edit are those of the whole text.
            let fresh = MarkdownDocument(document.source as String, hasTitle: hasTitle)
            if fresh.shownText != document.shownText || styles(fresh) != styles(document) { problems.append("other rows than in a new document") }
            if oldText.replacingCharacters(in: change.range, with: change.replacement as String) != document.shownText as String {
                problems.append("the change is not what changed on screen")
            }
            if let model, model != now { problems.append("other text") }
            // Pasting and new lines leave the text around them alone.
            if name.hasPrefix("paste"), !now.filter({ !isBreak($0) }).starts(with: old[..<start].filter { !isBreak($0) }) { problems.append("text before it changed") }
            if NSMaxRange(edit.selection) > document.shownLength { problems.append("selection past the end") }
            // The cursor is behind what was typed.
            let caret = NSMaxRange(edit.selection)
            if model != nil, name.hasPrefix("replace"), caret != start + now.count - old.count + range.length { problems.append("cursor at \(caret)") }
            if name == "newline", now.count > old.count - range.length, caret == 0 || !isBreak(now[caret - 1]) { problems.append("cursor at \(caret)") }
            if hasTitle, document.line(atRow: 0).block.kind != .heading(1) { problems.append("no title") }
            _ = document.apply(NSRange(location: edit.range.location, length: edit.replacement.length), removed)
            if document.source != source || document.shownText != oldText { problems.append("undo is different") }
            guard problems.isEmpty else {
                Issue.record("\(problems), seed \(seed): \(name) at \(range) in \((source as String).debugDescription)")
                return false
            }
            _ = document.apply(edit.range, edit.replacement)
        }
        return true
    }

    /// Each place on screen has one in the source, and the other way round.
    @Test func placesGoBothWays() {
        for seed in 0..<300 {
            var random = SeededRandom(state: UInt64(seed))
            let document = MarkdownDocument(RandomText.make(&random, pieces: 12))
            var last = -1
            for place in 0...document.shownLength {
                // The cursor can't be in the middle of a line break.
                if place > 0, document.shownText.character(at: place - 1) == Char.carriageReturn { continue }
                let source = document.sourcePlace(ofShown: place)
                #expect(source > last, "seed \(seed)")
                #expect(document.shownPlace(ofSource: source) == place, "seed \(seed)")
                last = source
            }
        }
    }
}

@Suite struct ShownTextTests {
    @Test(arguments: [
        ("", ""), ("a\r\n**b**\r\n", "a\r\nb\r\n"), ("## a **b", "a **b"), ("\\*a\\*", "*a*"), ("a\\\\b", "a\\b"),
        ("[a](b \"title\")", "a"), ("![alt](x.png)", "alt"), ("[](u)", "[](u)"), ("<u></u>", "<u></u>"), ("****", "\u{200B}"), ("```\na", "```\na"),
        ("```\n**a**\n\nb\n```\nc", "**a**\n\nb\nc"), ("| a | b |", "| a | b |"), ("~~a~~", "~~a~~"), ("> > a", "a"), ("-  a", " a"),
        ("<https://x.com>", "<https://x.com>"), ("- [ ] todo", "[ ] todo"), ("> a\n>\n> b", "a\n\nb"),
    ])
    func showsWithoutMarks(source: String, screen: String) {
        #expect(MarkdownDocument(source).shownText as String == screen)
        #expect(MarkdownDocument(source).source as String == source)
    }

    @Test func plainTextHasBulletsAndNumbers() {
        #expect(MarkdownText.plainText(of: "# T\n- **a**\n2. b\n> c") == "T\n• a\n2. b\nc")
    }

    @Test func attributedTextHasNoMarks() {
        let text = MarkdownText.attributedString(for: "# T\n- **a** [l](https://x.com)\n---\n```\nx\n```", style: .standard)
        #expect(text.string == "T\n•\ta l\n———\nx")
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == EditorStyle.standard.headingFont(level: 1))
        #expect(MarkdownText.attributedString(for: "", style: .standard).length == 0)
        #expect(MarkdownText.attributedString(for: "- ", style: .standard).string == "•\t")
    }
}
