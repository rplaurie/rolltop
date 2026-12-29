import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Edits the title line through the real editor, in a window that's never shown.
@MainActor
@Suite struct TitleTextViewBehaviour {
    @MainActor
    private final class Editor {
        @MainActor
        private final class Document {
            var text: String
            var changes = 0
            init(_ text: String) { self.text = text }
        }

        private let document: Document
        let controller = MarkdownEditorController()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let textView: MarkdownTextView
        private let host: NSHostingView<MarkdownEditor>

        init(_ text: String) throws {
            document = Document(text)
            host = NSHostingView(rootView: MarkdownEditor(
                text: Binding { [document] in document.text } set: { [document] in document.text = $0; document.changes += 1 },
                controller: controller, takesFocus: true, hasTitle: true
            ))
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            textView = try #require(controller.textView)
            RunLoop.main.run(until: Date())
        }

        var saved: String { document.text }
        var changes: Int { document.changes }
        var text: String { textView.markdown }
        var caret: Int? { textView.selectedRange().length == 0 ? textView.selectedRange().location : nil }

        func select(_ location: Int, _ length: Int = 0) {
            textView.setSelectedRange(NSRange(location: location, length: length))
        }

        /// Runs `body` as one event: the undo manager closes its group when the
        /// run loop turns, as in the app.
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

        func paste(_ text: String) {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            event { _ = textView.readSelection(from: pasteboard, type: .string) }
        }

        func undo() { event { textView.undoManager?.undo() } }
        func redo() { event { textView.undoManager?.redo() } }

        func font(at index: Int) -> NSFont? {
            textView.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont
        }

        /// The caret's place at `location`.
        func caretRect(at location: Int) -> NSRect {
            textView.textLayoutManager?.ensureLayout(for: textView.textLayoutManager!.documentRange)
            return textView.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
        }
    }

    private let titleFont = EditorStyle.standard.headingFont(level: 1)
    private let backspace = #selector(NSResponder.deleteBackward(_:))
    private let enter = #selector(NSResponder.insertNewline(_:))

    /// Undo restores `before` in one step, and redo restores the result.
    private func expectOneUndoStep(_ editor: Editor, from before: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let after = editor.text
        editor.undo()
        #expect(editor.text == before, sourceLocation: sourceLocation)
        #expect(editor.saved == before, sourceLocation: sourceLocation)
        #expect(editor.textView.undoManager?.canUndo == false, sourceLocation: sourceLocation)
        editor.redo()
        #expect(editor.text == after, sourceLocation: sourceLocation)
        #expect(editor.saved == after, sourceLocation: sourceLocation)
    }

    // MARK: Showing a note

    @Test func aNewNoteStartsInAnEmptyTitle() throws {
        let editor = try Editor("")
        #expect(editor.text == "# ")
        #expect(editor.caret == 0)
        #expect(editor.window.firstResponder === editor.textView)
        #expect(editor.font(at: 0) == titleFont)
        #expect(editor.changes == 0)

        let emptyCaret = editor.caretRect(at: 0)
        editor.type("T")
        #expect(editor.saved == "# T")
        #expect(editor.font(at: 0) == titleFont)
        #expect(editor.caretRect(at: 0).minY == emptyCaret.minY)
        #expect(editor.caretRect(at: 0).height == emptyCaret.height)
        #expect(emptyCaret.height > EditorStyle.standard.textSize * EditorStyle.standard.lineHeight)
    }

