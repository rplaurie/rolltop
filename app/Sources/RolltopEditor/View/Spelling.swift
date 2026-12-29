import AppKit
import SwiftUI

/// Whether editors mark misspelled words, and which words the user has taught them. Set it in
/// the environment. Text that can't be edited is never checked.
///
/// The checker is the one in macOS, another process on this Mac. We saw no network connection
/// while it checked, but Apple doesn't promise that it never sends anything, such as statistics.
///
/// It keeps the words it learns in plain files in `~/Library/Spelling`, and Rolltop promises that
/// everything is encrypted. So the editor never teaches it a word, and asks it not to remember
/// what is typed, with an option that Apple doesn't document. Learned words are in the vault, and
/// the editor itself takes them out of what the checker finds.
public struct Spelling: Equatable {
    public var isOn: Bool
    public var learnedWords: Set<String>
    /// Turns the checks on or off, for all editors.
    var turn: (_ isOn: Bool) -> Void
    /// Learns a word, or forgets it.
    var setLearned: (_ word: String, _ isLearned: Bool) -> Void

    public init(
        isOn: Bool = false,
        learnedWords: Set<String> = [],
        turn: @escaping (_ isOn: Bool) -> Void = { _ in },
        setLearned: @escaping (_ word: String, _ isLearned: Bool) -> Void = { _, _ in }
    ) {
        self.isOn = isOn
        self.learnedWords = learnedWords
        self.turn = turn
        self.setLearned = setLearned
    }

    public static func == (one: Self, other: Self) -> Bool {
        one.isOn == other.isOn && one.learnedWords == other.learnedWords
    }

    /// The learned word that makes `word` right: itself, without a capital at the start of a
    /// sentence, or without the ’s.
    func learnedWord(for word: String) -> String? {
        guard !learnedWords.isEmpty else { return nil }
        let stem = ["’s", "'s"].first { word.hasSuffix($0) }.map { String(word.dropLast($0.count)) }
        return [word, stem].compactMap(\.self)
            .flatMap { [$0, $0.prefix(1).lowercased() + $0.dropFirst()] }
            .first(where: learnedWords.contains)
    }
}

private struct SpellingKey: EnvironmentKey {
    static var defaultValue: Spelling { Spelling() }
}

extension EnvironmentValues {
    public var spelling: Spelling {
        get { self[SpellingKey.self] }
        set { self[SpellingKey.self] = newValue }
    }
}

extension NSSpellChecker.OptionKey {
    /// Asks macOS not to remember what was typed. AppKit has no public name for it.
    static let suppressAdaptation = Self(rawValue: "SuppressAdaptation")
}

/// Checks the spelling of the text on screen, a moment after it changes or scrolls.
///
/// AppKit's own checking while typing stays off. It opens a panel at a marked word that holds up
/// the main thread and tells macOS which correction the user chose. `RowFragment` draws the marks,
/// because AppKit's own make each key press slower the more there are.
///
/// The checker is another process, and the user never waits for its answer.
@MainActor
final class SpellingChecks: NSObject {
    /// How long typing or scrolling must pause.
    private static let delay: TimeInterval = 0.3

    /// Weak, because a scheduled check keeps this object alive.
    private weak var textView: MarkdownTextView?
    /// Goes up with each change of the text.
    private var textVersion = 0
    /// Goes up with each question to the checker. Only the answer to the last one counts.
    private var question = 0
    let marks: SpellingMarks
    /// Whether the user may still be typing the word before the cursor.
    private var isTypingWord = false
    /// What the checker knows the note by, once it has been asked about it.
    private var openTag: Int?
    /// Asks the checker. Tests put their own in its place, to answer when they want to.
    var ask: (_ text: String, _ tag: Int, _ answer: @escaping @Sendable ([NSTextCheckingResult]) -> Void) -> Void = { text, tag, answer in
        NSSpellChecker.shared.requestChecking(
            of: text, range: NSRange(location: 0, length: text.utf16.count), types: NSTextCheckingResult.CheckingType.spelling.rawValue,
            options: [.suppressAdaptation: true], inSpellDocumentWithTag: tag
        ) { @Sendable _, results, _, _ in answer(results) }
    }

    var spelling = Spelling() {
        didSet {
            if spelling.isOn != oldValue.isOn { update() } else if spelling != oldValue, isOn { schedule(after: 0) }
        }
    }

    init(textView: MarkdownTextView, marks: SpellingMarks) {
        self.textView = textView
        self.marks = marks
    }

    deinit {
        guard let openTag else { return }
        DispatchQueue.main.async { NSSpellChecker.shared.closeSpellDocument(withTag: openTag) }
    }

    /// A tag for the note. `letGo` closes it.
    var documentTag: Int {
        if let openTag { return openTag }
        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        openTag = tag
        return tag
    }

