import AppKit

/// The editor's TextKit 2 text view. Its text storage holds the Markdown
/// source; styling is display attributes only.
///
/// Other UI reaches it through `MarkdownEditorController`.
open class MarkdownTextView: NSTextView {
    /// Applies the live styling. Set by `MarkdownEditor`.
    var styler: MarkdownStyler? {
        didSet {
            textStorage?.delegate = styler
            applyStyle()
        }
    }

    /// Runs the `:shortcode:` emoji picker. Set by `configure(style:)`.
    private(set) var emojiPicker: EmojiPickerController?

    /// True from `shouldChangeText` to `didChangeText`, while the text and the
    /// selection can disagree.
    private var isChangingText = false
    /// True during `insertText`, which tells the emoji picker itself.
    private var isInsertingText = false

    /// Whether an edit is under way.
    var isEditingText: Bool { isChangingText || isInsertingText }

    /// True while the text is being replaced with one that changed outside the editor.
    var isTakingInText = false

    /// Whether the mouse button is down after a click in the text, to select some of it
    /// for example.
    private(set) var isTrackingMouse = false

    /// Called for Esc when the editor itself has no use for it. Returns whether
    /// it did something.
    var onEscape: (() -> Bool)?

    /// Whether the first line is a `TitleLine`. Its mark is then out of reach: the
    /// caret stays after it, and edits leave it alone.
    var hasTitle = false

    /// The place in the text that `keepingPlace` kept last.
    var readingPlace: ReadingPlace?

