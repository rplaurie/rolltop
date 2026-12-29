import AppKit

/// Connects the emoji picker's state to a text view and its popover.
@MainActor
final class EmojiPickerController: NSObject {
    private(set) var picker = EmojiPicker()
    private unowned let textView: MarkdownTextView
    private var popover: EmojiPopover?
    /// The text view's own setting, while the picker has it turned off.
    private var savedPredictionType: NSTextInputTraitType?

    init(textView: MarkdownTextView) {
        self.textView = textView
    }

    /// The text view's text itself. `string` would copy all of it with every key.
    private var text: NSString { textView.textStorage?.mutableString ?? "" }

    // MARK: - Following the text view

    /// Call after `inserted` was typed.
    func didType(_ inserted: String) {
        guard !textView.hasMarkedText() else { return end() }
        if inserted.hasSuffix(":"),
           let edit = EmojiPicker.completion(in: text, selection: textView.selectedRange()) {
            insert(edit)
        } else {
            update(isTyping: true)
        }
    }

    /// Call after any other change to the text or the selection.
    func refresh() {
        guard picker.isActive else { return }
        guard !textView.hasMarkedText() else { return end() }
        update(isTyping: false)
    }

    /// Closes the popover and forgets the code being typed.
    func end() {
        guard picker.isActive else { return }
        picker.end()
        show()
    }

    private func update(isTyping: Bool) {
        let wasActive = picker.isActive
        picker.update(text: text, selection: textView.selectedRange(), isTyping: isTyping)
        if wasActive || picker.isActive { show() }
    }

    // MARK: - Keys

    /// Handles a key command if the popover is open and the command is one of
    /// its keys. Input methods get their keys first, so they never reach this.
    func handle(_ selector: Selector) -> Bool {
        guard picker.isOpen, !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            picker.moveSelection(by: -1)
            show()
        case #selector(NSResponder.moveDown(_:)):
            picker.moveSelection(by: 1)
            show()
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
            guard let edit = picker.insertion() else { return false }
            insert(edit)
        case #selector(NSResponder.cancelOperation(_:)):
            picker.dismiss()
            show()
        default:
            return false
        }
        return true
    }

    private func insert(_ edit: TextEdit) {
        end()
        // Its own undo step: undoing brings back the typed code.
        textView.breakUndoCoalescing()
        textView.apply(edit)
        textView.breakUndoCoalescing()
    }

    // MARK: - Popover

    /// Brings the popover and the text view in line with the state.
    private func show() {
        // The system's inline predictions would fight over Tab and the text
        // after the caret.
        if picker.isActive, savedPredictionType == nil {
            savedPredictionType = textView.inlinePredictionType
            textView.inlinePredictionType = .no
        } else if !picker.isActive, let saved = savedPredictionType {
            textView.inlinePredictionType = saved
            savedPredictionType = nil
        }

        guard picker.isOpen, let window = textView.window, let anchor = anchorRect() else {
            hidePopover()
            return
        }
        let popover = popover ?? makePopover(in: window)
        popover.show(
            picker.matches,
            selectedIndex: picker.selectedIndex,
            anchor: anchor,
            parent: window,
            appearance: textView.effectiveAppearance
        )
    }

    /// The typed colon's place on screen, so the popover stays put as the
    /// code grows.
    private func anchorRect() -> NSRect? {
        guard let location = picker.location else { return nil }
        let rect = textView.firstRect(forCharacterRange: NSRange(location: location, length: 1), actualRange: nil)
        return rect.height > 0 ? rect : nil
    }

    private func makePopover(in window: NSWindow) -> EmojiPopover {
        let popover = EmojiPopover { [weak self] index in
            guard let self, let edit = self.picker.insertion(at: index) else { return }
            self.insert(edit)
        }
        self.popover = popover
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window)
        if let clipView = textView.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification, object: clipView)
        }
        return popover
    }

    private func hidePopover() {
        guard let popover else { return }
        popover.close()
        self.popover = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        end()
    }

    @objc private func didScroll(_ notification: Notification) {
        // Typing scrolls too, before the state has caught up with the text.
        guard !textView.isEditingText, let window = textView.window else { return }
        let visible = window.convertToScreen(textView.convert(textView.visibleRect, to: nil))
        // Text far outside the visible part has no layout, and so no place.
        if let anchor = anchorRect(), visible.intersects(anchor) {
            popover?.move(to: anchor, screen: window.screen)
        } else {
            end()
        }
    }
}