    /// Makes the checker forget the note, and drops an answer that is on its way. Call when the
    /// note closes, which includes locking, or when another takes its place.
    func letGo() {
        cancel()
        question += 1
        guard let tag = openTag else { return }
        openTag = nil
        NSSpellChecker.shared.closeSpellDocument(withTag: tag)
    }

    private var isOn: Bool { spelling.isOn && textView?.isEditable == true }

    /// Call when it's turned on or off.
    func update() {
        if isOn { return schedule(after: 0) }
        letGo()
        show([], in: NSRange(location: 0, length: textView?.textStorage?.length ?? 0))
    }

    func textDidChange(byTyping isTyping: Bool) {
        textVersion += 1
        isTypingWord = isTyping
        viewDidScroll()
    }

    /// Call when the selection changes, but not because of an edit.
    func selectionDidMove() {
        guard isTypingWord else { return }
        isTypingWord = false
        viewDidScroll()
    }

    /// Call when the text view has entered or left a window.
    func windowDidChange() {
        if textView?.window == nil { letGo() } else { viewDidScroll() }
    }

    func viewDidScroll() {
        if isOn { schedule(after: Self.delay) }
    }

    private func schedule(after delay: TimeInterval) {
        cancel()
        perform(#selector(check), with: nil, afterDelay: delay)
    }

    private func cancel() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(check), object: nil)
    }

    @objc private func check() {
        // The document is ahead of the text while an input method is at work.
        guard isOn, let textView, textView.window != nil, !textView.hasMarkedText(), let range = textView.rangeOnScreen,
              let text = textView.textStorage?.mutableString.substring(with: range)
        else { return }
        question += 1
        let tag = documentTag
        ask(text, tag) { @Sendable [weak self, question, textVersion] results in
            let words = results.filter { $0.resultType == .spelling }.map {
                NSRange(location: range.location + $0.range.location, length: $0.range.length)
            }
            // Not in the thread that this is called on.
            DispatchQueue.main.async {
                // The checker may have come to the question only after the tag was closed.
                guard let self, self.openTag == tag else { return NSSpellChecker.shared.closeSpellDocument(withTag: tag) }
                // If the text has changed since, the next check is on its way.
                guard self.question == question, self.textVersion == textVersion else { return }
                self.mark(words, in: range)
            }
        }
    }

    /// Marks those of the words that are misspelled here too: not learned ones, code, emoji
    /// shortcodes, or a word that isn't finished.
    private func mark(_ words: [NSRange], in range: NSRange) {
        guard isOn, let textView, let text = textView.textStorage?.mutableString, NSMaxRange(range) <= text.length else { return }
        let cursor = textView.selectedRange().location
        // Both are in the order of the text, and there can be thousands of each.
        var code = textView.document.code(in: range)[...]
        show(words.sorted { $0.location < $1.location }.filter { word in
            while let first = code.first, NSMaxRange(first) <= word.location { code.removeFirst() }
            if let first = code.first, first.location < NSMaxRange(word) { return false }
            if isTypingWord, NSMaxRange(word) == cursor { return false }
            return spelling.learnedWord(for: text.substring(with: word)) == nil && !EmojiTrigger.isInFinishedCode(word, in: text)
        }, in: range)
    }

    /// Replaces the marks in a part of the text, and draws it again if they are others.
    private func show(_ words: [NSRange], in range: NSRange) {
        guard marks.replace(in: range, with: words), let layout = textView?.textLayoutManager,
              let start = layout.location(layout.documentRange.location, offsetBy: range.location),
              let end = layout.location(start, offsetBy: range.length), let shown = NSTextRange(location: start, end: end)
        else { return }
        layout.invalidateRenderingAttributes(for: shown)
    }
}

/// Where the misspelled words are, in order.
final class SpellingMarks {
    private(set) var words: [NSRange] = []

    /// The marks that touch `range`.
    func words(in range: NSRange) -> ArraySlice<NSRange> {
        let start = index { NSMaxRange($0) > range.location }
        return words[start..<max(start, index { $0.location >= NSMaxRange(range) })]
    }

    /// Returns whether anything changed.
    func replace(in range: NSRange, with new: [NSRange]) -> Bool {
        let old = words(in: range)
        guard !old.elementsEqual(new) else { return false }
        words.replaceSubrange(old.indices, with: new)
        return true
    }

    /// Moves the marks with the text. `range` is what an edit has put there, and `delta` how much
    /// longer the text is. A word that it touches is another word now.
    func textDidChange(in range: NSRange, by delta: Int) {
        guard !words.isEmpty else { return }
        let start = index { NSMaxRange($0) >= range.location }
        let end = max(start, index { $0.location > NSMaxRange(range) - delta })
        if delta != 0 { for index in end..<words.count { words[index].location += delta } }
        words.removeSubrange(start..<end)
    }

