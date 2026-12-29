import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Changes the text size of an editor in a window that is never shown.
@MainActor
@Suite struct ReadingPlaceTests {
    @MainActor private final class Editor {
        var text = (["# Title"] + (1...200).map { "Paragraph \($0) " + String(repeating: "with quite a few words in it ", count: $0 % 7) })
            .joined(separator: "\n")
        private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        private let controller = MarkdownEditorController()
        private var view: NSHostingView<MarkdownEditor>!
        var textView: MarkdownTextView { controller.textView! }
        var clipView: NSClipView { textView.enclosingScrollView!.contentView }

        init() {
            window.isReleasedWhenClosed = false
            view = NSHostingView(rootView: editor(size: 17))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            // Depending on the Mac's settings, the scroll bar can appear late and
            // take some of the text's width.
            textView.enclosingScrollView?.hasVerticalScroller = false
        }

        private func editor(size: CGFloat) -> MarkdownEditor {
            MarkdownEditor(text: Binding { self.text } set: { self.text = $0 }, style: EditorStyle(textSize: size), controller: controller, hasTitle: true)
        }

        func setSize(_ size: CGFloat) {
            view.rootView = editor(size: size)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date())
            view.layoutSubtreeIfNeeded()
        }

        func location(of string: String) -> Int { (textView.string as NSString).range(of: string).location }

        /// Scrolls a character's line to `offset` points below the top.
        func scroll(to character: Int, offset: CGFloat) throws {
            let layout = try #require(textView.textLayoutManager)
            layout.ensureLayout(for: layout.documentRange)
            let height = layout.usageBoundsForTextContainer.maxY + 2 * textView.textContainerInset.height
            textView.setFrameSize(NSSize(width: textView.frame.width, height: height))
            let line = try #require(textView.lineFrame(at: character))
            clipView.scroll(to: NSPoint(x: 0, y: (line.minY - offset).rounded()))
        }

        /// How far below the top a character's line is, or nil if it isn't laid out.
        func offset(of character: Int) -> CGFloat? {
            textView.lineFrame(at: character).map { $0.minY - clipView.bounds.minY }
        }
    }

    @Test func theCaretsLineStaysPut() throws {
        let editor = Editor()
        let caret = editor.location(of: "Paragraph 120 ")
        editor.textView.setSelectedRange(NSRange(location: caret, length: 9))
        try editor.scroll(to: caret, offset: 150)
        for size in [18, 19, 28, 12, 17] as [CGFloat] {
            editor.setSize(size)
            let offset = try #require(editor.offset(of: caret))
            #expect(abs(offset - 150) < 2, "at \(size) pt")
        }
        #expect(editor.textView.selectedRange() == NSRange(location: caret, length: 9))
    }

    @Test func theTopLineStaysPutWhenTheCaretIsElsewhere() throws {
        let editor = Editor()
        // Not the first line of its paragraph, and partly out of view.
        let top = editor.location(of: "Paragraph 90 ") + 100
        try editor.scroll(to: top, offset: -10)
        let start = editor.clipView.bounds.minY
        for size in Array(18...28) + Array((12...27).reversed()) + Array(13...17) {
            editor.setSize(CGFloat(size))
            let offset = try #require(editor.offset(of: top))
            #expect((-120..<120).contains(offset), "at \(size) pt")
        }
        // There and back again, without drifting.
        #expect(abs(editor.clipView.bounds.minY - start) < 2)
        #expect(editor.textView.selectedRange().length == 0)
    }

    @Test func theTopStaysAtTheTop() {
        let editor = Editor()
        for size in [18, 28, 12, 17] as [CGFloat] {
            editor.setSize(size)
            #expect(abs(editor.clipView.bounds.minY) < 2, "at \(size) pt")
        }
    }

    @Test func theCaretAtTheEndStaysInView() throws {
        let editor = Editor()
        let end = (editor.textView.string as NSString).length
        editor.textView.setSelectedRange(NSRange(location: end, length: 0))
        try editor.scroll(to: end, offset: 300)
        for size in [28, 12, 17] as [CGFloat] {
            editor.setSize(size)
            let offset = try #require(editor.offset(of: end))
            #expect((0..<400).contains(offset), "at \(size) pt")
        }
    }

    @Test func scrollingAwayStartsFromTheNewPlace() throws {
        let editor = Editor()
        try editor.scroll(to: editor.location(of: "Paragraph 90 "), offset: 0)
        editor.setSize(20)
        let next = editor.location(of: "Paragraph 30 ")
        try editor.scroll(to: next, offset: 0)
        editor.setSize(24)
        let offset = try #require(editor.offset(of: next))
        #expect(abs(offset) < 2)
    }
}
