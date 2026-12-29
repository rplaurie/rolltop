import AppKit
@testable import RolltopEditor
@testable import RolltopTestSupport
import Testing

/// The editor, copies and printed pages each give every part of a line its look. These check all
/// three against the style of each character by itself.
@MainActor
@Suite struct InlineRunTests {
    /// How a character looks, in a form that is the same in all three.
    private struct Look: Equatable, CustomStringConvertible {
        var font: NSFont?
        var color: CGColor?
        var background: CGColor?
        var underline: Int?
        var underlineColor: CGColor?
        var strikethrough: Int?
        var link: String?

        init(_ attributes: [NSAttributedString.Key: Any]) {
            font = attributes[.font] as? NSFont
            color = (attributes[.foregroundColor] as? NSColor)?.cgColor
            background = (attributes[.backgroundColor] as? NSColor)?.cgColor
            underline = attributes[.underlineStyle] as? Int
            underlineColor = (attributes[.underlineColor] as? NSColor)?.cgColor
            strikethrough = attributes[.strikethroughStyle] as? Int
            link = attributes[.markdownLinkDestination] as? String
        }

        var description: String {
            var names = ""
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            if traits.contains(.bold) { names += "b" }
            if traits.contains(.italic) { names += "i" }
            if background != nil { names += "c" }
            if underline != nil, underlineColor == nil { names += "u" }
            if strikethrough != nil { names += "s" }
            if color == EditorStyle.standard.linkColor.cgColor { names += "l" }
            return names
        }
    }

    /// A text as one of the three shows it, a look for each UTF-16 unit.
    private struct Shown {
        var text: NSString
        var looks: [Look]

        init(_ text: NSAttributedString, _ look: ([NSAttributedString.Key: Any]) -> Look) {
            self.text = text.string as NSString
            looks = []
            looks.reserveCapacity(text.length)
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                looks += Array(repeating: look(attributes), count: range.length)
            }
        }

