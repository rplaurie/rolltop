import AppKit
@testable import RolltopEditor
@testable import RolltopTestSupport
import Testing

/// Anyone can send a letter of a megabyte, so no text may take long, whatever is in it.
///
/// The times are for any Mac and a debug build, and far above what it really takes. What
/// matters is that they grow with the length and not with its square. They are times of the
/// processor, because other builds can keep a Mac so busy that the clock shows several times more.
enum HostileText {
    /// Units that fill a line, some of them after a start of their own.
    static let patterns: [(name: String, start: String, unit: String, end: String)] = [
        ("prose", "", "The quick **brown** fox [jumps](https://example.com) over. ", ""),
        ("closers", "", "x* ", ""), ("openers", "", "*x ", ""), ("mixed marks", "", "*a_ ", ""),
        ("threes", "", "a**b*c*** ", ""), ("italics", "", "*b* ", ""), ("struck", "", "~~b~~ ", ""), ("struck openers", "", "~~b ", ""), ("struck closers", "", "b~~ ", ""),
        ("struck and italic", "", "~~a *b", ""), ("only tildes", "", "~", ""), ("pairs of tildes", "", "~~ ", ""), ("equals signs", "", "=", ""), ("hyphens", "", "-", ""), ("only marks", "", "*", ""),
        ("open brackets, then links", "[", "[a](b)", ""), ("open links", "", "[](", ""), ("open links with text", "", "[](\(String(repeating: "x", count: 100))", ""),
        ("open links in marks", "", "[*a](b", ""), ("open titles", "", "[](a (", ""), ("titles with one end", "", "[](a (", ") x"),
        ("open quotes", "", "[](a \"", ""), ("angle brackets", "", "[](<", ""), ("tags", "", "<u>", ""), ("less than", "", "<", ""),
        ("escapes", "", "\\*", ""), ("backticks", "", "`` ` ", ""), ("emoji codes", "", ":ab", ""), ("lists", "", "- ", ""), ("quotes", "", "> ", ""),
        ("tables", "", "| a ", ""), ("code", "", "`a` ", ""), ("ever more backticks", "", "", ""), ("images", "", "![a](b) ", ""), ("nested marks", "", "**a *b* `c` ", ""), ("spaces", "", " ", "- x"), ("tabs", "", "\t", ""), ("one word", "", "a", ""),
        ("Arabic", "", "السلام عليكم ", ""), ("directions", "", "a \u{202E}b\u{202C} ", ""), ("accents", "e", "\u{301}", ""),
        ("accents of two units", "e", "\u{1D167}", ""), ("joined letters", "", "क\u{94D}", ""), ("flags", "", "🇩", ""), ("families", "", "👩‍👩‍👧", ""),
    ]

    /// The pattern in one line of `length` UTF-16 units, or a little less.
    static func line(_ name: String, length: Int) -> String {
        let pattern = patterns.first { $0.name == name }!
        func fill(_ unit: String, _ length: Int) -> String { String(repeating: unit, count: max(0, length) / unit.utf16.count) }
        if name == "ever more backticks" {
            // No two runs have the same length, so each of them looks for its end in vain.
            var line = "", count = 1
            while line.utf16.count + count < length {
                line += String(repeating: "`", count: count) + " "
                count += 1
            }
            return line
        }
        if name == "open brackets, then links" { return fill(pattern.start, length / 2) + fill(pattern.unit, length / 2) }
        return pattern.start + fill(pattern.unit, length - pattern.start.utf16.count - pattern.end.utf16.count) + pattern.end
    }

    /// Fails as soon as `work` takes longer than `limit` for a megabyte would allow. Starts
    /// small, so that a time that grows with the square fails after seconds and doesn't hang.
    static func check(_ name: String, limit: Duration, _ work: (String) -> Void) {
        for length in [1 << 13, 1 << 15, 1 << 17, 1 << 20] {
            let text = line(name, length: length)
            let time = processorTime { work(text) }
            let allowed = .seconds(2) + limit * (Double(length) / Double(1 << 20))
            guard time < allowed else {
                Issue.record("\(name): \(length) units took \(time), and \(allowed) is allowed")
                return
            }
        }
    }
}

