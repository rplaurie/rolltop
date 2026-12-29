import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Drives the real text view, without a window.
@MainActor
@Suite struct MarkdownTextViewBehaviour {
    private func makeTextView(_ text: String) -> MarkdownTextView {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        textView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        textView.configure(style: .standard)
        textView.markdown = text
        return textView
    }

    private func font(_ textView: MarkdownTextView, at index: Int) -> NSFont? {
        textView.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont
    }

    private func color(_ textView: MarkdownTextView, at index: Int) -> NSColor? {
        textView.textStorage?.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
    }

    @Test func usesTextKit2() {
        #expect(makeTextView("").textLayoutManager != nil)
    }

    @Test(arguments: ["", "a", "Žluťoučký kůň\r\n\t\0👩‍👩‍👧 e\u{301} 漢字", String(repeating: "é👍", count: 50_000)])
    func givesItsTextAsANativeString(text: String) {
        let native = makeTextView(text).nativeText
        #expect(native.utf8.elementsEqual(text.utf8))
        #expect(native.utf8.withContiguousStorageIfAvailable { _ in true } == true)
    }

    @Test func givesItsTextAlsoWithHalfAnEmoji() {
        let half = NSString(characters: [0x61, 0xD83D, 0x62], length: 3)
        let textView = makeTextView(half as String)
        #expect(textView.nativeText == "a\u{FFFD}b")
    }

    private func attribute(_ key: NSAttributedString.Key, of part: String, in textView: MarkdownTextView) -> Any? {
        textView.textStorage?.attribute(key, at: (textView.string as NSString).range(of: part).location, effectiveRange: nil)
    }

    @Test func showsFormattingInsteadOfMarks() throws {
        let textView = makeTextView("# Title\n**bold** *it* `code` [l](https://x.com)\n> quote\n- item\n3. three\n---\n```\ncode\n```\n\\# text")
        #expect(textView.string == "Title\nbold it code l\nquote\nitem\nthree\n\ncode\n# text")
        let style = EditorStyle.standard
        #expect(font(textView, at: 0)?.pointSize == style.headingFont(level: 1).pointSize)
        #expect(font(textView, at: 6)?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        #expect(attribute(.markdownLinkDestination, of: "l\n", in: textView) as? String == "https://x.com")
        #expect(attribute(.backgroundColor, of: "code l", in: textView) as? NSColor == style.codeBackgroundColor)
        func decoration(of part: String) -> RowDecoration? { attribute(.rowDecoration, of: part, in: textView) as? RowDecoration }
        #expect(decoration(of: "quote")?.quoteDepth == 1)
        if case .marker("•", _)? = decoration(of: "item")?.kind {} else { Issue.record("no bullet") }
        if case .marker("3.", _)? = decoration(of: "three")?.kind {} else { Issue.record("no number") }
        if case .rule? = decoration(of: "\ncode")?.kind {} else { Issue.record("no rule") }
        if case .code(true, true)? = decoration(of: "code\n#")?.kind {} else { Issue.record("no code") }
        #expect(decoration(of: "# text") == nil)
        // A row with a bullet is as far to the right as its text.
        let indent = try #require(attribute(.paragraphStyle, of: "item", in: textView) as? NSParagraphStyle)
        #expect(indent.headIndent > 10 && indent.firstLineHeadIndent == indent.headIndent)
    }

    @Test func underlinedTextAndLinksHaveDifferentLines() {
        // Underlined, a link, an underlined link, and a link with underlined text.
        let textView = makeTextView("<u>a</u> [b](u) <u>[c](u)</u> [<u>d</u>](u) e")
        #expect(textView.string == "a b c d e")
        let style = EditorStyle.standard
        func line(under letter: String) -> (style: Int?, color: NSColor?) {
            (attribute(.underlineStyle, of: letter, in: textView) as? Int, attribute(.underlineColor, of: letter, in: textView) as? NSColor)
        }
        let single = NSUnderlineStyle.single.rawValue
        #expect(line(under: "a") == (single, nil))
        #expect(line(under: "b") == (single, style.linkUnderlineColor))
        #expect(line(under: "c") == (single, nil))
        #expect(line(under: "d") == (single, nil))
        #expect(line(under: "e") == (nil, nil))
        #expect(color(textView, at: 0) == style.textColor)
        #expect(color(textView, at: 2) == style.linkColor)
    }

    @Test func centresAReadableColumn() {
        let textView = makeTextView("text")
        let style = EditorStyle.standard
        let column = textView.bounds.width - 2 * textView.textContainerInset.width
        let characters = (column - 2 * textView.textContainer!.lineFragmentPadding) / style.averageCharacterWidth
        #expect(abs(characters - style.columnWidth) < 1)
    }

    @Test func commandsEditTheSource() {
        let textView = makeTextView("hello world")
        textView.setSelectedRange(NSRange(location: 6, length: 5))
        textView.perform(.bold)
        #expect(textView.markdown == "hello **world**")
        #expect(textView.string == "hello world")
        #expect(textView.selectedRange() == NSRange(location: 6, length: 5))
        textView.perform(.heading(2))
        #expect(textView.markdown == "## hello **world**")
    }

    @Test func undoAndRedoUpdateTheBinding() throws {
        var saved = "one"
        let coordinator = MarkdownEditor.Coordinator(text: Binding(get: { saved }, set: { saved = $0 }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let textView = makeTextView("one")
        textView.delegate = coordinator
        window.contentView?.addSubview(textView)
        let undoManager = try #require(textView.undoManager)

        textView.setSelectedRange(NSRange(location: 0, length: 3))
        textView.perform(.bold)
        #expect(saved == "**one**")
        // The undo manager closes its group when the run loop turns.
        RunLoop.main.run(until: Date())
        undoManager.undo()
        #expect(textView.string == "one")
        #expect(saved == "one")
        undoManager.redo()
        #expect(saved == "**one**")
    }

    @Test func pastesRichTextAsMarkdown() throws {
        let textView = makeTextView("x ")
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        let rich = NSMutableAttributedString(string: "plain ", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        rich.append(NSAttributedString(string: "strong", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
        let rtf = try #require(rich.rtf(from: NSRange(location: 0, length: rich.length)))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.rtf, .string], owner: nil)
        pasteboard.setData(rtf, forType: .rtf)
        pasteboard.setString("plain strong", forType: .string)

        #expect(textView.readSelection(from: pasteboard, type: .rtf))
        #expect(textView.markdown == "x plain **strong**")
    }

    @Test func refusesImages() throws {
        let textView = makeTextView("x")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 4, height: 4))
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        #expect(textView.readablePasteboardTypes.allSatisfy { ![.tiff, .png, .fileURL].contains($0) })
        #expect(pasteboard.availableType(from: textView.readablePasteboardTypes) == nil)
        #expect(!textView.readSelection(from: pasteboard, type: .tiff))
        #expect(textView.string == "x")
    }

    @Test func shortcuts() {
        func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
            )!
        }
        #expect(MarkdownTextView.command(for: key("b", .command)) == .bold)
        #expect(MarkdownTextView.command(for: key("i", .command)) == .italic)
        #expect(MarkdownTextView.command(for: key("u", .command)) == .underline)
        #expect(MarkdownTextView.command(for: key("k", .command)) == .link)
        #expect(MarkdownTextView.command(for: key("2", .command)) == .heading(2))
        #expect(MarkdownTextView.command(for: key("0", .command)) == .heading(0))
        #expect(MarkdownTextView.command(for: key("b", [.command, .shift])) == nil)
        #expect(MarkdownTextView.command(for: key("4", .command)) == nil)
    }
}