        /// The text, with a part in bold as `[b|part]`.
        var described: String {
            var result = "", index = 0
            while index < text.length {
                let name = looks[index].description
                let end = looks[index...].firstIndex { $0.description != name } ?? text.length
                let part = text.substring(with: NSRange(index..<end))
                result += name.isEmpty ? part : "[\(name)|\(part)]"
                index = end
            }
            return result
        }
    }

    private static let style = EditorStyle.standard

    private func edited(_ markdown: String) -> (text: NSAttributedString, shown: Shown) {
        let view = MarkdownTextView(usingTextLayoutManager: true)
        view.configure(style: Self.style)
        view.markdown = markdown
        let text = view.textStorage!
        return (text, Shown(text) { Look($0) })
    }

    private func copied(_ markdown: String) -> (text: NSAttributedString, shown: Shown) {
        let text = MarkdownText.attributedString(for: markdown, style: Self.style)
        return (text, Shown(text) {
            var look = Look($0)
            look.link = ($0[.link] as? URL)?.absoluteString
            return look
        })
    }

    private func printed(_ markdown: String) -> [(row: PrintRow, shown: Shown)] {
        PrintRow.rows(of: markdown, hasTitle: false, style: Self.style).map { row in
            (row, Shown(row.text) {
                var look = Look($0)
                look.color = $0[.printedColor].map { $0 as! CGColor }
                look.background = $0[.printedBackground].map { $0 as! CGColor }
                look.underlineColor = $0[.underlineColor].map { $0 as! CGColor }
                return look
            })
        }
    }

    // MARK: Written out

    @Test(arguments: [
        ("a **b** c", "a [b|b] c"), ("**b**", "[b|b]"), ("plain", "plain"), ("", ""),
        // Next to each other, with nothing between them.
        ("**a***b*", "[b|a][i|b]"), ("**a**`b`~~c~~<u>d</u>", "[b|a][c|b][s|c][u|d]"), ("*a*[b](https://x.com)c", "[i|a][l|b]c"),
        // In each other.
        ("a **b *c* d** e", "a [b|b ][bi|c][b| d] e"), ("<u>a **b** ~~c~~</u>", "[u|a ][bu|b][u| ][us|c]"),
        ("**[a *b*](https://x.com)** c", "[bl|a ][bil|b] c"), ("[a `b`](https://x.com)", "[l|a ][cl|b]"),
        ("**👩‍👩‍👧**👍*é🇩🇪*", "[b|👩‍👩‍👧]👍[i|é🇩🇪]"), ("**שלום** עולם *a*", "[b|שלום] עולם [i|a]"),
        ("\n**a**\n\n*b*\n\n", "\n[b|a]\n\n[i|b]\n\n"), ("a\\*b **c**", "a*b [b|c]"), ("```\n**a**\n```\n**b**", "**a**\n[b|b]"),
    ])
    func eachPartHasItsLook(markdown: String, expected: String) {
        #expect(edited(markdown).shown.described == expected)
        #expect(copied(markdown).shown.described == expected)
        // No row is printed for the end of the last line.
        #expect(printed(markdown).map(\.shown.described).joined(separator: "\n") == (expected.hasSuffix("\n") ? String(expected.dropLast()) : expected))
    }

    @Test func linksNextToEachOtherKeepTheirAddresses() {
        let markdown = "[a](https://a.com)[b](https://b.com)**[c](https://b.com)**[d](https://d.com) [e](javascript:x)"
        let addresses = ["https://a.com", "https://b.com", "https://b.com", "https://d.com", nil]
        #expect(edited(markdown).shown.looks.map(\.link) == addresses + ["javascript:x"])
        #expect(copied(markdown).shown.looks.map(\.link) == addresses + [nil])
        #expect(printed(markdown)[0].shown.looks.allSatisfy { $0.link == nil })
        #expect(printed(markdown)[0].shown.described == "[l|ab][bl|c][l|d] [l|e]")
    }

    @Test func theLastEmptyRowHasNoPlaceholder() {
        for (markdown, before, copy) in [("**a**\n- ", "[b|a]\n", "[b|a]\n•\t"), ("- ", "", "•\t")] {
            #expect(edited(markdown).shown.described == before + String(utf16CodeUnits: [MarkdownDocument.placeholder], count: 1))
            #expect(copied(markdown).shown.described == copy)
            #expect(printed(markdown).last?.shown.text == "")
        }
    }

    // MARK: Each character

    private func check(_ markdown: String, _ name: String, _ location: SourceLocation = #_sourceLocation) {
        let document = MarkdownDocument(markdown), text = document.shownText
        let (editor, inEditor) = edited(markdown), (copy, inCopy) = copied(markdown), rows = printed(markdown)
        let looks = Looks(Self.style)
        var copyStart = 0, row = 0
        var problems: [String] = []
        document.forEachRow(in: NSRange(location: 0, length: text.length)) { range, block, line in
            defer { row += 1 }
            guard problems.isEmpty else { return }
            let rowLook = looks.look(of: block), plain = Look(rowLook.attributes)
            var known: [InlineStyle: Look] = [:]
            func look(at index: Int) -> Look {
                guard let line, index < line.count, line.styles[index] != .plain else { return plain }
                let style = line.styles[index]
                if let look = known[style] { return look }
                let look = Look(looks.look(of: style, in: line, on: rowLook) as! [NSAttributedString.Key: Any])
                known[style] = look
                return look
            }
            func isSame(_ paragraph: NSAttributedString, _ start: Int, _ end: Int) -> Bool {
                guard start < end else { return true }
                var same = NSRange()
                let whole = NSRange(start..<end)
                return paragraph.attribute(.paragraphStyle, at: start, longestEffectiveRange: &same, in: whole) != nil && same == whole
            }

            for index in 0..<range.length where inEditor.looks[range.location + index] != look(at: index) {
                return problems.append("editor, row \(row), unit \(index)")
            }
            if !isSame(editor, range.location, NSMaxRange(range)) { problems.append("editor, paragraph of row \(row)") }

            let length = min(NSMaxRange(range), document.shownLength) - range.location
            let prefix = switch block.kind {
            case .item(let marker, _): marker + "\t"
            case .rule: "———"
            default: ""
            }
            let start = copyStart + prefix.utf16.count, end = start + length
            guard end <= copy.length, inCopy.text.substring(with: NSRange(copyStart..<end)) == prefix + text.substring(with: NSRange(location: range.location, length: length))
            else { return problems.append("copy, text of row \(row)") }
            if !inCopy.looks[copyStart..<start].allSatisfy({ $0 == plain }) { problems.append("copy, start of row \(row)") }
            for index in 0..<length {
                var expected = look(at: index)
                expected.link = expected.link.flatMap { LinkPolicy.openableURL(for: $0)?.absoluteString }
                if inCopy.looks[start + index] != expected { return problems.append("copy, row \(row), unit \(index)") }
            }
            if !isSame(copy, copyStart, end) { problems.append("copy, paragraph of row \(row)") }
            copyStart = end

            let (print, inPrint) = rows[row]
            guard length - inPrint.text.length <= 2, text.substring(with: NSRange(location: range.location, length: inPrint.text.length)) == inPrint.text as String
            else { return problems.append("print, text of row \(row)") }
            for index in 0..<inPrint.text.length {
                var expected = look(at: index)
                expected.link = nil
                if inPrint.looks[index] != expected { return problems.append("print, row \(row), unit \(index)") }
            }
            let direction = print.text.length == 0 ? nil : print.text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            if !isSame(print.text, 0, print.text.length) || (direction.map { ($0.baseWritingDirection == .rightToLeft) != print.isRightToLeft } ?? false) {
                problems.append("print, paragraph of row \(row)")
            }
        }
        if copyStart != copy.length || row != rows.count { problems.append("not as many rows") }

        // What isn't checked for spelling.
        var isCode = [Bool](repeating: false, count: text.length), end = 0
        for range in document.code(in: NSRange(location: 0, length: text.length)) {
            if range.location < end || range.length == 0 { problems.append("code at \(range)") }
            end = NSMaxRange(range)
            for index in range.location..<end { isCode[index] = true }
        }
        document.forEachRow(in: NSRange(location: 0, length: text.length)) { range, block, line in
            for index in 0..<range.length {
                var expected = line.map { index < $0.count && $0.styles[index][.code] } ?? false
                if case .code = block.kind { expected = true }
                if isCode[range.location + index] != expected { return problems.append("code at \(range.location + index)") }
            }
        }
        if let problem = problems.first { Issue.record("\(problem): \(name)", sourceLocation: location) }
    }

    @Test func randomText() {
        for seed in 0..<400 {
            var random = SeededRandom(state: UInt64(seed))
            let text = RandomText.make(&random, pieces: 14)
            check(text, "seed \(seed), \(text.debugDescription)")
        }
    }

    /// Also a line that is just short enough to have marks, and one of a megabyte, which shows them.
    @Test(arguments: HostileTextTests.names) func longLines(name: String) {
        let line = HostileText.line(name, length: 1000)
        check(line + "\n- " + line + "\n\n" + line, name)
        if ["prose", "families"].contains(name) {
            check(HostileText.line(name, length: MarkdownParser.longestStyledLine), "the limit, \(name)")
            check("**a**\n" + HostileText.line(name, length: 1 << 20) + "\n*b*", "1 MB, \(name)")
        }
    }

    /// A new look every few letters, in many lines. The performance tests have a megabyte.
    @Test func manyParts() {
        let text = String(repeating: HostileText.line("nested marks", length: 7900) + "\n", count: 16)
        let time = processorTime {
            _ = MarkdownText.attributedString(for: text, style: Self.style, purpose: .pasteboard)
            _ = PrintRow.rows(of: text, hasTitle: false, style: Self.style)
        }
        #expect(time < .seconds(5))
    }

    // MARK: What stays

    @Test func typingChangesOnlyItsOwnRow() throws {
        let view = MarkdownTextView(usingTextLayoutManager: true)
        view.configure(style: Self.style)
        view.markdown = "**a** b\n**c** d\n**e** f"
        let storage = try #require(view.textStorage)
        let mark = NSAttributedString.Key("RolltopTest")
        for place in [0, 4, 8] { storage.addAttribute(mark, value: true, range: NSRange(location: place, length: 1)) }
        view.insertText("x", replacementRange: NSRange(location: 7, length: 0))
        #expect(storage.string == "a b\nc dx\ne f")
        #expect([0, 4, 9].map { storage.attribute(mark, at: $0, effectiveRange: nil) != nil } == [true, false, true])
        #expect(Shown(storage) { Look($0) }.described == "[b|a] b\n[b|c] dx\n[b|e] f")
    }

    @Test func otherAppsGetNoColours() throws {
        let view = MarkdownTextView(usingTextLayoutManager: true)
        view.configure(style: Self.style)
        view.markdown = "**a***b* `c` [d](https://x.com)\n- ~~é👍~~"
        view.setSelectedRange(NSRange(location: 0, length: view.document.shownLength))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.rtf], owner: nil)
        #expect(view.writeSelection(to: pasteboard, type: .rtf))
        let rtf = try #require(pasteboard.data(forType: .rtf))
        let text = try #require(NSAttributedString(rtf: rtf, documentAttributes: nil))
        #expect(RichTextMarkdownConverter.markdown(from: text).contains("**a***b*"))
        let own = MarkdownText.attributedString(for: view.markdown, style: Self.style, purpose: .pasteboard)
        #expect(text.string == own.string)
        own.enumerateAttributes(in: NSRange(location: 0, length: own.length)) { attributes, _, _ in
            for key in [NSAttributedString.Key.foregroundColor, .backgroundColor, .underlineColor, .rowDecoration, .markdownLinkDestination] {
                #expect(attributes[key] == nil)
            }
        }
        let link = (own.string as NSString).range(of: "d")
        #expect(own.attribute(.link, at: link.location, effectiveRange: nil) as? URL == URL(string: "https://x.com"))
        let struck = (own.string as NSString).range(of: "é👍")
        var range = NSRange()
        #expect(own.attribute(.strikethroughStyle, at: struck.location, effectiveRange: &range) != nil && range == struck)
    }
}
