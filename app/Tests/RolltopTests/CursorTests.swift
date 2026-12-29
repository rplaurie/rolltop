import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Whether the cursor can be seen, in a window that is open but off the screen.
@MainActor
@Suite(.serialized) struct CursorTests {
    private func open(_ text: String, _ style: EditorStyle) async throws -> (KeyWindow, MarkdownTextView) {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        textView.configure(style: style)
        #if DEBUG
        // In a debug build, TextKit stops at the first paragraph with `LongLineContentStorage`, and
        // then no cursor shows at all. These texts have no long lines.
        textView.textLayoutManager?.replace(NSTextContentStorage())
        textView.textStorage?.delegate = textView.styler
        #endif
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.documentView = textView
        textView.markdown = text
        let window = try await KeyWindow.open(Color.clear, width: 700, height: 500)
        window.contentView = EditorCanvas(scrollView: scrollView, textView: textView)
        window.makeFirstResponder(textView)
        try await window.settle()
        return (window, textView)
    }

    /// AppKit hides the cursor if it takes its row for one that isn't on screen.
    @Test(arguments: [("", "\n"), ("- ", "\n"), ("> ", "\n"), ("", "\nThe end")], [0.15, 1])
    func showsAfterReturnInANoteLongerThanTheWindow(_ kind: (mark: String, end: String), spacing: Double) async throws {
        let text = (1...45).map { "\(kind.mark)Line \($0)" }.joined(separator: "\n") + kind.end
        let (window, textView) = try await open(text, EditorStyle(textSize: 18, paragraphSpacing: spacing))
        defer { window.close() }
        textView.setSelectedRange((textView.string as NSString).range(of: "Line 45"))
        textView.moveRight(nil)
        textView.scrollRangeToVisible(textView.selectedRange())
        window.layoutIfNeeded()

        func expectCursor(_ comment: Comment, _ location: SourceLocation = #_sourceLocation) throws {
            // This is when AppKit hides it.
            window.layoutIfNeeded()
            let cursor = try #require(textView.subviews.first { $0 is NSTextInsertionIndicator }, sourceLocation: location)
            let onScreen = textView.firstRect(forCharacterRange: textView.selectedRange(), actualRange: nil)
            let place = textView.convert(window.convertFromScreen(onScreen), from: nil)
            #expect(!cursor.isHidden, comment, sourceLocation: location)
            #expect(abs(cursor.frame.minY - place.minY) < 1, comment, sourceLocation: location)
            #expect(textView.visibleRect.minY <= cursor.frame.minY && cursor.frame.maxY <= textView.visibleRect.maxY, comment, sourceLocation: location)
        }
        for number in 1...4 {
            textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try expectCursor("Return \(number)")
        }
        textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        try expectCursor("a letter")
        textView.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        try expectCursor("deleting it")
    }
}
