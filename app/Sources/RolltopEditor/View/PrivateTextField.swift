import AppKit
import SwiftUI

/// Puts the keyboard focus in a `PrivateTextField`.
@MainActor
public final class PrivateTextFieldController {
    /// Once it's on screen.
    public internal(set) weak var textView: PrivateTextView?

    public init() {}

    public func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }
}

/// A text without a box around it, in the font of the letter below it, as high as its lines. For
/// names and addresses: macOS can't learn, suggest or change anything in it.
public struct PrivateTextField: NSViewRepresentable {
    /// Where a key takes the focus. Return whether it went there.
    public struct Keys {
        /// Esc.
        var escape: () -> Bool
        /// Tab, and Return in a field with one line.
        var next: () -> Bool
        /// Shift-Tab.
        var previous: () -> Bool
        /// The up and down arrows, with -1 and 1, for a list below the field. Return whether there is one.
        var move: (Int) -> Bool
        /// Return in a field with one line, if it does something else than Tab.
        var submit: (() -> Bool)?

        public init(
            escape: @escaping () -> Bool, next: @escaping () -> Bool, previous: @escaping () -> Bool,
            move: @escaping (Int) -> Bool = { _ in false }, submit: (() -> Bool)? = nil
        ) {
            (self.escape, self.next, self.previous, self.move, self.submit) = (escape, next, previous, move, submit)
        }
    }

    /// What VoiceOver calls the field. Also the placeholder, if that isn't another one.
    let label: String
    let placeholder: String
    @Binding var text: String
    let style: EditorStyle
    let controller: PrivateTextFieldController
    let hasSeveralLines: Bool
    let takesFocus: Bool
    let isEditable: Bool
    /// What is wrong with the text, for VoiceOver.
    let failure: String?
    let keys: Keys
    /// Called when the focus comes to the field or leaves it.
    let onFocusChange: (Bool) -> Void
    /// Called when the focus leaves the field after a change.
    let onEndEditing: () -> Void

    public init(
        _ label: String, placeholder: String? = nil, text: Binding<String>, style: EditorStyle, controller: PrivateTextFieldController,
        hasSeveralLines: Bool = false, takesFocus: Bool = false, isEditable: Bool = true, failure: String? = nil,
        keys: Keys, onFocusChange: @escaping (Bool) -> Void = { _ in }, onEndEditing: @escaping () -> Void = {}
    ) {
        self.label = label
        self.placeholder = placeholder ?? label
        _text = text
        self.style = style
        self.controller = controller
        self.hasSeveralLines = hasSeveralLines
        self.takesFocus = takesFocus
        self.isEditable = isEditable
        self.failure = failure
        self.keys = keys
        self.onFocusChange = onFocusChange
        self.onEndEditing = onEndEditing
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    public func makeNSView(context: Context) -> PrivateTextView {
        let view = PrivateTextView(usingTextLayoutManager: true)
        view.configure(label: label, hasSeveralLines: hasSeveralLines)
        view.delegate = context.coordinator
        view.takesFocusInWindow = takesFocus
        update(view)
        return view
    }

    public func updateNSView(_ view: PrivateTextView, context: Context) {
        context.coordinator.field = self
        update(view)
    }

    private func update(_ view: PrivateTextView) {
        controller.textView = view
        view.keys = keys
        view.onFocusChange = onFocusChange
        view.setPlaceholder(placeholder)
        view.setStyle(style)
        if view.isEditable != isEditable { view.isEditable = isEditable }
        view.setAccessibilityHelp(failure)
        if view.string != text { view.replaceAll(with: text) }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: PrivateTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var field: PrivateTextField
        /// Its own, because the window's would also undo what was typed elsewhere.
        private let undoManager = UndoManager()

        init(_ field: PrivateTextField) {
            self.field = field
            super.init()
            // AppKit doesn't say that these have changed the text.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(didUndo), name: name, object: undoManager)
            }
        }

        public func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        @objc private func didUndo() { field.controller.textView?.didChangeText() }

        public func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? PrivateTextView else { return }
            let text = view.string
            if text != field.text { field.text = text }
        }

        /// AppKit says this only if something was changed.
        public func textDidEndEditing(_ notification: Notification) { field.onEndEditing() }
    }
}

/// The text view of a `PrivateTextField`.
///
/// macOS can turn on most of its help with writing for all text views at once, or from a menu. So
/// this doesn't only turn it off, but says that it is off whatever anyone sets.
public final class PrivateTextView: NSTextView {
    /// More than any name or address has. It keeps a paste by mistake from holding up the app.
    static let maximumLength = 4000

