import AppKit

/// The editor's TextKit 2 text view. Its text storage holds the Markdown
/// source; styling is display attributes only.
///
/// Later features (the emoji picker, focus mode) can subclass it or reach it
/// through `MarkdownEditorController.textView`.
open class MarkdownTextView: NSTextView {
    /// Applies the live styling. Set by `MarkdownEditor`.
    var styler: MarkdownStyler? {
        didSet {
            textStorage?.delegate = styler
            applyStyle()
        }
    }

    public var editorStyle: EditorStyle {
        styler?.style ?? .standard
    }

    /// Configures a new text view for writing Markdown.
    func configure(style: EditorStyle) {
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
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        styler = MarkdownStyler(style: style)
    }

    func setStyle(_ style: EditorStyle) {
        guard let styler, styler.style != style else { return }
        styler.style = style
        applyStyle()
    }

    private func applyStyle() {
        guard let styler else { return }
        backgroundColor = styler.style.backgroundColor
        insertionPointColor = styler.style.textColor
        typingAttributes = styler.baseAttributes
        defaultParagraphStyle = styler.paragraphStyle
        if let textStorage { styler.restyleAll(textStorage) }
        updateTextContainerInset()
    }

    // MARK: - Layout

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTextContainerInset()
    }

    /// Centres a column about `columnWidth` characters wide.
    private func updateTextContainerInset() {
        let style = editorStyle
        let column = style.averageCharacterWidth * style.columnWidth + 2 * (textContainer?.lineFragmentPadding ?? 0)
        let horizontal = max(style.minimumHorizontalInset, ((bounds.width - column) / 2).rounded(.down))
        let inset = NSSize(width: horizontal, height: style.verticalInset)
        if textContainerInset != inset { textContainerInset = inset }
    }

    // MARK: - Commands

    /// Applies a toolbar or shortcut command to the current selection.
    public func perform(_ command: EditorCommand) {
        var suggestedURL: String?
        if command == .link {
            suggestedURL = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let edit = MarkdownCommands.edit(for: command, in: string, selection: selectedRange(), suggestedURL: suggestedURL) else {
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
        guard let textStorage, shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, let command = Self.command(for: event) {
            perform(command)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// ⌘B, ⌘I, ⌘K, ⌘1 to ⌘3 and ⌘0.
    static func command(for event: NSEvent) -> EditorCommand? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        switch key {
        case "b": return .bold
        case "i": return .italic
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

    // MARK: - Links

    open override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let url = linkURL(at: event) {
            NSWorkspace.shared.open(url)
            return
        }
        super.mouseDown(with: event)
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
        let caret = range.location + (markdown as NSString).length
        apply(TextEdit(range: range, replacement: markdown, selection: NSRange(location: caret, length: 0)))
        return true
    }

    open override func pasteAsPlainText(_ sender: Any?) {
        guard let plain = NSPasteboard.general.string(forType: .string) else { return }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return }
        apply(TextEdit(range: range, replacement: plain, selection: NSRange(location: range.location + (plain as NSString).length, length: 0)))
    }
}