    /// Whether to take the keyboard focus on entering a window.
    var takesFocusInWindow = false

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if takesFocusInWindow, let window {
            takesFocusInWindow = false
            window.makeFirstResponder(self)
        }
    }

    public var editorStyle: EditorStyle {
        styler?.style ?? .standard
    }

    /// Configures a new text view for writing Markdown.
    func configure(style: EditorStyle) {
        // Before anything uses the text storage, because this makes another one.
        textLayoutManager?.replace(LongLineContentStorage())
        isRichText = false
        importsGraphics = false
        allowsImageEditing = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        displaysLinkToolTips = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // `updateColumn` sets the width.
        textContainer?.widthTracksTextView = false
        textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        styler = MarkdownStyler(style: style)
        emojiPicker = EmojiPickerController(textView: self)
        observeUndo()
    }

    // MARK: - Undo

    /// Whether the text changed without `didChangeText` being called since.
    private var hasUnreportedChange = false

    /// With TextKit 2, AppKit changes the text on undo and redo without
    /// calling `didChangeText`, so the delegate (and the text binding) would
    /// miss it. This reports those changes.
    private func observeUndo() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(noteTextStorageEdit), name: NSTextStorage.didProcessEditingNotification, object: textStorage)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            center.addObserver(self, selector: #selector(didUndoOrRedo), name: name, object: nil)
        }
    }

    @objc private func noteTextStorageEdit(_ notification: Notification) {
        if textStorage?.editedMask.contains(.editedCharacters) == true { hasUnreportedChange = true }
    }

    @objc private func didUndoOrRedo(_ notification: Notification) {
        guard hasUnreportedChange, notification.object as? UndoManager === undoManager else { return }
        didChangeText()
    }

    func setStyle(_ style: EditorStyle) {
        guard let styler, styler.style != style else { return }
        keepingPlace {
            styler.style = style
            applyStyle()
        }
    }

    private func applyStyle() {
        guard let styler else { return }
        backgroundColor = styler.style.backgroundColor
        insertionPointColor = styler.style.textColor
        typingAttributes = styler.baseAttributes
        defaultParagraphStyle = styler.paragraphStyle
        if let textStorage { styler.restyleAll(textStorage) }
        updateColumn()
    }

    // MARK: - Layout

    /// The width the column has to fit in, if it isn't the view's own.
    var wrappingWidth: CGFloat? {
        didSet { if wrappingWidth != oldValue { updateColumn() } }
    }

    open override func setFrameSize(_ newSize: NSSize) {
        // The text moves under the popover. The height changes while typing.
        if newSize.width != frame.width { emojiPicker?.end() }
        super.setFrameSize(newSize)
        updateColumn()
    }

    /// The width of the text column: about `columnWidth` characters, if they fit.
    private func columnWidth(in width: CGFloat) -> CGFloat {
        let style = editorStyle
        let column = style.textWidth + 2 * (textContainer?.lineFragmentPadding ?? 0)
        return max(0, min(column, (wrappingWidth ?? width) - 2 * style.minimumHorizontalInset)).rounded(.down)
    }

    /// The space left of the text column when it's centred in `width`.
    func columnInset(in width: CGFloat) -> CGFloat {
        max(0, ((width - columnWidth(in: width)) / 2).rounded(.down))
    }

    /// Centres the text column. A scroll bar that takes up space doesn't move it.
    private func updateColumn() {
        let width = enclosingScrollView?.frame.width ?? bounds.width
        let column = columnWidth(in: width)
        if let textContainer, textContainer.size.width != column { textContainer.size.width = column }
        let inset = NSSize(width: columnInset(in: width), height: editorStyle.verticalInset)
        if textContainerInset != inset { textContainerInset = inset }
    }

    // MARK: - Commands

    /// Applies a toolbar or shortcut command to the current selection.
    public func perform(_ command: EditorCommand) {
        guard isEditable else { return }
        var suggestedURL: String?
        if command == .link {
            suggestedURL = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let edit = MarkdownCommands.edit(for: command, in: string, selection: selectedRange(), suggestedURL: suggestedURL, hasTitle: hasTitle) else {
            NSSound.beep()
            return
        }
        breakUndoCoalescing()
        apply(edit)
        breakUndoCoalescing()
    }

    /// Replaces text through the normal editing path, so it's undoable and the
    /// delegate hears about it.
    public func apply(_ edit: TextEdit) {
        guard isEditable, let textStorage, shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEditable, window?.firstResponder === self, let command = Self.command(for: event) {
            perform(command)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// ⌘B, ⌘I, ⌘U, ⌘K, ⌘1 to ⌘3 and ⌘0.
    static func command(for event: NSEvent) -> EditorCommand? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        switch key {
        case "b": return .bold
        case "i": return .italic
        case "u": return .underline
        case "k": return .link
        case "0": return .heading(0)
        case "1": return .heading(1)
        case "2": return .heading(2)
        case "3": return .heading(3)
        default: return nil
        }
    }

    open override func insertNewline(_ sender: Any?) {
        if !hasMarkedText(), let edit = MarkdownCommands.insertNewline(in: string, selection: selectedRange()) {
            breakUndoCoalescing()
            apply(edit)
            return
        }
        super.insertNewline(sender)
    }

    // MARK: - Title

    /// Where text for `replacementRange` goes. Without one, text replaces the
    /// selection or the marked text, so this moves the selection off the title's
    /// mark. The mark never becomes part of the marked text.
    private func keepingTitleMark(_ replacementRange: NSRange) -> NSRange {
        guard hasTitle, let text = textStorage?.mutableString else { return replacementRange }
        // `NSTextView` counts this range from the start of the text, also while
        // there's marked text.
        if replacementRange.location != NSNotFound { return TitleLine.afterMark(replacementRange, in: text) }
        guard !hasMarkedText() else { return replacementRange }
        let selection = selectedRanges.map(\.rangeValue)
        let kept = selection.map { TitleLine.afterMark($0, in: text) }
        if kept != selection { setSelectedRanges(kept.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false) }
        return replacementRange
    }

    /// Checks a change that didn't come from typing or pasting, such as a deletion
    /// or Replace All. Returns false if it touches the title's mark; the rest of
    /// the change has then been made already.
    private func leavesTitleMark(_ ranges: [NSRange], _ replacements: [String]) -> Bool {
        // Undo and redo only go back to texts whose title was right.
        guard hasTitle, let text = textStorage?.mutableString,
              undoManager?.isUndoing != true, undoManager?.isRedoing != true
        else { return true }
        switch TitleLine.check(replacing: ranges, with: replacements, in: text) {
        case .allowed:
            return true
        case .changed(let edit):
            breakUndoCoalescing()
            apply(edit)
            breakUndoCoalescing()
            return false
        case .refused:
            return false
        }
    }

    // MARK: - Emoji picker

    open override func insertText(_ string: Any, replacementRange: NSRange) {
        isInsertingText = true
        super.insertText(string, replacementRange: keepingTitleMark(replacementRange))
        isInsertingText = false
        let inserted = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        emojiPicker?.didType(inserted)
    }

    open override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: keepingTitleMark(replacementRange))
        emojiPicker?.end()
    }

    open override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if let replacementStrings, !leavesTitleMark(affectedRanges.map(\.rangeValue), replacementStrings) { return false }
        let shouldChange = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        // Attribute-only changes (nil strings) leave the text alone.
        if shouldChange, replacementStrings != nil { isChangingText = true }
        return shouldChange
    }

    open override func didChangeText() {
        isChangingText = false
        hasUnreportedChange = false
        super.didChangeText()
        if !isInsertingText { emojiPicker?.refresh() }
    }

    open override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        var ranges = ranges
        if hasTitle, !hasMarkedText(), let text = textStorage?.mutableString {
            // A selection may include the title's mark, to copy it.
            ranges = ranges.map { $0.rangeValue.length > 0 ? $0 : NSValue(range: TitleLine.afterMark($0.rangeValue, in: text)) }
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !isEditingText { emojiPicker?.refresh() }
    }

    open override func doCommand(by selector: Selector) {
        if emojiPicker?.handle(selector) == true { return }
        if selector == #selector(cancelOperation(_:)), !hasMarkedText(), onEscape?() == true { return }
        super.doCommand(by: selector)
    }

    open override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { emojiPicker?.end() }
        return resigned
    }

    open override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        emojiPicker?.end()
    }

    // MARK: - Links

    open override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let url = linkURL(at: event) {
            NSWorkspace.shared.open(url)
            return
        }
        // This returns once the button is up. Other things go on meanwhile.
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
    }

    private func linkURL(at event: NSEvent) -> URL? {
        guard let window, let textStorage else { return nil }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        let index = characterIndex(for: screenPoint)
        guard index != NSNotFound, index < textStorage.length,
              let destination = textStorage.attribute(.markdownLinkDestination, at: index, effectiveRange: nil) as? String
        else { return nil }
        return LinkPolicy.openableURL(for: destination)
    }

    // MARK: - Pasteboard

    // Copy and drag out the Markdown source only, never the styled text.
    open override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    // Rich text converts to Markdown. Images and files aren't readable, so
    // they can't be pasted or dropped.
    open override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { PasteboardMarkdown.readableTypes }

    open override var acceptableDragTypes: [NSPasteboard.PasteboardType] { PasteboardMarkdown.readableTypes }

    open override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard PasteboardMarkdown.readableTypes.contains(type),
              let markdown = PasteboardMarkdown.markdown(from: pboard, type: type)
        else { return false }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return false }
        paste(markdown, over: range)
        return true
    }

    open override func pasteAsPlainText(_ sender: Any?) {
        guard let plain = NSPasteboard.general.string(forType: .string) else { return }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return }
        paste(plain, over: range)
    }

    private func paste(_ markdown: String, over range: NSRange) {
        if hasTitle, let text = textStorage?.mutableString {
            apply(TitleLine.paste(markdown, over: range, in: text))
        } else {
            let caret = range.location + (markdown as NSString).length
            apply(TextEdit(range: range, replacement: markdown, selection: NSRange(location: caret, length: 0)))
        }
    }
}