    private var placeholderText = ""
    private var hasSeveralLines = false
    private var style: EditorStyle?
    var keys: PrivateTextField.Keys?
    var onFocusChange: (Bool) -> Void = { _ in }
    /// Whether to take the keyboard focus on entering a window.
    var takesFocusInWindow = false

    func configure(label: String, hasSeveralLines: Bool) {
        self.hasSeveralLines = hasSeveralLines
        isRichText = false
        importsGraphics = false
        drawsBackground = false
        allowsUndo = true
        usesFindBar = false
        usesFontPanel = false
        usesRuler = false
        // Nothing may fill it in or remember it.
        contentType = nil
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        writingToolsBehavior = .none
        enabledTextCheckingTypes = 0
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        setAccessibilityLabel(label)
    }

    func setPlaceholder(_ text: String) {
        guard text != placeholderText else { return }
        placeholderText = text
        setAccessibilityPlaceholderValue(text)
        needsDisplay = true
    }

    // MARK: What macOS must not do

    public override var isContinuousSpellCheckingEnabled: Bool { get { false } set {} }
    public override var isGrammarCheckingEnabled: Bool { get { false } set {} }
    public override var isAutomaticSpellingCorrectionEnabled: Bool { get { false } set {} }
    public override var isAutomaticTextReplacementEnabled: Bool { get { false } set {} }
    public override var isAutomaticTextCompletionEnabled: Bool { get { false } set {} }
    public override var isAutomaticQuoteSubstitutionEnabled: Bool { get { false } set {} }
    public override var isAutomaticDashSubstitutionEnabled: Bool { get { false } set {} }
    public override var isAutomaticLinkDetectionEnabled: Bool { get { false } set {} }
    public override var isAutomaticDataDetectionEnabled: Bool { get { false } set {} }
    public override var smartInsertDeleteEnabled: Bool { get { false } set {} }

    /// Their panels and menus could save a word of the address outside the vault, or change it.
    private static let unwanted: Set<Selector> = [
        #selector(showGuessPanel(_:)), #selector(checkSpelling(_:)), #selector(changeSpelling(_:)), #selector(ignoreSpelling(_:)),
        #selector(toggleContinuousSpellChecking(_:)), #selector(toggleGrammarChecking(_:)),
        #selector(toggleAutomaticSpellingCorrection(_:)), #selector(toggleAutomaticTextReplacement(_:)),
        #selector(toggleAutomaticTextCompletion(_:)), #selector(toggleAutomaticQuoteSubstitution(_:)),
        #selector(toggleAutomaticDashSubstitution(_:)), #selector(toggleAutomaticLinkDetection(_:)),
        #selector(toggleAutomaticDataDetection(_:)), #selector(toggleSmartInsertDelete(_:)),
        #selector(orderFrontSubstitutionsPanel(_:)), #selector(checkTextInDocument(_:)), #selector(checkTextInSelection(_:)),
    ]