@Suite(.serialized) struct HostileTextTests {
    static let names = HostileText.patterns.map(\.name)

    /// Also without the limit on a line's length, as formatting commands parse it.
    @Test(arguments: names) func parsing(name: String) {
        HostileText.check(name, limit: .seconds(3)) { text in
            _ = MarkdownParser.parse(text as NSString, in: NSRange(location: 0, length: text.utf16.count), limit: .max)
        }
    }

    @MainActor @Test(arguments: names) func showingAndTyping(name: String) {
        HostileText.check(name, limit: .seconds(3)) { text in
            let editor = LongLineEditor(text)
            editor.show()
            editor.view.setSelectedRange(NSRange(location: 1, length: 0))
            editor.view.insertText("x", replacementRange: editor.view.selectedRange())
            editor.show()
        }
    }

    /// Many short lines that each could be the start of something.
    @MainActor @Test(arguments: ["```\n", "~~~\nx\n~~~\n", "> ", "> > a\n", "---\n", "- a\n", "1. a\n", "# \n", "\n", "```\n~~~\n", "===\n", "a\n===\n", "a\n---\n", "> ```js\n", "> ```\n", "> ```\n> x\n> ```\n", "> ~~~\n> > ```\n",
        "> ```\n> > ```\n> > > ```\n"])
    func manyRows(rows: String) {
        for length in [1 << 13, 1 << 16, 1 << 20] {
            let text = String(repeating: rows, count: length / rows.utf16.count)
            let time = processorTime {
                let editor = LongLineEditor(text)
                editor.show()
                for _ in 0..<2 {
                    editor.view.insertText("x", replacementRange: NSRange(location: editor.view.document.shownLength / 2, length: 0))
                    editor.view.insertNewline(nil)
                    editor.view.deleteBackward(nil)
                }
                editor.show()
            }
            guard time < .seconds(2 + 8 * Double(length) / Double(1 << 20)) else {
                Issue.record("\(length) units of \(rows.debugDescription) took \(time)")
                return
            }
        }
    }

    /// Many lines that just aren't long lines.
    @MainActor @Test(arguments: names) func manyLines(name: String) {
        let line = HostileText.line(name, length: 7900) + "\n"
        let editor = LongLineEditor("")
        for (count, limit) in [(3, 2.0), (130, 10)] {
            let time = processorTime {
                editor.view.markdown = String(repeating: line, count: count)
                editor.show()
            }
            guard time < .seconds(limit) else {
                Issue.record("\(name): \(count) lines took \(time)")
                return
            }
        }
    }
}

/// The real text view in a window that is never shown.
@MainActor
final class LongLineEditor {
    let view = MarkdownTextView(usingTextLayoutManager: true)
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
    private let undo = Undo()

    @MainActor private final class Undo: NSObject, NSTextViewDelegate {
        let manager = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { manager }
    }

    /// With `plain`, TextKit's own class has the text, which lays out long lines whole.
    init(_ text: String, plain: Bool = false) {
        window.isReleasedWhenClosed = false
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = scrollView
        view.configure(style: .standard)
        if plain {
            view.textLayoutManager?.replace(NSTextContentStorage())
            view.textStorage?.delegate = view.styler
        }
        view.delegate = undo
        view.frame = scrollView.bounds
        scrollView.documentView = view
        view.markdown = text
    }

    func show() {
        view.layoutSubtreeIfNeeded()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
    }

