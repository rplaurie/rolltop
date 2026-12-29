import Foundation
@testable import RolltopEditor
import Testing

/// `text` with the caret at `|`.
private func caret(_ text: String) -> (text: NSString, selection: NSRange) {
    let location = (text as NSString).range(of: "|").location
    return (text.replacingOccurrences(of: "|", with: "") as NSString, NSRange(location: location, length: 0))
}

private let catalog = EmojiCatalog(entries: [
    .init(emoji: "🐱", shortcodes: ["smiley_cat"]),
    .init(emoji: "😃", shortcodes: ["smiley"]),
    .init(emoji: "😄", shortcodes: ["smile"]),
    .init(emoji: "😆", shortcodes: ["laughing", "satisfied"]),
    .init(emoji: "😏", shortcodes: ["smirk"]),
    .init(emoji: "😸", shortcodes: ["cat_smile", "smile_cat"]),
    .init(emoji: "🫤", shortcodes: ["no_smile"]),
    .init(emoji: "👍", shortcodes: ["+1", "thumbsup"]),
])

@Suite struct EmojiCatalogTests {
    @Test func prefixMatchesComeBeforeSubstringMatches() {
        // Shorter first in each group, then catalogue order.
        #expect(catalog.matches(for: "smi").map(\.shortcode) == ["smile", "smirk", "smiley", "smile_cat", "smiley_cat", "no_smile"])
        #expect(catalog.matches(for: "cat").map(\.shortcode) == ["cat_smile", "smiley_cat"])
    }

    @Test func anEmojiAppearsOnceUnderItsBestShortcode() {
        let matches = catalog.matches(for: "smile")
        #expect(matches.filter { $0.emoji == "😸" } == [EmojiMatch(emoji: "😸", shortcode: "smile_cat")])
        #expect(catalog.matches(for: "sat") == [EmojiMatch(emoji: "😆", shortcode: "satisfied")])
    }

    @Test func matchingIgnoresCase() {
        #expect(catalog.matches(for: "SMIR").map(\.emoji) == ["😏"])
        #expect(catalog.emoji(for: "Smirk") == "😏")
    }

    @Test func limitsAndMisses() {
        #expect(catalog.matches(for: "smi", limit: 2).count == 2)
        #expect(catalog.matches(for: "zzz").isEmpty)
        #expect(catalog.matches(for: "").isEmpty)
        #expect(catalog.emoji(for: "smil") == nil)
    }

    @Test func bundledData() {
        let shared = EmojiCatalog.shared
        #expect(shared.entries.count > 1800)
        #expect(shared.emoji(for: "wink") == "😉")
        #expect(shared.emoji(for: "+1") == "👍")
        #expect(shared.matches(for: "wi").first == EmojiMatch(emoji: "😉", shortcode: "wink"))
        // The trigger reads every shortcode in full.
        for shortcode in shared.entries.flatMap(\.shortcodes) {
            let text = ":\(shortcode):" as NSString
            #expect(EmojiTrigger.finished(in: text, selection: NSRange(location: text.length, length: 0))?.code == shortcode)
        }
        #expect(EditorResources.bundle.url(forResource: "gemoji-LICENSE", withExtension: "txt") != nil)
    }
}

@Suite struct EmojiTriggerTests {
    private func unfinished(_ text: String) -> String? {
        let (string, selection) = caret(text)
        return EmojiTrigger.unfinished(in: string, selection: selection)?.code
    }

    private func finished(_ text: String) -> String? {
        let (string, selection) = caret(text)
        return EmojiTrigger.finished(in: string, selection: selection)?.code
    }

    @Test func needsTwoLetters() {
        #expect(unfinished(":|") == nil)
        #expect(unfinished(":w|") == nil)
        #expect(unfinished(":wi|") == "wi")
        #expect(unfinished(":w1|") == nil)
        #expect(unfinished(":+1|") == nil)
        #expect(unfinished(":man_in|") == "man_in")
        #expect(unfinished(":wi |") == nil)
        #expect(unfinished("wi|") == nil)
    }

    @Test(arguments: [
        ":wi|", "hi :wi|", "one\n:wi|", "- :wi|", "(:wi|", "“:wi|", "\":wi|", "*:wi|", "say **:wi|", "<u>:wi|", "a <U>*:wi|", "yes—:wi|",
        "😉:wi|", "❤️:wi|", "👍🏽:wi|", "[:wi|", "https://x.com :wi|", "[a](b) :wi|",
    ])
    func triggersAtAWordStart(_ text: String) {
        #expect(unfinished(text) == "wi")
    }

    @Test(arguments: [
        "word:wi|", "é:wi|", "7:wi|", "Note.:wi|", "::wi|", "\\:wi|", "**Note**:wi|", "<u>Note</u>:wi|", "<b>:wi|", "\"key\":wi|", "(a):wi|",
    ])
    func notInsideOrAfterAWord(_ text: String) {
        #expect(unfinished(text) == nil)
    }

    @Test(arguments: [
        "https:|", "https://x.com:wi|", "https://x.com/:wi|", "https://x.com/(:wi|", "www.x.com/*:wi|", "mailto:(:wi|",
        "[a](:wi|", "[a](:wi|)", "[a](b \":wi|\")", "<https://x.com/_:wi|>",
    ])
    func notInURLs(_ text: String) {
        #expect(unfinished(text) == nil)
    }

