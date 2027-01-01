import AppKit
import SwiftUI

/// Connects toolbar buttons and other UI to an editor's text view.
@MainActor
@Observable
public final class MarkdownEditorController {
    /// The editor's text view, once it's on screen. For features that extend
    /// the editor, such as the emoji picker.
    @ObservationIgnored public internal(set) weak var textView: MarkdownTextView? {
        didSet {
            guard textView !== oldValue else { return }
            oldValue?.onFormattingChange = nil
            textView?.onFormattingChange = { [weak self] in
                // Most keys and clicks don't change it.
                if self?.formatting != $0 { self?.formatting = $0 }
            }
        }
    }

    /// What is on at the cursor.
    public private(set) var formatting = EditorFormatting()

    /// Called when the user presses Esc and the editor itself has no use for
    /// it, such as closing the emoji list. Returns whether it did something.
    @ObservationIgnored public var onEscape: () -> Bool = { false }

    /// Called for Shift-Tab where there is nothing to move to the left. Returns whether it put the
    /// focus somewhere else.
    @ObservationIgnored public var onBacktab: () -> Bool = { false }

    public init() {}

    /// Puts the keyboard focus in the text.
    public func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }

    /// Replaces the text with one that changed outside the editor, on another Mac or in another
    /// window. This doesn't set the text binding. If the result is `.done`, change the
    /// text behind the binding before anything else happens.
    public func replaceText(_ old: String, with new: String, from origin: TextOrigin = .anotherMac) -> TextReplacement {
        textView?.replaceText(old, with: new, from: origin) ?? .notShown
    }

    /// Ends what an input method has begun in the text, and keeps and reports what there is of it.
    /// Call this before the text is saved for the last time, or changed in another window.
    public func finishComposing() { textView?.finishComposing() }

    /// Applies a formatting command to the editor's selection.
    public func perform(_ command: EditorCommand) {
        focus()
        textView?.perform(command)
    }
}

/// A Markdown editor bound to a `String`. The string is always the Markdown
/// source.
///
/// Each editor has its own undo stack. To show another document, give the view
/// a new `id`, so the new document starts with an empty one.
public struct MarkdownEditor: NSViewRepresentable {
    @Binding public var text: String
    public var style: EditorStyle
    public var controller: MarkdownEditorController?
    /// Whether a new editor takes the keyboard focus when it appears.
    public var takesFocus: Bool
    /// Whether the first line is a title, which is always a level 1 heading. Text
    /// without one is shown with it straight away, but `text` only changes with
    /// the first edit.
    public var hasTitle: Bool
    /// Whether the text can be changed. If not, it can still be selected and copied.
    public var isEditable: Bool
    /// How much of the bottom is under something else. The end of the text can be scrolled past it.
    public var bottomRoom: CGFloat
    /// Where the text column goes in the window. Nil centres it in the editor.
    public var placement: EditorPlacement?

    public init(
        text: Binding<String>,
        style: EditorStyle = .standard,
        controller: MarkdownEditorController? = nil,
        takesFocus: Bool = false,
        hasTitle: Bool = false,
        isEditable: Bool = true,
        bottomRoom: CGFloat = 0,
        placement: EditorPlacement? = nil
    ) {
        _text = text
        self.style = style
        self.controller = controller
        self.takesFocus = takesFocus
        self.hasTitle = hasTitle
        self.isEditable = isEditable
        self.bottomRoom = bottomRoom
        self.placement = placement
    }

    private var shownText: String { hasTitle ? TitleLine.added(to: text) : text }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    public func makeNSView(context: Context) -> EditorCanvas {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        textView.configure(style: style)
        textView.delegate = context.coordinator
        textView.hasTitle = hasTitle
        textView.isEditable = isEditable
        textView.spellingChecks.spelling = context.environment.spelling
        let scrollView = EditorScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        if bottomRoom > 0 { scrollView.automaticallyAdjustsContentInsets = false }
        scrollView.documentView = textView
        // Only now, because AppKit lays out all the text there is when the scroll view gets it.
        textView.markdown = shownText
        context.coordinator.shownText = shownText
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        controller?.textView = textView
        textView.onEscape = { [weak controller] in controller?.onEscape() ?? false }
        textView.onBacktab = { [weak controller] in controller?.onBacktab() ?? false }
        textView.takesFocusInWindow = takesFocus
        return EditorCanvas(scrollView: scrollView, textView: textView)
    }

    public func updateNSView(_ canvas: EditorCanvas, context: Context) {
        context.coordinator.text = $text
        let textView = canvas.textView
        controller?.textView = textView
        textView.setStyle(style)
        textView.spellingChecks.spelling = context.environment.spelling
        let text = shownText
        // This runs with every key, so it must not read the whole text from the text view.
        if !text.isIdentical(to: context.coordinator.shownText), !textView.hasMarkedText(), !textView.shows(text) {
            let selection = textView.selectedRange()
            textView.emojiPicker?.end()
            textView.markdown = text
            context.coordinator.shownText = text
            let length = textView.document.shownLength
            let location = min(selection.location, length)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
        if canvas.scrollView.contentInsets.bottom != bottomRoom, !canvas.scrollView.automaticallyAdjustsContentInsets {
            canvas.scrollView.contentInsets.bottom = bottomRoom
        }
        canvas.place(placement)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        /// What the text view shows, as one of Swift's own strings. After an edit it's the
        /// very string that the binding got, so comparing the two takes no time.
        var shownText = ""
        /// The editor's own undo stack. By default a text view uses its
        /// window's, so undo would reach into a previously shown document.
        private let undoManager = UndoManager()

        init(text: Binding<String>) {
            self.text = text
        }

        public func undoManager(for view: NSTextView) -> UndoManager? {
            undoManager
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? MarkdownTextView else { return }
            shownText = textView.nativeText
            if !textView.isTakingInText, !shownText.isIdentical(to: text.wrappedValue) { text.wrappedValue = shownText }
        }
    }
}