    @Test func anOldNoteShowsATitleButChangesWithTheFirstEdit() throws {
        let editor = try Editor("- Old\nBody")
        #expect(editor.text == "# Old\nBody")
        #expect(editor.font(at: 3) == titleFont)
        editor.press(#selector(NSResponder.selectAll(_:)))
        editor.press(#selector(NSResponder.moveToBeginningOfDocument(_:)))
        editor.press(backspace)
        editor.event { editor.controller.perform(.bulletList) }
        #expect(editor.changes == 0)
        #expect(editor.saved == "- Old\nBody")

        editor.select(8)
        editor.type("!")
        #expect(editor.saved == "# Old\nBody!")
    }

    // MARK: Typing

    @Test func enterMovesToBodyText() throws {
        let editor = try Editor("")
        editor.type("Title")
        editor.press(enter)
        let emptyLine = editor.caretRect(at: 6)
        editor.type("b")
        #expect(editor.saved == "# Title\nb")
        #expect(editor.font(at: 6) == EditorStyle.standard.bodyFont)
        // The caret doesn't jump when the first letter comes.
        let typedLine = editor.caretRect(at: 6)
        #expect(emptyLine.minY == typedLine.minY)
        #expect(emptyLine.height == typedLine.height)
    }

    @Test func enterInTheTitleSplitsIt() throws {
        let editor = try Editor("# Title")
        editor.select(2)
        editor.press(enter)
        #expect(editor.text == "# Ti\ntle")
        expectOneUndoStep(editor, from: "# Title")
        editor.select(0)
        editor.press(enter)
        #expect(editor.text == "# \nTi\ntle")
    }

    @Test func theCaretGoesOnlyWhereTextIs() throws {
        let editor = try Editor("# Title\nBody")
        editor.select(1)
        for _ in 0..<2 { editor.press(#selector(NSResponder.moveLeft(_:))) }
        #expect(editor.caret == 0)
        editor.press(#selector(NSResponder.moveRight(_:)))
        #expect(editor.caret == 1)
        editor.press(#selector(NSResponder.moveToBeginningOfLine(_:)))
        #expect(editor.caret == 0)
        editor.select(6)
        editor.press(#selector(NSResponder.moveUp(_:)))
        #expect(editor.caret == 0)
        editor.press(#selector(NSResponder.selectAll(_:)))
        #expect(editor.textView.selectedRange() == NSRange(location: 0, length: 10))
    }

    @Test func typingOverEverythingKeepsTheTitle() throws {
        let editor = try Editor("# Title\nBody")
        editor.select(0, 10)
        editor.type("- x")
        #expect(editor.saved == "# - x")
        #expect(editor.font(at: 2) == titleFont)
        #expect(editor.caret == 3)
        expectOneUndoStep(editor, from: "# Title\nBody")
    }

    @Test func typingMarksInTheTitleKeepsTheLevel() throws {
        for typed in ["# ", "## a", "- a", "1. a"] {
            let editor = try Editor("")
            editor.type(typed)
            #expect(editor.saved == "# " + typed)
            #expect(MarkdownParser.parse(editor.text)[0].heading?.level == 1)
        }
    }

    // MARK: Deleting

    @Test func deletingStopsAtTheMark() throws {
        let editor = try Editor("# ab")
        editor.select(2)
        for _ in 0..<4 { editor.press(backspace) }
        #expect(editor.saved == "# ")
        #expect(editor.caret == 0)
        editor.type("c")
        #expect(editor.font(at: 0) == titleFont)
        while editor.textView.undoManager?.canUndo == true { editor.undo() }
        #expect(editor.text == "# ab")
    }

    @Test(arguments: [
        #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)),
        #selector(NSText.delete(_:)), #selector(NSResponder.deleteWordBackward(_:)),
    ])
    func deletingASelectionKeepsTheMark(selector: Selector) throws {
        for (range, expected) in [(NSRange(location: 0, length: 10), "# "), (NSRange(location: 0, length: 8), "# dy")] {
            let editor = try Editor("# Title\nBody")
            editor.select(range.location, range.length)
            editor.event { NSApplication.shared.sendAction(selector, to: editor.textView, from: nil) }
            #expect(editor.saved == expected)
            #expect(editor.caret == 0)
            expectOneUndoStep(editor, from: "# Title\nBody")
        }
    }

    @Test func deletingToTheStartOfTheLineKeepsTheMark() throws {
        for selector in [#selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteWordBackward(_:))] {
            let editor = try Editor("# Title\nBody")
            editor.select(5)
            editor.press(selector)
            #expect(editor.saved == "# \nBody")
            expectOneUndoStep(editor, from: "# Title\nBody")
        }
    }

    @Test func joiningTheFirstBodyLineKeepsTheTitle() throws {
        let editor = try Editor("# Title\n- one")
        editor.select(6)
        editor.press(backspace)
        #expect(editor.saved == "# Title\none")
        expectOneUndoStep(editor, from: "# Title\n- one")
        editor.press(backspace)
        #expect(editor.saved == "# Titleone")
        #expect(editor.font(at: 7) == titleFont)
    }

    // MARK: Pasting

    @Test func pastingOverTheTitle() throws {
        for (pasted, expected) in [("Plain", "# Plain\nBody"), ("## Two\n- x", "# Two\n- x\nBody"), ("- a\n- b", "# a\n- b\nBody")] {
            let editor = try Editor("# Title\nBody")
            editor.select(0, 5)
            editor.paste(pasted)
            #expect(editor.saved == expected)
            #expect(editor.font(at: 0) == titleFont)
            #expect(editor.caret == editor.textView.document.shownLength - 5)
            expectOneUndoStep(editor, from: "# Title\nBody")
        }
    }

    @Test func pastingOverEverythingAndIntoANewNote() throws {
        let editor = try Editor("# Title\nBody")
        editor.select(0, 10)
        editor.paste("one\ntwo")
        #expect(editor.saved == "# one\ntwo")
        expectOneUndoStep(editor, from: "# Title\nBody")

        let new = try Editor("")
        new.paste("# Pasted\nBody")
        #expect(new.saved == "# Pasted\nBody")
        expectOneUndoStep(new, from: "# ")
    }

    @Test func replacingAllSkipsTheMark() throws {
        let editor = try Editor("# a # b\n# c\n**#** #")
        let text = editor.textView
        #expect(text.string == "a # b\nc\n# #")
        let ranges = [2, 8, 10].map { NSValue(range: NSRange(location: $0, length: 1)) }
        // As the find bar does it.
        editor.event {
            guard text.shouldChangeText(inRanges: ranges, replacementStrings: ["++", "", "*"]) else { return }
            for (range, string) in zip(ranges, ["++", "", "*"]).reversed() {
                text.textStorage?.replaceCharacters(in: range.rangeValue, with: string)
            }
            text.didChangeText()
        }
        #expect(text.string == "a ++ b\nc\n *")
        #expect(editor.saved.hasPrefix("# a ++ b\n# c\n *"))
        expectOneUndoStep(editor, from: "# a # b\n# c\n**#** #")
    }

    // MARK: Commands

    @Test func formattingCommandsKeepTheTitle() throws {
        let editor = try Editor("# Title\none")
        editor.select(2)
        for command in [EditorCommand.heading(0), .heading(1), .heading(2), .heading(3), .bulletList, .numberedList] {
            editor.event { editor.textView.perform(command) }
            #expect(editor.text == "# Title\none")
        }
        editor.select(0, 9)
        editor.event { editor.textView.perform(.numberedList) }
        #expect(editor.saved == "# Title\n1. one")
        expectOneUndoStep(editor, from: "# Title\none")
        editor.select(0, 5)
        editor.event { editor.textView.perform(.bold) }
        #expect(editor.saved == "# **Title**\n1. one")
    }

    // MARK: Input methods and emoji

    @Test func composingInTheTitle() throws {
        for (start, selection) in [("", NSRange(location: 0, length: 0)), ("# Title\nBody", NSRange(location: 0, length: 10))] {
            let editor = try Editor(start)
            let before = editor.text
            let none = NSRange(location: NSNotFound, length: 0)
            editor.select(selection.location, selection.length)
            editor.event { editor.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
            #expect(editor.textView.markedRange() == NSRange(location: 0, length: 1))
            editor.event { editor.textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
            #expect(editor.text == "# に")
            #expect(editor.textView.markedRange() == NSRange(location: 0, length: 1))
            editor.event { editor.textView.insertText("日", replacementRange: none) }
            #expect(!editor.textView.hasMarkedText())
            #expect(editor.saved == "# 日")
            #expect(editor.caret == 1)
            #expect(editor.font(at: 0) == titleFont)
            while editor.textView.undoManager?.canUndo == true { editor.undo() }
            #expect(editor.text == before)
        }
    }

    @Test func anInputMethodCanReplacePartOfItsText() throws {
        let editor = try Editor("")
        let none = NSRange(location: NSNotFound, length: 0)
        let end = NSRange(location: 2, length: 0)
        editor.event { editor.textView.setMarkedText("ni", selectedRange: end, replacementRange: none) }
        editor.event { editor.textView.setMarkedText("にi", selectedRange: end, replacementRange: NSRange(location: 0, length: 2)) }
        #expect(editor.text == "# にi")
        #expect(editor.textView.markedRange() == NSRange(location: 0, length: 2))
    }

    @Test func cancellingACompositionLeavesAnEmptyTitle() throws {
        let editor = try Editor("")
        let none = NSRange(location: NSNotFound, length: 0)
        editor.event { editor.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: none) }
        editor.event { editor.textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: none) }
        #expect(editor.text == "# ")
        #expect(editor.caret == 0)
    }

    @Test func underlineWorksInTheTitle() throws {
        let editor = try Editor("# Title\nBody")
        editor.select(0, 5)
        editor.event { editor.textView.perform(.underline) }
        #expect(editor.saved == "# <u>Title</u>\nBody")
        #expect(editor.textView.selectedRange() == NSRange(location: 0, length: 5))
        #expect(editor.font(at: 0) == titleFont)
        expectOneUndoStep(editor, from: "# Title\nBody")
        editor.select(1)
        editor.event { editor.textView.perform(.underline) }
        #expect(editor.saved == "# Title\nBody")
        #expect(editor.caret == 1)
    }

    @Test func theEmojiPickerWorksInTheTitle() throws {
        let editor = try Editor("")
        editor.type(":wink")
        #expect(editor.textView.emojiPicker?.picker.isOpen == true)
        editor.press(enter)
        #expect(editor.saved == "# 😉")
        editor.undo()
        #expect(editor.saved == "# :wink")
    }
}