    /// How far down the text is laid out, without laying out more, and what TextKit takes for visible.
    var shown: (bottom: CGFloat, range: NSRange?) {
        guard let layout = view.textLayoutManager else { return (0, nil) }
        var bottom: CGFloat = 0
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location) { fragment in
            guard fragment.state == .layoutAvailable else { return false }
            bottom = fragment.layoutFragmentFrame.maxY
            return true
        }
        let start = layout.documentRange.location
        let range = layout.textViewportLayoutController.viewportRange.map {
            NSRange(layout.offset(from: start, to: $0.location)..<layout.offset(from: start, to: $0.endLocation))
        }
        return (bottom, range)
    }

    /// The ranges and heights that all of the text is laid out in.
    var layout: [String] {
        guard let layout = view.textLayoutManager else { return [] }
        layout.ensureLayout(for: layout.documentRange)
        var found: [String] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            let start = layout.offset(from: layout.documentRange.location, to: fragment.rangeInElement.location)
            let length = layout.offset(from: fragment.rangeInElement.location, to: fragment.rangeInElement.endLocation)
            found.append("\(start)+\(length) at \(fragment.layoutFragmentFrame.minY.rounded()), \(fragment.textLineFragments.count) lines")
            return true
        }
        return found
    }
}

@MainActor
@Suite struct LongLineTests {
    private static let limit = MarkdownParser.longestStyledLine
    private func prose(_ length: Int) -> String { HostileText.line("prose", length: length) }

    private func pieces(_ text: String) -> [NSRange] {
        LongLineContentStorage.pieceRanges(of: NSRange(location: 0, length: text.utf16.count), in: text as NSString)
    }

    @Test func aLineUpToTheLimitIsStyled() {
        let mark = "**b** "
        let filler = String(repeating: "a", count: Self.limit - mark.utf16.count)
        #expect(MarkdownParser.parse(mark + filler)[0].inlines.count == 1)
        #expect(MarkdownParser.parse(mark + filler + "a")[0].inlines.isEmpty)
        // It stays a heading or an item, and the lines around it have their styles.
        let lines = MarkdownParser.parse("**a**\n# \(filler + mark)\n- \(filler + mark)\n**a**")
        #expect(lines.map(\.inlines.count) == [1, 0, 0, 1])
        #expect(lines[1].heading?.level == 1)
        #expect(lines[2].listItem != nil)
    }

    @Test func aLongLineKeepsItsText() {
        let text = "# Title\n\n" + prose(100_000) + "\n\n**end**"
        let editor = LongLineEditor(text)
        editor.show()
        #expect(editor.view.nativeText == text)
        #expect(editor.view.textStorage?.attribute(.markdownLinkDestination, at: 45, effectiveRange: nil) == nil)
        // The title's mark doesn't show, so in the Markdown this is two further on.
        editor.view.insertText("x", replacementRange: NSRange(location: 50_000, length: 0))
        #expect(editor.view.nativeText == (text as NSString).replacingCharacters(in: NSRange(location: 50_002, length: 0), with: "x"))
        editor.view.undoManager?.undo()
        #expect(editor.view.nativeText == text)
    }

    @Test func normalLinesAreLaidOutWhole() {
        let editor = LongLineEditor("# Title\n\n" + prose(Self.limit - 100) + "\nend")
        #expect(editor.layout.count == 4)
        editor.view.markdown = "# Title\n\n" + prose(Self.limit + 100) + "\nend"
        #expect(editor.layout.count > 6)
    }