    @Test(arguments: ["10:30|", "at 10:30|", "10:30pm|", "at :30|", "10:30:pm|"])
    func notInTimes(_ text: String) {
        #expect(unfinished(text) == nil)
    }

    @Test func finishedCodes() {
        #expect(finished(":wink:|") == "wink")
        #expect(finished("a :+1:|") == "+1")
        #expect(finished(":8ball:|") == "8ball")
        #expect(finished("::|") == nil)
        #expect(finished(":wink|") == nil)
        #expect(finished("a:wink:|") == nil)
        #expect(finished("10:30:|") == nil)
        #expect(finished("https://x.com/(:wink:|") == nil)
        #expect(finished("|") == nil)
    }

    /// For the spelling checker, which has words from anywhere in the text.
    @Test(arguments: [
        ("a :wrnog: b", true), (":wrnog:", true), ("“:wrnog_face:”", true), (":big_wrnog:", true), (":big-wrnog-face: b", true),
        ("a: wrnog: b", false), ("a:wrnog: b", false), ("10:wrnog:", false), (":wrnog", false), (":wrnog b:", false), ("wrnog:", false),
        (":a: wrnog :b:", false), (":" + String(repeating: "a", count: 70) + "-wrnog:", false),
    ])
    func wordsInFinishedCodes(_ text: String, _ isInCode: Bool) {
        let text = text as NSString
        #expect(EmojiTrigger.isInFinishedCode(text.range(of: "wrnog"), in: text) == isInCode)
    }

    @Test func rangesAreUTF16() {
        var (text, selection) = caret("👍🏽 é :wi|nk")
        #expect(EmojiTrigger.unfinished(in: text, selection: selection)?.range == NSRange(location: 7, length: 3))
        (text, selection) = caret("👍🏽 é :wink:| x")
        #expect(EmojiTrigger.finished(in: text, selection: selection)?.range == NSRange(location: 7, length: 6))
    }

    @Test func aSelectionNeverTriggers() {
        #expect(EmojiTrigger.unfinished(in: ":wink", selection: NSRange(location: 3, length: 2)) == nil)
    }
}

@Suite struct EmojiPickerTests {
    private func type(_ text: String, into picker: inout EmojiPicker, isTyping: Bool = true) {
        let (string, selection) = caret(text)
        picker.update(text: string, selection: selection, isTyping: isTyping, catalog: catalog)
    }

    @Test func choosesAndReplaces() {
        var picker = EmojiPicker()
        type("hi :smi|!", into: &picker)
        #expect(picker.isOpen)
        #expect(picker.insertion() == TextEdit(range: NSRange(location: 3, length: 4), replacement: "😄", selection: NSRange(location: 5, length: 0)))
        #expect(picker.insertion()?.applied(to: "hi :smi!") == "hi 😄!")
        picker.moveSelection(by: 1)
        #expect(picker.insertion()?.replacement == "😏")
        picker.moveSelection(by: -2)
        #expect(picker.selectedIndex == picker.matches.count - 1)
        picker.moveSelection(by: 1)
        #expect(picker.selectedIndex == 0)
        #expect(picker.insertion(at: 2)?.replacement == "😃")
        #expect(picker.insertion(at: 99) == nil)
    }

    @Test func typingMoreResetsTheChoice() {
        var picker = EmojiPicker()
        type(":sm|", into: &picker)
        picker.moveSelection(by: 2)
        type(":sm|", into: &picker, isTyping: false)
        #expect(picker.selectedIndex == 2)
        type(":smi|", into: &picker)
        #expect(picker.selectedIndex == 0)
    }

    @Test func escapeLastsUntilAnotherCode() {
        var picker = EmojiPicker()
        type(":sm|", into: &picker)
        picker.dismiss()
        #expect(!picker.isOpen)
        #expect(picker.insertion() == nil)
        type(":smi|", into: &picker)
        #expect(!picker.isOpen)
        type(":smi :sm|", into: &picker)
        #expect(picker.isOpen)
    }

    @Test func closesWithoutMatchesAndReopens() {
        var picker = EmojiPicker()
        type(":smx|", into: &picker)
        #expect(!picker.isOpen)
        #expect(picker.isActive)
        type(":sm|", into: &picker, isTyping: false)
        #expect(picker.isOpen)
        type(":smi |", into: &picker)
        #expect(!picker.isActive)
    }

    @Test func onlyTypingOpensIt() {
        var picker = EmojiPicker()
        type(":smi|", into: &picker, isTyping: false)
        #expect(!picker.isActive)
    }

    @Test func completion() {
        func complete(_ text: String) -> TextEdit? {
            let (string, selection) = caret(text)
            return EmojiPicker.completion(in: string, selection: selection, catalog: catalog)
        }
        #expect(complete("a :+1:| b") == TextEdit(range: NSRange(location: 2, length: 4), replacement: "👍", selection: NSRange(location: 4, length: 0)))
        #expect(complete(":smil:|") == nil)
        #expect(complete("a:smile:|") == nil)
    }

    @Test func placement() {
        let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let size = NSSize(width: 260, height: 200)
        func origin(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            EmojiPopoverPlacement.frame(size: size, anchor: NSRect(x: x, y: y, width: 5, height: 20), screen: screen).origin
        }
        #expect(origin(100, 400) == NSPoint(x: 100, y: 196))
        #expect(origin(100, 50) == NSPoint(x: 100, y: 74))
        #expect(origin(900, 400) == NSPoint(x: 740, y: 196))
        #expect(origin(-20, 400) == NSPoint(x: 0, y: 196))
    }
}
