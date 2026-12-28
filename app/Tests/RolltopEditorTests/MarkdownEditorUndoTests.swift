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

    @Test func underliningIsOneUndoStep() throws {
        // A selection, several lines, joined underlines, and off again.
        for (before, after) in [
            ("one", "<u>one</u>"), ("one\n- two", "<u>one</u>\n- <u>two</u>"),
            ("a <u>b</u> c", "<u>a b c</u>"), ("<u>one</u>", "one"),
        ] {
            let document = Document(before)
            let textView = try show(document, in: makeWindow())
            RunLoop.main.run(until: Date())
            textView.setSelectedRange(NSRange(location: 0, length: (before as NSString).length))
            textView.perform(.underline)
            RunLoop.main.run(until: Date())
            #expect(document.text == after)
            textView.undoManager?.undo()
            #expect(document.text == before)
            #expect(textView.undoManager?.canUndo == false)
            textView.undoManager?.redo()
            #expect(document.text == after)
        }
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

    @Test func changingTheStyleKeepsTheTextAndUndo() throws {
        let document = Document("one **two**")
        let window = makeWindow()
        let controller = MarkdownEditorController()
        var changes = 0
        func editor(_ style: EditorStyle) -> MarkdownEditor {
            MarkdownEditor(
                text: Binding { document.text } set: { document.text = $0; changes += 1 },
                style: style,
                controller: controller
            )
        }
        let view = NSHostingView(rootView: editor(.standard))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let textView = try #require(controller.textView)
        let undoManager = try #require(textView.undoManager)
        func font(at index: Int) -> NSFont? { textView.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont }

        textView.insertText(" three", replacementRange: NSRange(location: 11, length: 0))
        textView.setSelectedRange(NSRange(location: 4, length: 3))
        RunLoop.main.run(until: Date())
        #expect(changes == 1)

        // A new font and size, and then both themes.
        view.rootView = editor(EditorStyle(typeface: .plexMono, textSize: 22))
        view.layoutSubtreeIfNeeded()
        for theme in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: theme)
            view.layoutSubtreeIfNeeded()
        }
        RunLoop.main.run(until: Date())
        #expect(controller.textView === textView)
        #expect(font(at: 0) == EditorFont.plexMono.font(.regular, size: 22))
        #expect(font(at: 6) == EditorFont.plexMono.font(.bold, size: 22))
        #expect(textView.string == "one **two** three")
        #expect(textView.selectedRange() == NSRange(location: 4, length: 3))
        #expect(changes == 1)

        // Undo goes back over the typing, not the style.
        undoManager.undo()
        #expect(document.text == "one **two**")
        #expect(!undoManager.canUndo)
        undoManager.redo()
        #expect(document.text == "one **two** three")
        // Restored text gets the current font, not the one it was typed in.
        #expect(font(at: 13) == EditorFont.plexMono.font(.regular, size: 22))
    }
}