    /// The first word for which `isAfter` is true. It has to be for all that follow, too.
    private func index(_ isAfter: (NSRange) -> Bool) -> Int {
        var low = 0, high = words.count
        while low < high {
            let middle = (low + high) / 2
            if isAfter(words[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

extension MarkdownTextView {
    /// The paragraphs on screen, or their pieces on screen if they are very long.
    fileprivate var rangeOnScreen: NSRange? {
        guard let layout = textLayoutManager, let content = layout.textContentManager, !visibleRect.isEmpty else { return nil }
        let start = content.documentRange.location, top = visibleRect.minY - textContainerOrigin.y
        guard let first = layout.textLayoutFragment(for: CGPoint(x: 0, y: max(0, top))) else { return nil }
        let last = layout.textLayoutFragment(for: CGPoint(x: 0, y: top + visibleRect.height))
        let location = content.offset(from: start, to: first.rangeInElement.location)
        // Below the end of the text there is nothing.
        let end = content.offset(from: start, to: last?.rangeInElement.endLocation ?? content.documentRange.endLocation)
        return end > location ? NSRange(location..<end) : nil
    }

    /// Puts Rolltop's own items in place of AppKit's. Those would save words outside the vault,
    /// or change only this editor.
    func adaptSpellingItems(in menu: NSMenu) {
        // They come first, and end with these and a line.
        if let last = menu.items.lastIndex(where: { $0.action.map(NSStringFromSelector)?.lowercased().contains("spellingfrommenu") == true }) {
            let hasLine = menu.items.indices.contains(last + 1) && menu.items[last + 1].isSeparatorItem
            for _ in 0...(hasLine ? last + 1 : last) { menu.removeItem(at: 0) }
        }
        if let index = menu.items.firstIndex(where: { item in
            item.submenu?.items.contains { $0.action == #selector(toggleContinuousSpellChecking(_:)) } == true
        }) {
            menu.removeItem(at: index)
            let toggle = item("Check Spelling", #selector(toggleSpelling(_:)))
            toggle.state = spellingChecks.spelling.isOn ? .on : .off
            menu.insertItem(toggle, at: index)
        }

        let spelling = spellingChecks.spelling
        guard spelling.isOn, isEditable, let word = clickedWord else { return }
        let items: [NSMenuItem]
        if let learned = spelling.learnedWord(for: word.text) {
            items = [item("Unlearn Spelling", #selector(forgetWord(_:)), learned)]
        } else if word.isMarked {
            items = suggestions(for: word.text) + [.separator(), item("Learn Spelling", #selector(learnWord(_:)), word.text)]
        } else {
            return
        }
        for (index, item) in (items + [.separator()]).enumerated() { menu.insertItem(item, at: index) }
    }

    private func item(_ title: String, _ action: Selector, _ word: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = word
        return item
    }

    private func suggestions(for word: String) -> [NSMenuItem] {
        let all = NSRange(location: 0, length: word.utf16.count)
        let guesses = NSSpellChecker.shared.guesses(forWordRange: all, in: word, language: nil, inSpellDocumentWithTag: spellCheckerDocumentTag) ?? []
        // Without an action, it can't be chosen.
        guard !guesses.isEmpty else { return [NSMenuItem(title: "No Guesses Found", action: nil, keyEquivalent: "")] }
        return guesses.map { item($0, #selector(correctWord(_:)), $0) }
    }

    /// Replaces the clicked word, which is selected, and keeps its formatting.
    @objc func correctWord(_ sender: NSMenuItem) {
        let range = selectedRange()
        guard isEditable, let word = sender.representedObject as? String, shouldChangeText(in: range, replacementString: word) else { return }
        textStorage?.replaceCharacters(in: range, with: word)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + word.utf16.count, length: 0))
    }

    /// The word that a right click has selected, and whether it's marked as misspelled.
    private var clickedWord: (text: String, isMarked: Bool)? {
        let range = selectedRange()
        guard range.length > 0, range.length < 200, let textStorage, NSMaxRange(range) <= textStorage.length else { return nil }
        return (textStorage.mutableString.substring(with: range), !spellingChecks.marks.words(in: range).isEmpty)
    }

    /// For all editors, as in Settings.
    @objc func toggleSpelling(_ sender: Any?) {
        spellingChecks.spelling.turn(!spellingChecks.spelling.isOn)
    }

    @objc func learnWord(_ sender: NSMenuItem) {
        if let word = sender.representedObject as? String { spellingChecks.spelling.setLearned(word, true) }
    }

    @objc func forgetWord(_ sender: NSMenuItem) {
        if let word = sender.representedObject as? String { spellingChecks.spelling.setLearned(word, false) }
    }
}
