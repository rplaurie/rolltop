import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Drives the SwiftUI editor in a window that is never shown.
@MainActor
@Suite struct MarkdownEditorUndo {
    final class Document {
        var text: String
        init(_ text: String) { self.text = text }
    }

    private func show(_ document: Document, in window: NSWindow) throws -> MarkdownTextView {
        let controller = MarkdownEditorController()
        let editor = MarkdownEditor(text: Binding { document.text } set: { document.text = $0 }, controller: controller)
        let view = NSHostingView(rootView: editor)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return try #require(controller.textView)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func undoReachesTheBinding() throws {
        let document = Document("one")
        let textView = try show(document, in: makeWindow())
        textView.insertText(" two", replacementRange: NSRange(location: 3, length: 0))
        #expect(document.text == "one two")
        textView.undoManager?.undo()
        #expect(textView.string == "one")
        #expect(document.text == "one")
        textView.undoManager?.redo()
        #expect(document.text == "one two")

        textView.setSelectedRange(NSRange(location: 0, length: 3))
        textView.perform(.bold)
        #expect(document.text == "**one** two")
        textView.undoManager?.undo()
        #expect(document.text == "one two")
    }

    @Test func undoDoesNotReachAnotherDocument() throws {
        let window = makeWindow()
        let first = Document("one")
        try show(first, in: window).insertText(" two", replacementRange: NSRange(location: 3, length: 0))
        let second = Document("other")
        let textView = try show(second, in: window)
        #expect(textView.undoManager?.canUndo == false)
        #expect(window.undoManager?.canUndo != true)
        textView.undoManager?.undo()
        #expect(first.text == "one two")
        #expect(second.text == "other")
    }
}
