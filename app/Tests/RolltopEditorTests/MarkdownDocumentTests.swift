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
        "~~", "~~", "~", "~~struck~~", "===", "=", "\n===\n", "\n---\n", "a\n===", "a\n---\n", "> a\n> ---\n", "> > ", "\n> ", "\n> > ", "> ```\n", "\n> ```\n",
        "> ```\n> x\n> ```\n", "> > ~~~\n>> x\n> > ~~~\n", "\n>\n",
    ]

    static func make(_ random: inout SeededRandom, pieces count: Int) -> String {
        (0..<count).map { _ in pieces.randomElement(using: &random)! }.joined()
    }
}

extension NSString {
    /// The user can't put the cursor in an emoji or a line break.
    func wholeCharacters(in range: NSRange) -> NSRange {
        func isInLineBreak(_ place: Int) -> Bool {
            place > 0 && place < length && character(at: place - 1) == Char.carriageReturn && character(at: place) == Char.lineFeed
        }
        var range = rangeOfComposedCharacterSequences(for: range)
        if isInLineBreak(range.location) { range = NSRange(range.location - 1..<NSMaxRange(range)) }
        if isInLineBreak(NSMaxRange(range)) { range.length += 1 }
        return range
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

    /// What each row is, apart from the numbers of a list, which can change for all of it.
    private func kinds(_ document: MarkdownDocument) -> [String] {
        document.rows.indices.map { row in
            let line = document.line(atRow: row)
            let kind = switch line.block.kind {
            case .code: "code"
            case .item: "item \(line.item?.isOrdered == true)"
            default: "\(line.block.kind)"
            }
            return "\(kind) \(line.block.quoteDepth)"
        }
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
            let oldKinds = kinds(document), rowsBefore = document.row(atShown: start).row, rowsAfter = oldKinds.count - 1 - document.row(atShown: end).row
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
                let commands: [EditorCommand] = [.bold, .italic, .underline, .strikethrough, .code, .heading(2), .heading(0), .quote, .bulletList, .numberedList]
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
            // The rows around it are still what they were. A quote takes all of a block of code.
            let newKinds = kinds(document)
            if name != "quote" || !oldKinds.contains(where: { $0.hasPrefix("code") }),
               newKinds.prefix(rowsBefore) != oldKinds.prefix(rowsBefore) || newKinds.suffix(rowsAfter) != oldKinds.suffix(rowsAfter) {
                problems.append("other rows changed from \(oldKinds) to \(newKinds)")
            }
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

    @Test func knowsWhatIsCode() {
        let document = MarkdownDocument("a `b c` d `e`\nplain\n```\nlet x\ny\n```\nf `g`")
        let text = document.shownText, all = NSRange(location: 0, length: document.shownLength)
        #expect(document.code(in: all).map { text.substring(with: $0) } == ["b c", "e", "let x\n", "y\n", "g"])
        #expect(document.code(in: NSRange(location: text.range(of: "plain").location, length: 2)).isEmpty)
    }

    /// What is copied shows what was selected.
    @Test func copiesShowTheSame() {
        for seed in 0..<1500 {
            var random = SeededRandom(state: UInt64(seed))
            let document = MarkdownDocument(RandomText.make(&random, pieces: 12))
            let text = document.shownText
            let start = Int.random(in: 0...document.shownLength, using: &random), end = Int.random(in: start...document.shownLength, using: &random)
            let range = start == end ? NSRange(location: start, length: 0) : text.wholeCharacters(in: NSRange(start..<end))
            let copy = MarkdownDocument(document.markdown(in: range))
            let shown = copy.shownText.substring(to: copy.shownLength)
            #expect(shown == text.substring(with: range), "seed \(seed): \(range) in \((document.source as String).debugDescription)")
        }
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
        ("```\n**a**\n\nb\n```\nc", "**a**\n\nb\nc"), ("| a | b |", "| a | b |"), ("~~a~~", "a"), ("> > a", "a"), ("-  a", " a"),
        ("<https://x.com>", "<https://x.com>"), ("- [ ] todo", "[ ] todo"), ("> a\n>\n> b", "a\n\nb"),
        ("~~~a~~~ ~b~", "~~~a~~~ ~b~"), ("**~~a~~**", "a"), ("a\n===\nb", "a\nb"), ("**a**\r\n---\r\nb", "a\r\nb"), ("a\n===", "a"),
        ("a\n\n---\nb", "a\n\n\nb"), ("===\na", "===\na"), ("a\n==", "a\n=="), ("- a\n---", "a\n\u{200B}"), ("# a\n===", "a\n==="), ("a\n---\n---", "a\n\u{200B}"),
        ("> a\n> ---", "a"), ("> a\n---", "a\n\u{200B}"), ("a\n> ===", "a\n==="),
        ("> ```\n> *x*\n>  y\n> ```\nb", "*x*\n y\nb"), ("> > ~~~js\n>> x\n> > ~~~", "x"), ("> ```\n> > x\n> ```", "> x"),
        // A line without the marks ends the quote, and so the code.
        ("> ```\n> x\nb\n> ```", "```\nx\nb\n```"), ("```\n> x\n```", "> x"), ("> ```\n> a", "```\na"), ("> ```\n> ```\nb", "\nb"),
    ])
    func showsWithoutMarks(source: String, screen: String) {
        #expect(MarkdownDocument(source).shownText as String == screen)
        #expect(MarkdownDocument(source).source as String == source)
    }

    private func kinds(_ source: String) -> [MarkdownDocument.Block.Kind] {
        let document = MarkdownDocument(source)
        return document.rows.indices.map { document.line(atRow: $0).block.kind }
    }

    @Test func underlinesMakeHeadings() {
        #expect(kinds("a\n===\nb\n---\nc") == [.heading(1), .heading(2), .paragraph])
        #expect(kinds("a\n\n---\nc") == [.paragraph, .paragraph, .rule, .paragraph])
        #expect(kinds("a\n***") == [.paragraph, .rule])
        #expect(kinds("a\n- - -") == [.paragraph, .rule])
        #expect(kinds("- a\n---") == [.item(marker: "•", indent: 0), .rule])
        #expect(kinds("---\n---") == [.rule, .rule])
        #expect(kinds("```\na\n```\n---") == [.code(isFirst: true, isLast: true), .rule])
        #expect(kinds("a\n   ===  ") == [.heading(1)])
        #expect(kinds("a\n    ===") == [.paragraph, .paragraph])
        #expect(kinds("a\n-- ") == [.paragraph, .paragraph])
        // A line that is too long to have formatting is no heading either.
        #expect(kinds(String(repeating: "a", count: 9000) + "\n---").last == .rule)
    }

    /// Applies an edit that replaces `text` on screen, and checks that only it changes there.
    private func replacing(_ text: String, with new: String, in source: String) -> String {
        let document = MarkdownDocument(source), old = document.shownText
        let range = old.range(of: text)
        guard let edit = document.edit(replacing: range, with: Array(new.utf16)) else { return "nothing" }
        _ = document.apply(edit.range, edit.replacement)
        #expect(document.shownText as String == old.replacingCharacters(in: range, with: new))
        return document.source as String
    }

    @Test func anEditedUnderlineBecomesAMark() {
        #expect(replacing("b", with: "x", in: "a\n\nb c\n===\nd\n---\ne") == "a\n\n# x c\nd\n---\ne")
        #expect(replacing("b", with: "x", in: "> b\n> ---\nc") == "> ## x\nc")
        // Rows around it keep theirs.
        #expect(replacing("e", with: "x", in: "a\n===\ne") == "a\n===\nx")
        #expect(replacing("z", with: "x", in: "z\na\n===\ne") == "x\na\n===\ne")
    }

    @Test func aRuleStaysOneBelowNewText() {
        #expect(replacing("b\n", with: "", in: "a\nb\n\n---") == "a\n\n---")
        #expect(replacing("a\n", with: "a", in: "a\n\n---") == "a\n***")
        #expect(replacing("a", with: "a\nb", in: "- a\n---") == "- a\nb\n***")
        #expect(replacing("\n", with: "", in: "x\n\n===") == "x\n\\===")
    }

    @Test func codeInAQuoteKeepsItsMarks() {
        #expect(replacing("x", with: "*y*", in: "> ```\n> x\n>z\n> ```") == "> ```\n> *y*\n>z\n> ```")
        #expect(replacing("x", with: "x\ny", in: "> > ```\n>> x\n> > ```\nb") == "> > ```\n>> x\n>> y\n> > ```\nb")
        // Longer fences for a line that is one.
        #expect(replacing("x", with: "```", in: "> ```\n> x\n> ```") == "> ````\n> ```\n> ````")
        #expect(replacing("```\nx", with: "x", in: "> ```\n> x\nb") == "> x\nb")
    }

    /// `>` without a space, and marks that go on in the code.
    @Test func quoteMarksOfCodeAreNotText() {
        let document = MarkdownDocument("> > ```\n>>a\n> >  b\n> > > c\n>\n> > ```")
        #expect(document.shownText as String == "```\na\n b\nc\n\n```")
        let whole = MarkdownDocument("> > ```\n>>a\n> >  b\n> > > c\n> >\n> > ```")
        #expect(whole.shownText as String == "a\n b\n> c\n\u{200B}")
        #expect(whole.rows.allSatisfy { $0.isCode && $0.quoteDepth == 2 })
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
