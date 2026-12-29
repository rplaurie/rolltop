import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Replaces the text of an editor, in a window that is never shown, with one from another
/// Mac.
@MainActor
@Suite struct SyncedTextTests {
    @MainActor private final class Editor {
        var text: String
        private(set) var reports = 0
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        let controller = MarkdownEditorController()
        var textView: MarkdownTextView { controller.textView! }
        var clipView: NSClipView { textView.enclosingScrollView!.contentView }

        init(_ text: String) {
            self.text = text
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: MarkdownEditor(
                text: Binding { self.text } set: { self.text = $0; self.reports += 1 }, controller: controller, hasTitle: true
            ))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            textView.enclosingScrollView?.hasVerticalScroller = false
        }

        func type(_ string: String) {
            textView.insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
            RunLoop.main.run(until: Date())
        }

        /// As the app does it.
        func sync(_ new: String) -> TextReplacement {
            let result = controller.replaceText(text, with: new)
            if result == .done { text = new }
            return result
        }

        func select(_ string: String) { textView.setSelectedRange((textView.string as NSString).range(of: string)) }
        var selected: String { (textView.string as NSString).substring(with: textView.selectedRange()) }
    }

    @Test func theSelectionStaysAndNothingIsReported() {
        let editor = Editor("# Title\none two\nthree")
        editor.select("two")
        #expect(editor.sync("# New Title\nzero\none two\nthree\nfour") == .done)
        #expect(editor.textView.markdown == editor.text)
        #expect(editor.selected == "two")
        #expect(editor.reports == 0)
        // Typing goes on where it was.
        editor.type("2")
        #expect(editor.text == "# New Title\nzero\none 2\nthree\nfour")
    }

    /// The marks come and go around the selection, which is of what shows.
    @Test func theSelectionStaysWithItsTextWhenMarksChange() {
        let editor = Editor("# Title\n**one** two\n- three")
        editor.select("two")
        #expect(editor.sync("# **Title**\n> **one** two\n- three") == .done)
        #expect(editor.textView.string == "Title\none two\nthree")
        #expect(editor.selected == "two")
        editor.select("three")
        #expect(editor.sync("# **Title**\none *two*\n1. three") == .done)
        #expect(editor.selected == "three")
        #expect(editor.reports == 0)
    }

    @Test func aTextWithoutAHeadingIsShownWithOne() {
        let editor = Editor("Title\none")
        #expect(editor.sync("Other\none") == .done)
        #expect(editor.textView.markdown == "# Other\none")
        #expect(editor.text == "Other\none")
        #expect(editor.reports == 0)
        #expect(editor.sync("") == .done)
        #expect(editor.textView.markdown == "# ")
    }

    @Test func undoGoesBackThroughTheChangeAndTheTypingBeforeIt() throws {
        let editor = Editor("# Title\none")
        let undo = try #require(editor.textView.undoManager)
        editor.select("one")
        editor.type("1")
        #expect(editor.sync("# Synced\nnew\n1") == .done)
        RunLoop.main.run(until: Date())
        editor.textView.setSelectedRange(NSRange(location: editor.textView.document.shownLength, length: 0))
        editor.type("!")
        var steps: [String] = []
        while undo.canUndo, steps.count < 10 {
            if undo.undoActionName == "Change from Another Mac" { steps.append("sync:") }
            undo.undo()
            RunLoop.main.run(until: Date())
            #expect(editor.text == editor.textView.markdown)
            steps.append(editor.text)
        }
        #expect(steps == ["# Synced\nnew\n1", "sync:", "# Title\n1", "# Title\none"])
        while undo.canRedo { undo.redo() }
        #expect(editor.text == "# Synced\nnew\n1!")
    }

    @Test func aCharacterInSeveralStepsIsLeftAlone() {
        let editor = Editor("# Title\ncaf")
        editor.textView.setSelectedRange(NSRange(location: 9, length: 0))
        editor.textView.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = editor.textView.markdown
        #expect(editor.sync("# Title\nother") == .busy)
        #expect(editor.textView.markdown == before)
        editor.type("é")
        #expect(editor.textView.markdown == "# Title\ncafé")
        #expect(editor.sync("# Title\nother") == .done)
    }

    @Test func anotherTextIsNotReplaced() {
        let editor = Editor("# One")
        #expect(editor.controller.replaceText("# Two", with: "# Three") == .notShown)
        #expect(editor.textView.markdown == "# One")
        #expect(MarkdownEditorController().replaceText("", with: "x") == .notShown)
    }

    // MARK: Scrolling

    private func longText(_ lines: ClosedRange<Int>) -> String {
        (["# Title"] + lines.map { "Paragraph \($0) with some words" }).joined(separator: "\n")
    }

    /// How far a line is below the top of the visible part.
    private func offset(of string: String, in editor: Editor) throws -> CGFloat {
        let line = try #require(editor.textView.lineFrame(at: (editor.textView.string as NSString).range(of: string).location))
        return line.minY - editor.clipView.bounds.minY
    }

    private func scroll(to string: String, offset: CGFloat, in editor: Editor) throws {
        let layout = try #require(editor.textView.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        let height = layout.usageBoundsForTextContainer.maxY + 2 * editor.textView.textContainerInset.height
        editor.textView.setFrameSize(NSSize(width: editor.textView.frame.width, height: height))
        let line = try #require(editor.textView.lineFrame(at: (editor.textView.string as NSString).range(of: string).location))
        editor.clipView.scroll(to: NSPoint(x: 0, y: (line.minY - offset).rounded()))
    }

    @Test(arguments: [true, false])
    func whatTheUserReadsStaysInPlace(caretIsVisible: Bool) throws {
        let editor = Editor(longText(100...300))
        if caretIsVisible { editor.select("Paragraph 200") }
        try scroll(to: "Paragraph 200", offset: 100, in: editor)
        // More above and below, less above, and then only below.
        for lines in [50...350, 120...280, 120...220] {
            #expect(editor.sync(longText(lines)) == .done)
            #expect(try abs(offset(of: "Paragraph 200", in: editor) - 100) < 2, "\(lines)")
        }
        if caretIsVisible { #expect(editor.selected == "Paragraph 200") }
    }
}
