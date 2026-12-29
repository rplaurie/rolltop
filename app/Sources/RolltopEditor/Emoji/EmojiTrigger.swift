import Foundation

/// A shortcode typed just before the caret, and the rules for what counts as
/// one. Ranges are UTF-16.
public struct EmojiTrigger: Equatable, Sendable {
    /// What an emoji replaces: the opening colon, the code, and the closing
    /// colon if there is one.
    public var range: NSRange
    /// The code, without colons.
    public var code: String

    /// Longer than any shortcode, so a long word isn't scanned on every key.
    private static let maximumCodeLength = 64

    /// An unfinished `:code` ending at the caret, starting with two letters.
    public static func unfinished(in text: NSString, selection: NSRange) -> EmojiTrigger? {
        guard let trigger = trigger(in: text, selection: selection, codeEnd: selection.location) else { return nil }
        let start = trigger.code.utf16.prefix(2)
        return start.count == 2 && start.allSatisfy(isLetter) ? trigger : nil
    }

    /// A finished `:code:` ending at the caret. The code needn't be a real
    /// shortcode, and may start with a digit or sign, as in `:+1:`.
    public static func finished(in text: NSString, selection: NSRange) -> EmojiTrigger? {
        let codeEnd = selection.location - 1
        guard codeEnd >= 0, codeEnd < text.length, text.character(at: codeEnd) == colon else { return nil }
        return trigger(in: text, selection: selection, codeEnd: codeEnd)
    }

    /// Whether `word` is in a finished `:code:`, wherever the caret is. Unlike `finished`, this is
    /// also true in a URL: looking for one goes through the whole line, and there can be many words.
    static func isInFinishedCode(_ word: NSRange, in text: NSString) -> Bool {
        var codeEnd = NSMaxRange(word)
        while codeEnd < text.length, codeEnd - word.location < maximumCodeLength, isCodeCharacter(text.character(at: codeEnd)) {
            codeEnd += 1
        }
        guard codeEnd < text.length, text.character(at: codeEnd) == colon, let start = start(ofCodeEndingAt: codeEnd, in: text)
        else { return false }
        return start < word.location
    }

    private static func trigger(in text: NSString, selection: NSRange, codeEnd: Int) -> EmojiTrigger? {
        guard selection.length == 0, selection.location <= text.length,
              let start = start(ofCodeEndingAt: codeEnd, in: text), !isInURL(start, in: text)
        else { return nil }
        return EmojiTrigger(
            range: NSRange(location: start, length: selection.location - start),
            code: text.substring(with: NSRange(start + 1..<codeEnd))
        )
    }

    /// Where the opening colon is, if there is one where a word could start.
    private static func start(ofCodeEndingAt codeEnd: Int, in text: NSString) -> Int? {
        var codeStart = codeEnd
        while codeStart > 0, codeEnd - codeStart < maximumCodeLength, isCodeCharacter(text.character(at: codeStart - 1)) {
            codeStart -= 1
        }
        let start = codeStart - 1
        guard codeStart < codeEnd, start >= 0, text.character(at: start) == colon, isWordStart(start, in: text) else { return nil }
        return start
    }

    // MARK: - Context

    /// Whether a word could start at `location`: at the start of the text, or
    /// after a space, opening punctuation, a dash or another emoji. Emphasis
    /// marks, underline tags and straight quotes in between don't count, so
    /// `*:wink:*` works and `**Note**:this` doesn't trigger.
    private static func isWordStart(_ location: Int, in text: NSString) -> Bool {
        var location = location
        while location > 0 {
            if isMarkOrQuote(text.character(at: location - 1)) {
                location -= 1
            } else if let tag = underlineTag(endingAt: location, in: text) {
                location = tag.location
            } else {
                break
            }
        }
        guard location > 0 else { return true }

        let previous = text.substring(with: text.rangeOfComposedCharacterSequence(at: location - 1)).unicodeScalars
        if previous.contains(where: { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" }) { return true }
        guard let scalar = previous.last else { return false }
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .openPunctuation, .initialPunctuation: return true
        default: return scalar == "–" || scalar == "—"
        }
    }

    private static func underlineTag(endingAt end: Int, in text: NSString) -> NSRange? {
        for tag in [UnderlineTag.opening, UnderlineTag.closing] {
            let start = end - (tag as NSString).length
            guard start >= 0 else { continue }
            let found = UnderlineTag.tag(at: start) { $0 < end ? text.character(at: $0) : nil }
            if let found, NSMaxRange(found.range) == end { return found.range }
        }
        return nil
    }

    /// Whether `location` is in a bare URL or a Markdown link's destination.
    private static func isInURL(_ location: Int, in text: NSString) -> Bool {
        let line = MarkdownParser.line(in: text, at: location)
        for case .link(let link) in line.inlines where NSLocationInRange(location, link.closing) { return true }

        var start = location
        while start > 0, !Char.isWhitespace(text.character(at: start - 1)) { start -= 1 }
        let word = text.substring(with: NSRange(location: start, length: location - start)).lowercased()
        if ["://", "www.", "mailto:"].contains(where: word.contains) { return true }
        // A destination that's still being typed: `[text](`.
        guard let destination = word.range(of: "](", options: .backwards) else { return false }
        return !word[destination.upperBound...].contains(")")
    }

    // MARK: - Characters

    private static let colon = unichar(UInt8(ascii: ":"))
    private static let tilde = unichar(UInt8(ascii: "~"))

    private static func isLetter(_ c: unichar) -> Bool {
        (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c)
    }

    private static func isCodeCharacter(_ c: unichar) -> Bool {
        isLetter(c) || Char.isDigit(c) || c == Char.underscore || c == Char.plus || c == Char.hyphen
    }

    private static func isMarkOrQuote(_ c: unichar) -> Bool {
        [Char.asterisk, Char.underscore, tilde, Char.doubleQuote, Char.singleQuote].contains(c)
    }
}