    public override func showGuessPanel(_ sender: Any?) {}
    public override func checkSpelling(_ sender: Any?) {}
    public override func checkTextInDocument(_ sender: Any?) {}
    public override func checkTextInSelection(_ sender: Any?) {}
    public override func orderFrontSubstitutionsPanel(_ sender: Any?) {}
    /// The list of words that F5 opens.
    public override func complete(_ sender: Any?) {}

    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let action = item.action, Self.unwanted.contains(action) { return false }
        return super.validateUserInterfaceItem(item)
    }

    /// Only what can be done with the text itself.
    public override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.allowsContextMenuPlugIns = false
        for (title, action) in [("Cut", #selector(cut(_:))), ("Copy", #selector(copy(_:))), ("Paste", #selector(paste(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        return menu
    }

    // MARK: Plain text

    public override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    public override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }

    public override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let text = pasteboard.string(forType: .string) else { return false }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return false }
        // It would begin or end the address with an empty line.
        insertText(text.trimmingCharacters(in: .newlines), replacementRange: range)
        return true
    }

    public override func insertText(_ string: Any, replacementRange: NSRange) {
        let typed = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let text = typed.split(omittingEmptySubsequences: false) { $0.isNewline }.joined(separator: hasSeveralLines ? "\n" : " ")
        let replaced = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        guard (textStorage?.length ?? 0) - replaced.length + text.utf16.count <= Self.maximumLength else { return NSSound.beep() }
        super.insertText(text, replacementRange: replacementRange)
    }

    /// Shows a text that wasn't typed. What was there before can't be brought back.
    func replaceAll(with text: String) {
        string = text
        undoManager?.removeAllActions()
        needsDisplay = true
    }

    // MARK: Keys

    public override func doCommand(by selector: Selector) {
        guard !hasMarkedText() else { return super.doCommand(by: selector) }
        let isHandled = switch selector {
        case #selector(cancelOperation(_:)): keys?.escape()
        case #selector(insertTab(_:)): keys?.next()
        case #selector(insertBacktab(_:)): keys?.previous()
        case #selector(insertNewline(_:)), #selector(insertLineBreak(_:)), #selector(insertNewlineIgnoringFieldEditor(_:)):
            hasSeveralLines ? false : keys.map { ($0.submit ?? $0.next)() }
        case #selector(moveUp(_:)): keys?.move(-1)
        case #selector(moveDown(_:)): keys?.move(1)
        default: false
        }
        if isHandled == true { return }
        switch selector {
        case #selector(insertTab(_:)), #selector(insertTabIgnoringFieldEditor(_:)): window?.selectNextKeyView(self)
        case #selector(insertBacktab(_:)): window?.selectPreviousKeyView(self)
        default: super.doCommand(by: selector)
        }
    }

    public override func becomeFirstResponder() -> Bool {
        let isFocused = super.becomeFirstResponder()
        if isFocused { onFocusChange(true) }
        return isFocused
    }

    public override func resignFirstResponder() -> Bool {
        let hasLeft = super.resignFirstResponder()
        if hasLeft { onFocusChange(false) }
        return hasLeft
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if takesFocusInWindow, let window {
            takesFocusInWindow = false
            window.makeFirstResponder(self)
        }
    }

    // MARK: Layout

    func setStyle(_ style: EditorStyle) {
        guard style != self.style else { return }
        self.style = style
        let paragraph = style.addressParagraph
        defaultParagraphStyle = paragraph
        insertionPointColor = style.textColor
        font = style.bodyFont
        textColor = style.textColor
        typingAttributes = [.font: style.bodyFont, .foregroundColor: style.textColor, .paragraphStyle: paragraph]
        if let textStorage {
            textStorage.setAttributes(typingAttributes, range: NSRange(location: 0, length: textStorage.length))
        }
        needsDisplay = true
    }

    /// With more lines than fit above the letter, a new one has room only after this.
    public override func setFrameSize(_ newSize: NSSize) {
        let isHigher = newSize.height > frame.height
        super.setFrameSize(newSize)
        if isHigher, window?.firstResponder === self {
            DispatchQueue.main.async { self.scrollRangeToVisible(self.selectedRange()) }
        }
    }

    /// AppKit's own only scrolls a text view that a scroll view has as its document.
    public override func scrollRangeToVisible(_ range: NSRange) {
        guard let textLayoutManager, let content = textLayoutManager.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length), let place = NSTextRange(location: start, end: end)
        else { return }
        var lines = CGRect.null
        textLayoutManager.enumerateTextSegments(in: place, type: .standard) { _, line, _, _ in
            lines = lines.union(line)
            return true
        }
        if !lines.isNull { scrollToVisible(lines.insetBy(dx: -1, dy: 0)) }
    }

    /// Lays out the text for a width. The view gets that width right after this.
    func height(forWidth width: CGFloat) -> CGFloat {
        guard let textContainer, let textLayoutManager else { return 0 }
        if textContainer.size.width != width { textContainer.size.width = width }
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        let line = placeholder.size().height
        return max(textLayoutManager.usageBoundsForTextContainer.height, line).rounded(.up)
    }

    private var placeholder: NSAttributedString {
        var attributes = typingAttributes
        attributes[.foregroundColor] = style?.syntaxColor
        return NSAttributedString(string: placeholderText, attributes: attributes)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if (textStorage?.length ?? 0) == 0 { placeholder.draw(at: .zero) }
    }

    /// The placeholder comes and goes.
    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}

extension EditorStyle {
    /// Closer than the lines of a text, as on an envelope.
    var addressParagraph: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = lineHeightMultiple * min(1, 1.4 / lineHeight)
        return paragraph
    }

    /// From the top of a line of an address to where its letters stand.
    public var addressBaseline: CGFloat {
        NSAttributedString(string: "x", attributes: [.font: bodyFont, .paragraphStyle: addressParagraph]).size().height + bodyFont.descender
    }
}
