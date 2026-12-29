import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Drives the emoji picker through the real text view, in a window that's
/// never shown.
@MainActor
@Suite struct EmojiTextViewBehaviour {
    @MainActor
    private final class Editor {
        var saved = ""
        let undoManager = UndoManager()
        let coordinator: Delegate
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)

        final class Delegate: NSObject, NSTextViewDelegate {
            let undoManager: UndoManager
            var onChange: (String) -> Void = { _ in }
            init(undoManager: UndoManager) { self.undoManager = undoManager }
            func undoManager(for view: NSTextView) -> UndoManager? { undoManager }
            func textDidChange(_ notification: Notification) { onChange((notification.object as! MarkdownTextView).markdown) }
        }

        init(_ text: String = "") {
            coordinator = Delegate(undoManager: undoManager)
            window.isReleasedWhenClosed = false
            textView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            textView.configure(style: .standard)
            textView.delegate = coordinator
            textView.markdown = text
            window.contentView?.addSubview(textView)
            window.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: textView.document.shownLength, length: 0))
            coordinator.onChange = { [unowned self] in saved = $0 }
        }

        /// Runs `body` as one event: the undo manager closes its group when
        /// the run loop turns, as in the app.
        func event(_ body: () -> Void) {
            body()
            RunLoop.main.run(until: Date())
        }

        func type(_ text: String) {
            for character in text {
                event { textView.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
        }

        func press(_ selector: Selector) {
            event { textView.doCommand(by: selector) }
        }

        var isOpen: Bool { textView.emojiPicker?.picker.isOpen == true }
        var popover: NSWindow? { window.childWindows?.first }
    }

    private let enter = #selector(NSResponder.insertNewline(_:))
    private let tab = #selector(NSResponder.insertTab(_:))
    private let up = #selector(NSResponder.moveUp(_:))
    private let down = #selector(NSResponder.moveDown(_:))
    private let escape = #selector(NSResponder.cancelOperation(_:))

    @Test func enterAndTabInsert() {
        for key in [enter, tab] {
            let editor = Editor("- ")
            editor.type("hi :wink")
            #expect(editor.isOpen)
            editor.press(key)
            #expect(editor.textView.markdown == "- hi 😉")
            #expect(editor.saved == "- hi 😉")
            #expect(editor.textView.selectedRange() == NSRange(location: 5, length: 0))
            #expect(!editor.isOpen)
            #expect(editor.popover == nil)
        }
    }

    @Test func escapeClosesTheListBeforeAnythingElse() {
        let editor = Editor("")
        var escapes = 0
        editor.textView.onEscape = { escapes += 1; return true }
        editor.type(":wink")
        #expect(editor.isOpen)
        editor.press(escape)
        #expect(!editor.isOpen)
        #expect(escapes == 0)
        editor.press(escape)
        #expect(escapes == 1)
        #expect(editor.textView.markdown == ":wink")
    }

    @Test func arrowsChoose() throws {
        let editor = Editor("first line\n")
        editor.type(":smi")
        let caret = editor.textView.selectedRange()
        let matches = try #require(editor.textView.emojiPicker?.picker.matches)
        editor.press(down)
        editor.press(down)
        editor.press(up)
        #expect(editor.textView.selectedRange() == caret)
        editor.press(enter)
        #expect(editor.textView.markdown == "first line\n" + matches[1].emoji)
    }

    @Test func keysWorkNormallyWhenClosed() {
        let editor = Editor("- one")
        editor.press(enter)
        #expect(editor.textView.markdown == "- one\n- ")
        editor.type(":wi")
        editor.press(escape)
        #expect(!editor.isOpen)
        #expect(editor.popover == nil)
        #expect(editor.textView.markdown == "- one\n- :wi")
        editor.type("n")
        #expect(!editor.isOpen)
        editor.press(enter)
        #expect(editor.textView.markdown == "- one\n- :win\n- ")
    }

    @Test func closingColonReplaces() {
        let editor = Editor()
        editor.type("a :wink:")
        #expect(editor.textView.markdown == "a 😉")
        #expect(editor.saved == "a 😉")
        editor.type(" :nonsense: 10:30:")
        #expect(editor.textView.markdown == "a 😉 :nonsense: 10:30:")
    }

    @Test func insertingIsOneUndoStep() {
        let editor = Editor()
        editor.type("a :wink")
        editor.press(tab)
        editor.type(" b")
        editor.event { editor.undoManager.undo() }
        #expect(editor.textView.markdown == "a 😉")
        editor.event { editor.undoManager.undo() }
        #expect(editor.textView.markdown == "a :wink")
        #expect(editor.saved == "a :wink")
        #expect(!editor.isOpen)
        editor.event { editor.undoManager.redo() }
        #expect(editor.textView.markdown == "a 😉")
    }

    @Test func undoingAClosingColonKeepsTheCode() {
        let editor = Editor()
        editor.type("a :wink:")
        editor.event { editor.undoManager.undo() }
        #expect(editor.textView.markdown == "a :wink:")
    }

    @Test func restylesTheLine() {
        let editor = Editor()
        editor.type("# :wink:")
        let font = editor.textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == EditorStyle.standard.headingFont(level: 1).pointSize)
        #expect(editor.textView.markdown == "# 😉")
    }

    @Test func notDuringComposition() {
        let editor = Editor()
        editor.type(":wi")
        #expect(editor.isOpen)
        editor.textView.setMarkedText("nk", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.textView.hasMarkedText())
        #expect(!editor.isOpen)
        #expect(editor.popover == nil)
    }

    @Test func pasteDoesNotOpen() {
        let editor = Editor()
        editor.event {
            editor.textView.apply(TextEdit(range: NSRange(location: 0, length: 0), replacement: ":wink", selection: NSRange(location: 5, length: 0)))
        }
        #expect(!editor.isOpen)
    }

    @Test func movingTheCaretAwayCloses() {
        let editor = Editor("hello ")
        editor.type(":wi")
        editor.textView.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(!editor.isOpen)
        #expect(editor.popover == nil)
    }

    @Test func losingFocusCloses() {
        let editor = Editor()
        editor.type(":wi")
        editor.window.makeFirstResponder(nil)
        #expect(!editor.isOpen)
    }

    @Test func backspaceUpdatesTheMatches() {
        let editor = Editor()
        editor.type(":winq")
        #expect(!editor.isOpen)
        editor.press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.isOpen)
        editor.press(#selector(NSResponder.deleteBackward(_:)))
        editor.press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.textView.markdown == ":w")
        #expect(!editor.isOpen)
    }

    @Test func turnsOffPredictionsOnlyWhileActive() {
        let editor = Editor()
        editor.textView.inlinePredictionType = .yes
        editor.type(":wi")
        #expect(editor.textView.inlinePredictionType == .no)
        editor.press(enter)
        #expect(editor.textView.inlinePredictionType == .yes)
    }
}