    @Test(arguments: HostileTextTests.names) func piecesHaveAllCharactersWhole(name: String) {
        let text = HostileText.line(name, length: 30_000)
        let pieces = pieces(text)
        #expect(pieces.count > 14)
        var end = 0
        for piece in pieces {
            #expect(piece.location == end && piece.length > 0 && piece.length <= LongLineContentStorage.pieceLength + 1)
            if end > 0 { #expect(!UTF16.isTrailSurrogate((text as NSString).character(at: end))) }
            end = NSMaxRange(piece)
        }
        #expect(end == text.utf16.count)
        if name == "families" {
            #expect(pieces.allSatisfy { (text as NSString).rangeOfComposedCharacterSequence(at: $0.location).location == $0.location })
        }
    }

    /// Normal text in other scripts can have many marks too.
    @Test(arguments: [
        "ที่นี่มีน้ำใสและปลาอยู่ในน้ำด้วยนะครับผมชอบที่นี่มากที่สุด", "हिन्दी में लिखा हुआ एक साधारण वाक्य ", "Tiếng Việt viết bằng dấu ".decomposedStringWithCanonicalMapping,
        "漢字仮名交じり文", "🎉 party 👩‍👩‍👧 ", "שָׁלוֹם עֲלֵיכֶם ",
    ])
    func otherScriptsAreNormal(sentence: String) {
        let text = String(repeating: sentence, count: 6000 / sentence.utf16.count)
        #expect(LongLineEditor(text).layout.count == 1)
    }

    /// TextKit stops after the first paragraph if something copies the block that it goes
    /// through them with. See `ReplacingContentStorage`.
    @Test func allVisibleTextIsLaidOut() {
        let lines = (1...200).map { "Line \($0)" }.joined(separator: "\n")
        let editor = LongLineEditor(lines), plain = LongLineEditor(lines, plain: true)
        editor.show()
        plain.show()
        #expect(editor.shown.bottom >= editor.view.visibleRect.maxY)
        #expect(editor.shown.bottom == plain.shown.bottom)
        #expect(editor.shown.range != nil && editor.shown.range == plain.shown.range)
    }

    /// Also around a long line, and from further down.
    @Test func allVisibleTextIsLaidOutAroundALongLine() throws {
        let text = "one\ntwo\n" + prose(20_000) + "\n" + (1...200).map { "Line \($0)" }.joined(separator: "\n")
        let editor = LongLineEditor(text), view = editor.view
        editor.show()
        #expect(editor.shown.bottom >= view.visibleRect.maxY)
        #expect(try #require(editor.shown.range).location == 0)
        for word in ["Line 1\n", "Line 100\n"] {
            let place = (text as NSString).range(of: word)
            view.scrollRangeToVisible(place)
            editor.show()
            let range = try #require(editor.shown.range)
            #expect(NSLocationInRange(place.location, range))
            let first = try #require(view.lineFrame(at: range.location)), last = try #require(view.lineFrame(at: NSMaxRange(range) - 1))
            #expect(first.minY <= view.visibleRect.minY && last.maxY >= view.visibleRect.maxY)
        }
    }

    /// The arrow keys go through every character, also from one piece to the next.
    @Test func theCursorGoesAcrossPieces() throws {
        let text = prose(20_000)
        let editor = LongLineEditor(text), view = editor.view
        _ = editor.layout
        for cut in pieces(text).dropFirst().map(\.location) {
            view.setSelectedRange(NSRange(location: cut - 2, length: 0))
            for expected in cut - 1...cut + 2 {
                view.moveRight(nil)
                #expect(view.selectedRange().location == expected)
            }
            for expected in (cut - 2...cut + 1).reversed() {
                view.moveLeft(nil)
                #expect(view.selectedRange().location == expected)
            }
            // Down and up again, from the line before the cut to the one after.
            let line = try #require(view.lineFrame(at: cut - 5)), next = try #require(view.lineFrame(at: cut + 5))
            #expect(next.minY > line.minY && next.minY - line.minY < line.height * 1.5)
            view.setSelectedRange(NSRange(location: cut + 5, length: 0))
            view.moveUp(nil)
            #expect((cut - 100..<cut).contains(view.selectedRange().location))
            view.moveDown(nil)
            #expect((cut..<cut + 100).contains(view.selectedRange().location))
        }
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.moveToEndOfDocument(nil)
        #expect(view.selectedRange().location == text.utf16.count)
        view.moveToBeginningOfDocumentAndModifySelection(nil)
        #expect(view.selectedRange().length == text.utf16.count)
    }

    /// As the find bar does with what it found.
    @Test func aPlaceDeepInTheLineCanBeShown() throws {
        let text = prose(500_000) + "needle " + prose(500_000)
        let editor = LongLineEditor(text), view = editor.view
        editor.show()
        let found = (text as NSString).range(of: "needle")
        view.setSelectedRange(found)
        view.scrollRangeToVisible(found)
        editor.show()
        let line = try #require(view.lineFrame(at: found.location))
        #expect(view.visibleRect.minY > 1000)
        #expect(view.visibleRect.intersects(line))
        #expect(view.selectedRange() == found)
    }

    @Test func deletingAcrossACut() throws {
        let text = prose(20_000)
        let cut = pieces(text)[3].location
        let view = LongLineEditor(text).view
        view.setSelectedRange(NSRange(location: cut, length: 0))
        view.deleteBackward(nil)
        #expect(view.nativeText == (text as NSString).replacingCharacters(in: NSRange(location: cut - 1, length: 1), with: ""))
        view.insertText("abc", replacementRange: NSRange(location: cut - 500, length: 1000))
        #expect(view.nativeText.utf16.count == text.utf16.count - 998)
    }

    /// After any edits, the text is laid out as if it had always been like that.
    @Test(arguments: 1...6) func layoutFollowsEdits(seed: Int) {
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
        func random(_ limit: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state >> 33) % limit
        }
        let editor = LongLineEditor("one\n" + prose(9000) + "\ntwo\n" + prose(12_000) + "\n**three**\n")
        let view = editor.view
        for step in 0..<25 {
            let length = view.textStorage!.length
            let location = random(length + 1)
            let edits = ["x", "\n", " long words ", "", "", prose(3000), prose(9000), "👩‍👩‍👧", "a\nb\nc"]
            let removed = min(length - location, [0, 1, 5, 3000][random(4)])
            view.insertText(edits[random(edits.count)], replacementRange: NSRange(location: location, length: removed))
            if step % 3 == 0 { editor.show() }
            if step % 7 == 0 { view.undoManager?.undo() }
            if step % 5 == 0 { #expect(editor.layout == LongLineEditor(view.nativeText).layout, "after step \(step)") }
        }
        #expect(editor.layout == LongLineEditor(view.nativeText).layout)
    }

    @Test func aLongItemKeepsItsIndent() throws {
        let text = "- " + prose(10_000) + "\nend"
        let editor = LongLineEditor(text)
        _ = editor.layout
        let layout = try #require(editor.view.textLayoutManager)
        var lefts: Set<CGFloat> = [], gaps: Set<CGFloat> = []
        var bottom: CGFloat?
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location) { fragment in
            guard fragment.textLineFragments.count > 1 else { return true }
            let left = fragment.layoutFragmentFrame.minX
            for line in fragment.textLineFragments.dropFirst() { lefts.insert(left + line.typographicBounds.minX) }
            if let bottom {
                lefts.insert(left + fragment.textLineFragments[0].typographicBounds.minX)
                gaps.insert((fragment.layoutFragmentFrame.minY - bottom).rounded())
            }
            bottom = fragment.layoutFragmentFrame.maxY
            return true
        }
        #expect(lefts.count == 1, "\(lefts)")
        #expect(gaps == [0])
    }

    @Test func commandsStillKnowTheMarks() {
        let text = prose(10_000)
        let range = (text as NSString).range(of: "fox", range: NSRange(location: 9000, length: 500))
        let document = MarkdownDocument(text)
        guard case .edit(let bold) = document.result(of: .bold, in: range) else { Issue.record("not bold"); return }
        _ = document.apply(bold.range, bold.replacement)
        #expect(document.source.contains("**brown** **fox** [jumps]"))
        guard case .edit(let again) = document.result(of: .bold, in: bold.selection) else { Issue.record("not off"); return }
        _ = document.apply(again.range, again.replacement)
        #expect(document.source as String == text)
    }
}
