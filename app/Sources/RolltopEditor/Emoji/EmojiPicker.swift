import Foundation

/// The emoji picker's state: which code is being typed, what matches it and
/// which match is chosen. It has no UI; `EmojiPickerController` connects it to
/// the text view.
public struct EmojiPicker {
    private struct Session {
        var trigger: EmojiTrigger
        var matches: [EmojiMatch]
        var selectedIndex = 0
        /// Closed with Esc. Stays closed until another code is started.
        var isDismissed = false
    }

    private var session: Session?

    public init() {}

    /// Whether the popover shows, and so takes ↑, ↓, Tab, Enter and Esc.
    public var isOpen: Bool { session.map { !$0.isDismissed && !$0.matches.isEmpty } ?? false }

    /// Whether a code is being typed, even if nothing matches it.
    public var isActive: Bool { session != nil }

    public var matches: [EmojiMatch] { session?.matches ?? [] }
    public var selectedIndex: Int { session?.selectedIndex ?? 0 }

    /// Where the code being typed starts: its colon.
    public var location: Int? { session?.trigger.range.location }

    /// Follows a change to the text or the selection. Only typing opens the
    /// picker (`isTyping`); undo, paste or moving the caret can't.
    public mutating func update(
        text: NSString,
        selection: NSRange,
        isTyping: Bool,
        catalog: @autoclosure () -> EmojiCatalog = .shared
    ) {
        guard isTyping || session != nil else { return }
        guard let trigger = EmojiTrigger.unfinished(in: text, selection: selection) else {
            session = nil
            return
        }
        if var current = session, current.trigger.range.location == trigger.range.location {
            guard current.trigger != trigger else { return }
            current.trigger = trigger
            current.matches = catalog().matches(for: trigger.code)
            current.selectedIndex = 0
            session = current
        } else {
            session = isTyping ? Session(trigger: trigger, matches: catalog().matches(for: trigger.code)) : nil
        }
    }

    /// Moves the choice up or down, wrapping at the ends.
    public mutating func moveSelection(by offset: Int) {
        guard isOpen, var current = session else { return }
        let count = current.matches.count
        current.selectedIndex = ((current.selectedIndex + offset) % count + count) % count
        session = current
    }

    /// Closes the popover for the code being typed.
    public mutating func dismiss() {
        session?.isDismissed = true
    }

    public mutating func end() {
        session = nil
    }

    /// The edit that replaces the typed code with a match: the chosen one, or
    /// the one at `index`.
    public func insertion(at index: Int? = nil) -> TextEdit? {
        guard isOpen, let session else { return nil }
        let index = index ?? session.selectedIndex
        guard session.matches.indices.contains(index) else { return nil }
        return Self.replacement(of: session.trigger, with: session.matches[index].emoji)
    }

    /// The edit that replaces a finished `:code:` just before the caret, if
    /// it's a real shortcode.
    public static func completion(
        in text: NSString,
        selection: NSRange,
        catalog: @autoclosure () -> EmojiCatalog = .shared
    ) -> TextEdit? {
        guard let trigger = EmojiTrigger.finished(in: text, selection: selection),
              let emoji = catalog().emoji(for: trigger.code)
        else { return nil }
        return replacement(of: trigger, with: emoji)
    }

    private static func replacement(of trigger: EmojiTrigger, with emoji: String) -> TextEdit {
        let caret = trigger.range.location + emoji.utf16.count
        return TextEdit(range: trigger.range, replacement: emoji, selection: NSRange(location: caret, length: 0))
    }
}
