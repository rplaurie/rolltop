import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// An editor in a window that is open, because nothing is checked in others.
@MainActor
private final class OpenEditor {
    /// The view can outlive this object for a moment.
    private final class Saved {
        var text: String
        init(_ text: String) { self.text = text }
    }

    private let savedText: Saved
    var saved: String { savedText.text }
    let window: KeyWindow
    private let controller: MarkdownEditorController
    var view: MarkdownTextView { controller.textView! }

    init(_ text: String, _ spelling: Spelling) async throws {
        let saved = Saved(text)
        savedText = saved
        let controller = MarkdownEditorController()
        self.controller = controller
        window = try await KeyWindow.open(Color.clear, width: 700, height: 500)
        let binding = Binding { saved.text } set: { saved.text = $0 }
        window.contentView = NSHostingView(
            rootView: MarkdownEditor(text: binding, controller: controller, takesFocus: true).environment(\.spelling, spelling)
        )
        try await window.settle()
    }

    deinit { MainActor.assumeIsolated { window.close() } }
}

/// With the checker of the Mac that runs the tests. It must never learn a word from them.
@MainActor
@Suite(.serialized) struct SpellingTests {
    private static let text = "Some words are wrnog here, and the others are right.\n`wrnog` and Zorblax again\n```\nlet wrnog = 1\n```"

    /// The words that are marked, in order.
    private func marked(_ editor: OpenEditor) -> [String] {
        editor.view.spellingChecks.marks.words.map { (editor.view.string as NSString).substring(with: $0) }
    }

    /// Waits for the checker, which is another program.
    private func expect(_ words: [String], in editor: OpenEditor, _ location: SourceLocation = #_sourceLocation) async throws {
        let limit = Date(timeIntervalSinceNow: 5)
        while marked(editor) != words, Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
        #expect(marked(editor) == words, sourceLocation: location)
    }

