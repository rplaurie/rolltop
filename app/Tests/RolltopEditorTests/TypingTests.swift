import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// The real editor in a window that is never shown.
@MainActor
final class TypingEditor {
    var saved: String
    let controller = MarkdownEditorController()
    let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
    var view: MarkdownTextView { controller.textView! }

    /// Starts with the cursor at the end.
    init(_ text: String = "") {
        saved = text
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MarkdownEditor(text: Binding { self.saved } set: { self.saved = $0 }, controller: controller, takesFocus: true))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date())
        select(view.document.shownLength)
    }

    /// Runs `body` as one event, as in the app.
    func event(_ body: () -> Void) {
        body()
        RunLoop.main.run(until: Date())
    }

    /// Types, with Return for each line break.
    func type(_ text: String) {
        for character in text {
            event {
                if character == "\n" { view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
                else { view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
        }
    }

    func press(_ selector: Selector, times: Int = 1) {
        for _ in 0..<times { event { view.doCommand(by: selector) } }
    }

    func perform(_ command: EditorCommand) { event { view.perform(command) } }
    func select(_ location: Int, _ length: Int = 0) { view.setSelectedRange(NSRange(location: location, length: length)) }
    func select(_ text: String) { view.setSelectedRange((view.string as NSString).range(of: text)) }
    func undo() { event { view.undoManager?.undo() } }
    func redo() { event { view.undoManager?.redo() } }

    /// What is on screen, without the placeholder.
    var screen: String { view.document.text }
    var caret: Int { view.selectedRange().location }

    /// Whether the text view shows what its Markdown says, and looks like it.
    func check(_ comment: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(saved == view.markdown, "\(comment())", sourceLocation: sourceLocation)
        #expect(view.string == view.document.shownText as String, "\(comment())", sourceLocation: sourceLocation)
        #expect(NSMaxRange(view.selectedRange()) <= view.document.shownLength, "\(comment())", sourceLocation: sourceLocation)
        let fresh = MarkdownTextView(usingTextLayoutManager: true)
        fresh.configure(style: .standard)
        fresh.markdown = view.markdown
        let isSame = view.textStorage!.isEqual(to: fresh.textStorage!)
        #expect(isSame, "looks different: \(comment())", sourceLocation: sourceLocation)
    }
}

@MainActor
@Suite struct TypingTests {
    private let backspace = #selector(NSResponder.deleteBackward(_:))
    private let left = #selector(NSResponder.moveLeft(_:))
    private let right = #selector(NSResponder.moveRight(_:))

    @Test(arguments: [
        ("a **word** b", "a **word** b", "a word b"),
        ("a *word* b", "a *word* b", "a word b"),
        ("a _word_ b", "a _word_ b", "a word b"),
        ("a `co*de` b", "a `co*de` b", "a co*de b"),
        ("a <u>word</u> b", "a <u>word</u> b", "a word b"),
        ("see [docs](https://x.com) now", "see [docs](https://x.com) now", "see docs now"),
        ("# Head", "# Head", "Head"),
        ("### Head", "### Head", "Head"),
        ("- one\ntwo\n\nend", "- one\n- two\nend", "one\ntwo\nend"),
        ("1. one\ntwo", "1. one\n2. two", "one\ntwo"),
        ("> one\ntwo\n\nend", "> one\n> two\nend", "one\ntwo\nend"),
        ("> - one\ntwo", "> - one\n> - two", "one\ntwo"),
        ("---\nx", "---\nx", "\nx"),
        ("—-x", "---\nx", "\nx"),
        ("```\na *b* c\nd", "```\na *b* c\nd\n```", "a *b* c\nd"),
        ("***both***", "***both***", "both"),
        ("a ~~word~~ b", "a ~~word~~ b", "a word b"),
        ("**a ~~b~~** ~c~", "**a ~~b~~** ~c~", "a b ~c~"),
        ("~~~~", "\\~~~~", "~~~~"),
        ("a\n===\nb", "a\n\\===\nb", "a\n===\nb"),
        ("> ```\nx\ny", "> ```\n> x\n> y\n> ```", "x\ny"),
    ])
    func marksBecomeFormatting(typed: String, markdown: String, screen: String) {
        let editor = TypingEditor()
        editor.type(typed)
        #expect(editor.saved == markdown)
        #expect(editor.screen == screen)
        editor.check()
        // The steps go all the way back, and forward again.
        while editor.view.undoManager?.canUndo == true { editor.undo() }
        #expect(editor.saved.isEmpty)
        while editor.view.undoManager?.canRedo == true { editor.redo() }
        #expect(editor.saved == markdown)
        editor.check()
    }

    /// Nothing that is typed disappears before it's formatting, and what isn't stays as it is.
    @Test(arguments: [
        ("2 * 3 * 4", "2 * 3 * 4"), ("**not", "**not"), ("a_b_c", "a_b_c"), ("#tag", "#tag"), ("#", "#"), ("-", "-"), ("[x] y", "[x] y"),
        ("a ** b", "a ** b"), ("5 > 3", "5 > 3"), ("snake_case_", "snake_case_"), ("*a", "*a"), ("`a", "`a"), ("a\\b", "a\\b"),
        ("c:\\*", "c:\\*"), (">", ">"), (">:(", ">:("), (">>", ">>"),
    ])
    func literalTextShowsAsTyped(typed: String, screen: String) {
        let editor = TypingEditor()
        editor.type(typed)
        #expect(editor.screen == screen)
        #expect(MarkdownDocument(editor.saved).text == screen)
        editor.check()
    }

    @Test func undoBringsBackTheMarksAsText() {
        let editor = TypingEditor()
        editor.type("a **b**")
        #expect(editor.screen == "a b")
        editor.undo()
        #expect(editor.screen == "a **b**")
        editor.check()
        // They are text now, and stay so when something else is typed.
        editor.type(" c")
        #expect(editor.screen == "a **b** c")
        editor.check()

        let list = TypingEditor()
        list.type("- ")
        #expect(list.saved == "- " && list.screen == "")
        list.undo()
        #expect(list.screen == "- ")
        list.type("x")
        #expect(list.screen == "- x")
        list.check()
    }

    @Test func typingAtAnEdgeGoesOnWithWhereTheCursorCameFrom() {
        let editor = TypingEditor("a **bold** b")
        editor.select(8)
        editor.press(left, times: 2)
        #expect(editor.caret == 6)
        editor.type("x")
        #expect(editor.saved == "a **bold**x b")

        let inside = TypingEditor("a **bold** b")
        inside.select(5)
        inside.press(right)
        inside.type("x")
        #expect(inside.saved == "a **boldx** b")

        // Links and code don't grow at their ends.
        for source in ["[link](u)", "`link`"] {
            let end = TypingEditor(source)
            end.select(3)
            end.press(right)
            end.type("x")
            #expect(end.saved == source + "x")
        }
    }

    @Test func commandsWithoutASelectionAreForWhatIsTypedNext() {
        let editor = TypingEditor()
        editor.type("a ")
        editor.perform(.bold)
        #expect(editor.controller.formatting.isBold)
        editor.type("bc")
        editor.perform(.bold)
        editor.type(" d")
        #expect(editor.saved == "a **bc** d")
        editor.check()
    }

    @Test func theToolbarKnowsWhatIsOn() {
        let editor = TypingEditor("## One\n**b *i*** <u>u</u> `c` [l](u)\n> - q\n1. nn")
        func formatting(_ text: String) -> EditorFormatting {
            editor.select(text)
            return editor.controller.formatting
        }
        #expect(formatting("One").headingLevel == 2)
        #expect(formatting("b").isBold && !formatting("b").isItalic)
        #expect(formatting("i").isBold && formatting("i").isItalic)
        #expect(formatting("u").isUnderlined)
        #expect(formatting("c").isCode)
        #expect(formatting("l").isLink)
        #expect(formatting("q").isQuote && formatting("q").isBulletList)
        #expect(formatting("nn").isNumberedList)
        #expect(formatting(" c") == EditorFormatting())
    }

    // MARK: Deleting

    @Test func backspaceTakesTheFormattingOffFirst() {
        for (source, plain) in [("- item", "item"), ("## item", "item"), ("> item", "item"), ("7. item", "item")] {
            let editor = TypingEditor("a\n" + source)
            editor.select(2)
            editor.press(backspace)
            #expect(editor.saved == "a\n" + plain)
            #expect(editor.caret == 2)
            editor.press(backspace)
            #expect(editor.saved == "a" + plain)
            editor.undo()
            editor.undo()
            #expect(editor.saved == "a\n" + source)
            editor.check()
        }
    }

    @Test func deletingNeverLeavesHalfAMark() {
        let source = "a **bold** and [li*n*k](https://x.com) `c` b"
        let length = TypingEditor(source).view.document.shownLength
        for start in 0..<length {
            for end in start + 1...length {
                let document = MarkdownDocument(source)
                let text = document.text as NSString
                let range = NSRange(start..<end)
                let edit = document.edit(replacing: range, with: [])!
                _ = document.apply(edit.range, edit.replacement)
                #expect(document.text == text.replacingCharacters(in: range, with: ""))
            }
        }
        let editor = TypingEditor("**bold** b")
        editor.select(4)
        editor.press(backspace, times: 4)
        #expect(editor.saved == " b")
        editor.check()
    }

    @Test func doubleClickingSelectsTheWordOnly() {
        let editor = TypingEditor("a **bold** b")
        let word = editor.view.selectionRange(forProposedRange: NSRange(location: 3, length: 0), granularity: .selectByWord)
        #expect(word == NSRange(location: 2, length: 4))
        editor.select(word.location, word.length)
        editor.type("x")
        #expect(editor.saved == "a **x** b")
    }

    // MARK: The end of the text

    @Test func anEmptyItemAtTheEndHasItsBullet() throws {
        let editor = TypingEditor()
        editor.type("- a\n")
        #expect(editor.saved == "- a\n- ")
        // Something has to be there for TextKit to draw it, but the cursor can't get behind it.
        #expect(editor.view.textStorage?.length == 3)
        #expect(editor.view.textStorage?.attribute(.rowDecoration, at: 2, effectiveRange: nil) != nil)
        editor.press(#selector(NSResponder.moveToEndOfDocument(_:)))
        editor.press(right)
        #expect(editor.caret == 2)
        editor.press(#selector(NSResponder.selectAll(_:)))
        #expect(editor.view.selectedRange() == NSRange(location: 0, length: 2))
        editor.select(2)
        editor.type("b")
        #expect(editor.view.string == "a\nb")
        editor.press(backspace)
        editor.check()
        editor.type("\n")
        #expect(editor.saved == "- a\n")
        #expect(editor.view.string == "a\n")
    }

    @Test func typingOnARuleGoesBelowIt() {
        let editor = TypingEditor("a\n\n---")
        editor.type("x")
        #expect(editor.saved == "a\n\n---\nx")
        editor.check()
        let none = NSRange(location: NSNotFound, length: 0)
        let composed = TypingEditor("---\nb")
        composed.select(0)
        composed.event { composed.view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
        composed.event { composed.view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
        composed.event { composed.view.insertText("日", replacementRange: none) }
        #expect(composed.saved == "---\n日\nb")
        composed.check()
    }

    // MARK: Input methods, spelling and find

    @Test func composingInFormattedText() {
        let none = NSRange(location: NSNotFound, length: 0)
        for (source, place, expected) in [("**ab** c", 1, "**a日本b** c"), ("- ", 0, "- 日本"), ("`ab`", 1, "`a日本b`"), ("[ab](u)", 1, "[a日本b](u)")] {
            let editor = TypingEditor(source)
            editor.select(place)
            for marked in ["n", "に", "にほ", "にほん"] {
                editor.event {
                    editor.view.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: none)
                }
                #expect(editor.view.markedRange() == NSRange(location: place, length: marked.utf16.count))
            }
            editor.event { editor.view.insertText("日本", replacementRange: none) }
            #expect(editor.saved == expected)
            editor.check(expected)
            editor.undo()
            #expect(editor.saved == source)
            editor.check(source)
        }
    }

    /// Dead keys and the accent menu: marks that a mark needs are only text while composing.
    @Test func composedMarksFormatToo() {
        let none = NSRange(location: NSNotFound, length: 0)
        let editor = TypingEditor()
        editor.type("`a")
        editor.event { editor.view.setMarkedText("`", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
        editor.event { editor.view.insertText("`", replacementRange: none) }
        #expect(editor.saved == "`a`" && editor.screen == "a")
        editor.check()
    }

    @Test func correctionsKeepTheFormatting() {
        let editor = TypingEditor("a **teh** b")
        // As the spelling checker does it.
        let range = NSRange(location: 2, length: 3)
        editor.event {
            guard editor.view.shouldChangeText(in: range, replacementString: "the") else { return }
            editor.view.textStorage?.replaceCharacters(in: range, with: "the")
            editor.view.didChangeText()
        }
        #expect(editor.saved == "a **the** b")
        editor.check()
        editor.undo()
        #expect(editor.saved == "a **teh** b")
    }

    // MARK: Pasteboard

    private func copy(_ editor: TypingEditor) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        #expect(editor.view.writeSelection(to: pasteboard, types: editor.view.writablePasteboardTypes))
        return pasteboard
    }

    @Test func copiesMarkdownAndFormattedText() throws {
        let editor = TypingEditor("a **bold** [l](https://x.com)\n- item\n`c`")
        editor.select(0, editor.view.document.shownLength)
        let pasteboard = copy(editor)
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.string(forType: .string) == editor.saved)
        let rtf = try #require(pasteboard.data(forType: .rtf))
        let text = try #require(NSAttributedString(rtf: rtf, documentAttributes: nil))
        #expect(text.string == "a bold l\n•\titem\nc")
        let bold = try #require(text.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        #expect(bold.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(text.attribute(.link, at: 7, effectiveRange: nil) as? URL == URL(string: "https://x.com"))
        // The theme's colours aren't for other apps.
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) == nil)

        // Back in as it was.
        let other = TypingEditor()
        #expect(other.view.preferredPasteboardType(from: pasteboard.types ?? [], restrictedToTypesFrom: nil) == .markdown)
        #expect(other.view.readSelection(from: pasteboard))
        #expect(other.saved == editor.saved)
        other.check()
    }

    @Test func copyingAPartHasWholeMarks() {
        let editor = TypingEditor("# Head **bold** x\n- item")
        editor.select("bol")
        let pasteboard = copy(editor)
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.string(forType: .string) == "**bol**")
    }

    @Test func pastingMarkdownFormats() {
        let editor = TypingEditor("x")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("\n## Two\n- **a**\n- b", forType: .string)
        editor.event { _ = editor.view.readSelection(from: pasteboard, type: .string) }
        #expect(editor.saved == "x\n## Two\n- **a**\n- b")
        #expect(editor.screen == "x\nTwo\na\nb")
        editor.check()
        editor.undo()
        #expect(editor.saved == "x")
    }

    // MARK: Links

    @Test func linksCanBeSetAndRemoved() {
        let editor = TypingEditor("see docs now")
        editor.select("docs")
        editor.event { editor.view.setLink("https://x.com", at: editor.view.selectedRange()) }
        #expect(editor.saved == "see [docs](https://x.com) now")
        editor.check()
        editor.event { editor.view.setLink(nil, at: NSRange(location: 6, length: 0)) }
        #expect(editor.saved == "see docs now")
        editor.undo()
        editor.undo()
        #expect(editor.saved == "see docs now" && editor.view.undoManager?.canUndo == false)
    }

    @Test func theLinkPanelHasTheAddressAndClosesWithTheText() throws {
        let editor = TypingEditor("see [docs](https://x.com) now")
        editor.select(5)
        editor.view.perform(.link)
        let panel = try #require(editor.view.linkPanel)
        #expect(panel.address == "https://x.com")
        #expect(editor.saved == "see [docs](https://x.com) now")
        panel.finish(with: "https://y.com")
        #expect(editor.saved == "see [docs](https://y.com) now")
        #expect(editor.view.linkPanel == nil)
        // Another text takes it away.
        editor.view.perform(.link)
        editor.view.markdown = "other"
        #expect(editor.view.linkPanel == nil)
        // Code can't have a link.
        editor.view.markdown = "```\na\n```"
        editor.view.perform(.link)
        #expect(editor.view.linkPanel == nil)
    }

    /// A letter can have a link that says something else than where it goes.
    @Test func theAddressShowsUnderThePointer() throws {
        let words = String(repeating: "some words ", count: 30)
        let editor = TypingEditor("# Title\n\(words)[https://good.com or not, on two lines or so, as it is this long](https://bad.com/x) end\n[no](file:///etc)")
        editor.view.layoutSubtreeIfNeeded()
        editor.view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        let hover = try #require(editor.view.linkHover)
        func move(to text: String) throws -> String? {
            let range = (editor.view.string as NSString).range(of: text)
            let onScreen = editor.view.firstRect(forCharacterRange: range, actualRange: nil)
            let place = editor.window.convertPoint(fromScreen: NSPoint(x: onScreen.midX, y: onScreen.midY))
            let event = try #require(NSEvent.mouseEvent(
                with: .mouseMoved, location: place, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            ))
            editor.view.mouseMoved(with: event)
            return hover.text
        }
        #expect(try move(to: "good") == "https://bad.com/x\n⌘-click to open")
        #expect(try move(to: "this long") == "https://bad.com/x\n⌘-click to open")
        #expect(try move(to: "end") == nil)
        #expect(try move(to: "no") != nil)
        #expect(LinkHover.description(of: "file:///etc").contains("can’t be opened"))
        #expect(LinkHover.description(of: "https://x.com/" + String(repeating: "a", count: 10_000)).count < 500)
        _ = try move(to: "good")
        editor.type("x")
        #expect(hover.text == nil)
    }

    /// None of the marks that don't show may hide where a link goes.
    @Test(arguments: [
        "~~[good.com](https://bad.com)~~", "[~~good.com~~](https://bad.com)", "[good.com](https://bad.com)\n===", "> [good.com](https://bad.com)\n> ---",
        "a\n\n**~~[good.com](https://bad.com)~~**", "> > ~~<u>[good.com](https://bad.com)</u>~~",
    ])
    func everyLinkHasItsAddress(source: String) {
        let editor = TypingEditor(source)
        let place = (editor.view.string as NSString).range(of: "good").location
        #expect(editor.view.textStorage?.attribute(.markdownLinkDestination, at: place, effectiveRange: nil) as? String == "https://bad.com")
        #expect(editor.view.document.link(at: NSRange(location: place + 1, length: 0))?.destination == "https://bad.com")
    }

    /// In code, a link is text, so its address shows.
    @Test func linksInQuotedCodeShowWhole() {
        #expect(TypingEditor("> ```\n> [good.com](https://bad.com)\n> ```").screen == "[good.com](https://bad.com)")
    }

    // MARK: VoiceOver

    @Test func voiceOverHearsTheTextAndItsBullets() throws {
        let editor = TypingEditor("**a**\n- item")
        let range = NSRange(location: 0, length: 6)
        #expect(editor.view.accessibilityString(for: range) == "a\nitem")
        let text = try #require(editor.view.accessibilityAttributedString(for: range))
        #expect((text.attribute(.accessibilityListItemPrefix, at: 3, effectiveRange: nil) as? NSAttributedString)?.string == "•")
        #expect(text.attribute(.accessibilityListItemPrefix, at: 0, effectiveRange: nil) == nil)
    }

    // MARK: Random edits

    /// Whatever the user does, the screen shows what the Markdown says, and undo goes all the
    /// way back.
    @Test(arguments: 1...24) func randomUse(seed: UInt64) {
        var random = SeededRandom(state: seed)
        let start = RandomText.make(&random, pieces: 8)
        let editor = TypingEditor(start)
        let none = NSRange(location: NSNotFound, length: 0)
        var log: [String] = []
        for _ in 0..<40 {
            let length = editor.view.document.shownLength
            if Int.random(in: 0..<3, using: &random) == 0 {
                let location = Int.random(in: 0...length, using: &random)
                let selected = NSRange(location: location, length: Bool.random(using: &random) ? 0 : min(length - location, Int.random(in: 0...6, using: &random)))
                editor.view.setSelectedRange((editor.view.string as NSString).wholeCharacters(in: selected))
            }
            let before = editor.saved
            switch Int.random(in: 0..<12, using: &random) {
            case 0...4:
                let text = ["*", "**", "`", "_", "a", " ", "\n", "- ", "# ", "> ", "word ", "~", "~~", "[a](b)", "\\", "1. "].randomElement(using: &random)!
                log.append("type \(text.debugDescription)")
                editor.type(text)
            case 5, 6:
                log.append("backspace")
                editor.press(backspace)
            case 7:
                let command = [EditorCommand.bold, .italic, .underline, .strikethrough, .code, .quote, .bulletList, .numberedList, .heading(2)].randomElement(using: &random)!
                log.append("\(command)")
                editor.perform(command)
            case 8:
                let text = RandomText.make(&random, pieces: 4)
                log.append("paste \(text.debugDescription)")
                editor.event { editor.view.apply(TextEdit(range: editor.view.selectedRange(), replacement: "x", selection: NSRange(location: editor.caret + 1, length: 0))) }
            case 9:
                log.append("compose")
                editor.event { editor.view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
                editor.event { editor.view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: none) }
                editor.event { editor.view.insertText("日", replacementRange: none) }
            case 10:
                log.append("undo")
                editor.undo()
            default:
                log.append("move")
                editor.press([left, right, #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveWordRightAndModifySelection(_:))].randomElement(using: &random)!)
            }
            let isRight = editor.view.string == editor.view.document.shownText as String && editor.saved == editor.view.markdown
            editor.check("from \(before.debugDescription) by \(log.last!), seed \(seed)")
            if !isRight { return }
        }
        var steps = 0
        while editor.view.undoManager?.canUndo == true, steps < 500 {
            editor.undo()
            steps += 1
        }
        #expect(editor.saved == start)
        editor.check("undone, seed \(seed)")
    }
}
