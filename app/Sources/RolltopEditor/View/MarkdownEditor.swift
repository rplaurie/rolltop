import AppKit
import SwiftUI

/// Connects toolbar buttons and other UI to an editor's text view.
@MainActor
public final class MarkdownEditorController {
    /// The editor's text view, once it's on screen. For features that extend
    /// the editor, such as the emoji picker.
    public internal(set) weak var textView: MarkdownTextView?

    /// Called when the user presses Esc and the editor itself has no use for
    /// it, such as closing the emoji list. Returns whether it did something.
    public var onEscape: () -> Bool = { false }

    public init() {}

    /// Puts the keyboard focus in the text.
    public func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }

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

    public init(
        text: Binding<String>,
        style: EditorStyle = .standard,
        controller: MarkdownEditorController? = nil,
        takesFocus: Bool = false
    ) {
        _text = text
        self.style = style
        self.controller = controller
        self.takesFocus = takesFocus
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        textView.configure(style: style)
        textView.delegate = context.coordinator
        textView.string = text
        textView.textStorage.map { textView.styler?.restyleAll($0) }

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        controller?.textView = textView
        textView.onEscape = { [weak controller] in controller?.onEscape() ?? false }
        textView.takesFocusInWindow = takesFocus
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? MarkdownTextView else { return }
        controller?.textView = textView
        textView.setStyle(style)
        if textView.string != text, !textView.hasMarkedText() {
            let selection = textView.selectedRange()
            textView.emojiPicker?.end()
            textView.string = text
            let length = (text as NSString).length
            let location = min(selection.location, length)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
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
            guard let textView = notification.object as? NSTextView else { return }
            if text.wrappedValue != textView.string {
                text.wrappedValue = textView.string
            }
        }
    }
}