    /// What a right click on the first `word` shows: AppKit selects the word and makes a menu,
    /// and the editor adapts that. AppKit's part doesn't work in a debug build, where TextKit
    /// stops at the first paragraph with any subclass of `NSTextContentStorage` in Swift.
    private func menu(on word: String, in editor: OpenEditor) -> NSMenu {
        editor.view.setSelectedRange((editor.view.string as NSString).range(of: word))
        let menu = NSMenu()
        func add(_ title: String, _ action: String) { menu.addItem(withTitle: title, action: Selector((action)), keyEquivalent: "") }
        if editor.view.spellingChecks.marks.words.contains(editor.view.selectedRange()) {
            add("AppKit’s guess", "_changeSpellingFromMenu:")
            menu.addItem(.separator())
            add("Ignore Spelling", "_ignoreSpellingFromMenu:")
            add("Learn Spelling", "_learnSpellingFromMenu:")
            menu.addItem(.separator())
        }
        add("Cut", "cut:")
        let spelling = NSMenu()
        spelling.addItem(withTitle: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)), keyEquivalent: "")
        spelling.addItem(
            withTitle: "Check Spelling While Typing", action: #selector(NSTextView.toggleContinuousSpellChecking(_:)), keyEquivalent: ""
        )
        menu.addItem(withTitle: "Spelling and Grammar", action: nil, keyEquivalent: "").submenu = spelling
        editor.view.adaptSpellingItems(in: menu)
        return menu
    }

    private func actions(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { [$0.action.map(NSStringFromSelector)].compactMap(\.self) + ($0.submenu.map(actions) ?? []) }
    }

    @Test func marksMisspelledWordsButNotCodeOrLearnedOnes() async throws {
        let editor = try await OpenEditor(Self.text, Spelling(isOn: true))
        try await expect(["wrnog", "Zorblax"], in: editor)
        editor.view.spellingChecks.spelling.learnedWords = ["Zorblax"]
        try await expect(["wrnog"], in: editor)
        editor.view.spellingChecks.spelling.learnedWords = []
        try await expect(["wrnog", "Zorblax"], in: editor)
        // AppKit's own checking would open a panel at a marked word.
        #expect(!editor.view.isContinuousSpellCheckingEnabled)
        // It only marks them.
        #expect(editor.saved == Self.text)
    }

    @Test func turnsOffAndOnInAnOpenNote() async throws {
        let editor = try await OpenEditor(Self.text, Spelling(isOn: true))
        try await expect(["wrnog", "Zorblax"], in: editor)
        editor.view.spellingChecks.spelling.isOn = false
        #expect(marked(editor).isEmpty)
        editor.view.spellingChecks.spelling.isOn = true
        try await expect(["wrnog", "Zorblax"], in: editor)
        // Nobody can correct what can't be edited, such as someone else's letter.
        editor.view.isEditable = false
        #expect(marked(editor).isEmpty)
    }

    @Test func skipsEmojiShortcodesButNotOtherTextWithColons() async throws {
        let editor = try await OpenEditor("A :thubsup: and :grimbatl_face: code, but note: wrnog: and mispeled: too", Spelling(isOn: true))
        try await expect(["wrnog", "mispeled"], in: editor)
    }

    // MARK: Letting go

    /// Gives the checker something to hold for the note, and returns a function that says whether it still does.
    private func hold(_ editor: OpenEditor) -> () -> Bool {
        // Not the learned words: it keeps these only until the tag is closed.
        let checker = NSSpellChecker.shared, tag = editor.view.spellCheckerDocumentTag
        checker.setIgnoredWords(["wrnog"], inSpellDocumentWithTag: tag)
        return { checker.ignoredWords(inSpellDocumentWithTag: tag)?.isEmpty == false }
    }

    @Test func letsGoOfANoteThatCloses() async throws {
        let editor = try await OpenEditor(Self.text, Spelling(isOn: true))
        try await expect(["wrnog", "Zorblax"], in: editor)
        let view = editor.view, canvas = try #require(view.enclosingScrollView?.superview), parent = try #require(canvas.superview)
        var isHeld = hold(editor)
        #expect(isHeld())
        canvas.removeFromSuperview()
        #expect(!isHeld())
        // Back in a window, it's checked again.
        view.spellingChecks.spelling.learnedWords = ["Zorblax"]
        parent.addSubview(canvas)
        try await expect(["wrnog"], in: editor)

        // Another note in the same editor, checking turned off, and a text that can't be edited.
        isHeld = hold(editor)
        #expect(isHeld())
        view.markdown = "Another note"
        #expect(!isHeld())
        isHeld = hold(editor)
        #expect(isHeld())
        view.spellingChecks.spelling.isOn = false
        #expect(!isHeld())
        view.spellingChecks.spelling.isOn = true
        isHeld = hold(editor)
        #expect(isHeld())
        view.isEditable = false
        #expect(!isHeld())
    }

    @Test func letsGoWhenTheEditorIsGone() async throws {
        let checker = NSSpellChecker.shared
        var checks: SpellingChecks? = SpellingChecks(textView: MarkdownTextView(usingTextLayoutManager: true), marks: SpellingMarks())
        let tag = try #require(checks?.documentTag)
        checker.setIgnoredWords(["wrnog"], inSpellDocumentWithTag: tag)
        #expect(checker.ignoredWords(inSpellDocumentWithTag: tag) == ["wrnog"])
        checks = nil
        await mainQueue()
        #expect(checker.ignoredWords(inSpellDocumentWithTag: tag)?.isEmpty != false)
    }

    /// Waits for what is in the main queue now.
    private func mainQueue() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func dropsAnAnswerThatComesAfterTheNoteHasClosed() async throws {
        let editor = try await OpenEditor(Self.text, Spelling(isOn: true))
        try await expect(["wrnog", "Zorblax"], in: editor)
        let view = editor.view, canvas = try #require(view.enclosingScrollView?.superview)
        var asked: [(tag: Int, answer: @Sendable ([NSTextCheckingResult]) -> Void)] = []
        view.spellingChecks.ask = { asked.append(($1, $2)) }
        let word = NSTextCheckingResult.spellCheckingResult(range: NSRange(location: 0, length: 4))
        func ask() async throws {
            let count = asked.count
            view.spellingChecks.viewDidScroll()
            let limit = Date(timeIntervalSinceNow: 5)
            while asked.count == count, Date() < limit { try await Task.sleep(for: .milliseconds(10)) }
            try #require(asked.count > count)
        }

        // An answer in time counts.
        try await ask()
        asked.last?.answer([word])
        await mainQueue()
        #expect(marked(editor) == ["Some"])

        try await ask()
        let last = try #require(asked.last)
        canvas.removeFromSuperview()
        // The checker comes to the question only now, and holds something for it again.
        NSSpellChecker.shared.setIgnoredWords(["wrnog"], inSpellDocumentWithTag: last.tag)
        last.answer([])
        await mainQueue()
        #expect(marked(editor) == ["Some"])
        #expect(NSSpellChecker.shared.ignoredWords(inSpellDocumentWithTag: last.tag)?.isEmpty != false)
    }

    // MARK: AppKit's settings

    @Test func correctsByItselfOnlyIfCheckingIsOnAndTheUserWantsIt() async throws {
        let editor = try await OpenEditor("Some words", Spelling(isOn: true))
        let view = editor.view, correction = NSTextCheckingResult.CheckingType.correction.rawValue
        let others = [view.isAutomaticTextReplacementEnabled, view.isAutomaticQuoteSubstitutionEnabled, view.isAutomaticDashSubstitutionEnabled]
        // What macOS is set to, on the Mac that runs the tests.
        #expect(view.isAutomaticSpellingCorrectionEnabled == NSSpellChecker.isAutomaticSpellingCorrectionEnabled)
        for wanted in [true, false] {
            // Only for this view.
            view.isAutomaticSpellingCorrectionEnabled = wanted
            #expect(view.isAutomaticSpellingCorrectionEnabled == wanted)
            view.spellingChecks.spelling.isOn = false
            #expect(!view.isAutomaticSpellingCorrectionEnabled)
            // This is what AppKit goes by.
            #expect(view.enabledTextCheckingTypes & correction == 0)
            #expect(others == [
                view.isAutomaticTextReplacementEnabled, view.isAutomaticQuoteSubstitutionEnabled, view.isAutomaticDashSubstitutionEnabled,
            ])
            view.spellingChecks.spelling.isOn = true
            #expect(view.isAutomaticSpellingCorrectionEnabled == wanted)
            #expect((view.enabledTextCheckingTypes & correction != 0) == wanted)
        }
    }

    // MARK: Marks and corrections

    @Test func checksNothingUnlessItIsOn() async throws {
        let editor = try await OpenEditor(Self.text, Spelling())
        editor.view.insertText(" wrnog ", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .seconds(1.5))
        #expect(marked(editor).isEmpty)
    }

    @Test func marksWhatIsTypedOnceTheWordIsDone() async throws {
        let editor = try await OpenEditor("Some words are right. ", Spelling(isOn: true))
        func type(_ text: String) {
            for character in text {
                editor.view.insertText(String(character), replacementRange: NSRange(location: editor.view.string.utf16.count, length: 0))
            }
        }
        editor.view.setSelectedRange(NSRange(location: editor.view.string.utf16.count, length: 0))
        type("This is mispeled and wrno")
        try await expect(["mispeled"], in: editor)
        // The cursor leaves the word.
        editor.view.setSelectedRange(NSRange(location: 0, length: 0))
        try await expect(["mispeled", "wrno"], in: editor)
        type("g. ")
        try await expect(["mispeled", "wrnog"], in: editor)
        // Nothing corrects the text by itself.
        #expect(editor.saved == "Some words are right. This is mispeled and wrnog. ")
    }

    @Test func checksTheTextThatScrollsIntoView() async throws {
        let editor = try await OpenEditor("The frist line.\n" + String(repeating: "A line that is right.\n", count: 400) + "The mispeled line.", Spelling(isOn: true))
        try await expect(["frist"], in: editor)
        editor.view.scrollToEndOfDocument(nil)
        try await expect(["frist", "mispeled"], in: editor)
    }

    /// Such a line is laid out in pieces.
    @Test func checksVeryLongLines() async throws {
        let editor = try await OpenEditor("A wrnog word. " + String(repeating: "Words that are right. ", count: 2000), Spelling(isOn: true))
        try await expect(["wrnog"], in: editor)
    }

    /// macOS would save the words in a plain file.
    @Test func learnsWordsOnlyThroughRolltop() async throws {
        var learned: [String] = [], turned: [Bool] = []
        let editor = try await OpenEditor(Self.text, Spelling(
            isOn: true, turn: { turned.append($0) }, setLearned: { learned.append("\($0) \($1)") }
        ))
        try await expect(["wrnog", "Zorblax"], in: editor)
        var menu = menu(on: "Zorblax", in: editor)
        func offered(_ menu: NSMenu) -> [String] { actions(menu).filter { $0.lowercased().contains("learn") || $0.contains("forget") } }
        #expect(offered(menu) == ["learnWord:"])
        #expect(!actions(menu).contains("showGuessPanel:"))
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "Learn Spelling" }))
        #expect(learned == ["Zorblax true"])

        editor.view.spellingChecks.spelling.learnedWords = ["Zorblax"]
        try await expect(["wrnog"], in: editor)
        menu = self.menu(on: "Zorblax", in: editor)
        #expect(offered(menu) == ["forgetWord:"])
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "Unlearn Spelling" }))
        #expect(learned == ["Zorblax true", "Zorblax false"])

        menu = self.menu(on: "others", in: editor)
        #expect(offered(menu).isEmpty)
        let toggle = try #require(menu.items.firstIndex { $0.title == "Check Spelling" })
        #expect(menu.items[toggle].state == .on)
        menu.performActionForItem(at: toggle)
        #expect(turned == [false])
    }

    @Test func offersCorrections() async throws {
        let editor = try await OpenEditor("Some words are **mispeled** wrnog", Spelling(isOn: true))
        try await expect(["mispeled", "wrnog"], in: editor)
        let menu = menu(on: "mispeled", in: editor)
        #expect(!actions(menu).contains { $0.hasSuffix("SpellingFromMenu:") })
        #expect(menu.items[0].action == #selector(MarkdownTextView.correctWord(_:)))
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "misspelled" }))
        #expect(editor.saved == "Some words are **misspelled** wrnog")
        try await expect(["wrnog"], in: editor)
        editor.view.undoManager?.undo()
        #expect(editor.saved == "Some words are **mispeled** wrnog")
        try await expect(["mispeled", "wrnog"], in: editor)
    }

    @Test(arguments: [
        ("Some **mispeled words** here", "Some **misspelled words** here"),
        ("Some **mispeled** here", "Some **misspelled** here"),
        ("Some [mispeled words](https://example.com/mispeled) here", "Some [misspelled words](https://example.com/mispeled) here"),
        ("Some [mispeled](https://example.com) here", "Some [misspelled](https://example.com) here"),
        ("Some **[mispeled](https://example.com)** here", "Some **[misspelled](https://example.com)** here"),
    ])
    func correctsInsideFormattingAsOneUndoStep(_ text: String, _ corrected: String) async throws {
        let editor = try await OpenEditor(text, Spelling(isOn: true))
        try await expect(["mispeled"], in: editor)
        // The undo manager takes what happens in one event as one step. The click is another one.
        editor.view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        let undoManager = try #require(editor.view.undoManager), limit = Date(timeIntervalSinceNow: 5)
        while undoManager.groupingLevel > 0, Date() < limit { try await Task.sleep(for: .milliseconds(10)) }
        try await expect(["mispeled"], in: editor)
        let menu = menu(on: "mispeled", in: editor)
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "misspelled" }))
        #expect(editor.saved == "x" + corrected)
        undoManager.undo()
        #expect(editor.saved == "x" + text)
        undoManager.redo()
        #expect(editor.saved == "x" + corrected)
    }

    @Test func copiesNoTraceOfTheMarks() async throws {
        func copied(_ spelling: Spelling, marked words: [String]) async throws -> [Data?] {
            let editor = try await OpenEditor("Some **mispeled** words", spelling)
            try await expect(words, in: editor)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            editor.view.selectAll(nil)
            #expect(editor.view.writeSelection(to: pasteboard, types: editor.view.writablePasteboardTypes))
            #expect(pasteboard.string(forType: .string) == "Some **mispeled** words")
            return editor.view.writablePasteboardTypes.map { pasteboard.data(forType: $0) }
        }
        let marked = try await copied(Spelling(isOn: true), marked: ["mispeled"])
        #expect(!marked.contains(nil))
        #expect(try await copied(Spelling(), marked: []) == marked)
    }

    /// How much of the text is drawn in the red of the marks.
    private func redPixels(_ editor: OpenEditor) throws -> Int {
        let width = 600, height = 300
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image)).cgContext
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let layout = try #require(editor.view.textLayoutManager)
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: .ensuresLayout) { fragment in
            fragment.draw(at: fragment.layoutFragmentFrame.origin, in: context)
            return true
        }
        var count = 0
        for y in 0..<height {
            for x in 0..<width {
                guard let color = image.colorAt(x: x, y: y), color.alphaComponent > 0.5 else { continue }
                if color.redComponent > 0.6, color.greenComponent < 0.55, color.blueComponent < 0.55 { count += 1 }
            }
        }
        return count
    }

    @Test func drawsTheMarks() async throws {
        let editor = try await OpenEditor("Some words are wrnog", Spelling(isOn: true))
        try await expect(["wrnog"], in: editor)
        #expect(try redPixels(editor) > 20)
        editor.view.spellingChecks.spelling.isOn = false
        #expect(try redPixels(editor) == 0)
    }

    @Test func marksMoveWithTheText() {
        let marks = SpellingMarks()
        func places() -> [Int] { marks.words.map(\.location) }
        let all = NSRange(location: 0, length: 100)
        #expect(marks.replace(in: all, with: [10, 20, 30, 40].map { NSRange(location: $0, length: 5) }))
        #expect(!marks.replace(in: all, with: marks.words))
        // Typed between two of them, and in one.
        marks.textDidChange(in: NSRange(location: 17, length: 2), by: 2)
        #expect(places() == [10, 22, 32, 42])
        marks.textDidChange(in: NSRange(location: 24, length: 1), by: 1)
        #expect(places() == [10, 33, 43])
        // Deleted, from the middle of one to the space before the next.
        marks.textDidChange(in: NSRange(location: 35, length: 0), by: -8)
        #expect(places() == [10])
        #expect(marks.words(in: NSRange(location: 14, length: 1)).count == 1 && marks.words(in: NSRange(location: 15, length: 9)).isEmpty)
        #expect(marks.replace(in: NSRange(location: 12, length: 1), with: []) && places().isEmpty)
    }

    @Test func learnedWordsCoverTheirForms() {
        let spelling = Spelling(isOn: true, learnedWords: ["Zorblax", "gribble"])
        for (word, learned) in [
            ("Zorblax", "Zorblax"), ("Zorblax’s", "Zorblax"), ("Zorblax's", "Zorblax"), ("Gribble", "gribble"), ("Gribble’s", "gribble"),
            ("zorblax", nil), ("gribbles", nil), ("’s", nil), ("", nil),
        ] {
            #expect(spelling.learnedWord(for: word) == learned, "\(word)")
        }
    }
}
