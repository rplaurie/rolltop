import AppKit
@testable import RolltopEditor
import Testing

/// Presses Home and End in the real text view, as macOS sends them.
@MainActor
@Suite struct HomeAndEndTests {
    private enum Key: String {
        case home = "\u{F729}", end = "\u{F72B}", up = "\u{F700}", down = "\u{F701}", left = "\u{F702}", right = "\u{F703}"

        var code: UInt16 {
            switch self {
            case .home: 115
            case .end: 119
            case .up: 126
            case .down: 125
            case .left: 123
            case .right: 124
            }
        }
    }

    private func press(_ key: Key, _ modifiers: NSEvent.ModifierFlags = [], in view: NSTextView) throws {
        view.keyDown(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers.union(.function), timestamp: 0, windowNumber: 0, context: nil,
            characters: key.rawValue, charactersIgnoringModifiers: key.rawValue, isARepeat: false, keyCode: key.code
        )))
    }

    private func makeEditor(_ text: String) -> LongLineEditor {
        let editor = LongLineEditor(text)
        editor.view.window?.makeFirstResponder(editor.view)
        editor.show()
        return editor
    }

    private func wait(until isDone: () -> Bool) {
        let end = ContinuousClock.now + .seconds(20)
        while !isDone(), .now < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        #expect(isDone())
    }

    /// `paragraph` is what shows of the one with the cursor.
    private func expectEdges(_ paragraph: String, in text: String, _ location: SourceLocation = #_sourceLocation) throws {
        let view = makeEditor(text).view
        let range = (view.string as NSString).range(of: paragraph)
        try #require(range.location != NSNotFound)
        for place in [range.location, range.location + range.length / 2, NSMaxRange(range)] {
            for (key, edge) in [(Key.home, range.location), (.end, NSMaxRange(range))] {
                view.setSelectedRange(NSRange(location: place, length: 0))
                // The second time, it's there already.
                for _ in 0..<2 {
                    try press(key, in: view)
                    #expect(view.selectedRange() == NSRange(location: edge, length: 0), sourceLocation: location)
                }
                view.setSelectedRange(NSRange(location: place, length: 0))
                for _ in 0..<2 {
                    try press(key, .shift, in: view)
                    #expect(view.selectedRange() == NSRange(min(place, edge)..<max(place, edge)), sourceLocation: location)
                }
            }
        }
        #expect(view.markdown == text, sourceLocation: location)
    }

    @Test func goToTheEdgesOfTheParagraph() throws {
        let long = String(repeating: "word ", count: 100) + "end"
        try expectEdges(long, in: "before\n\(long)\nafter")
        try expectEdges("item", in: "before\n- item\n- after")
        try expectEdges("item", in: "1. before\n    2. item\n3. after")
        try expectEdges(long, in: "before\n- \(long)\n- after")
        try expectEdges("quote", in: "> before\n> quote\n> after")
        try expectEdges("some bold text", in: "before\n\n## some **bold** text\n\nafter")
        try expectEdges("let b", in: "```\nlet a\nlet b\nlet c\n```")
        try expectEdges("Title", in: "# Title\n\nafter")
        try expectEdges("السلام عليكم", in: "before\nالسلام عليكم\nafter")
        try expectEdges("السلام abc عليكم", in: "- السلام abc عليكم\n- after")
        try expectEdges("last", in: "before\nlast")
    }

    @Test func stayInAnEmptyRow() throws {
        for (text, place) in [("", 0), ("a\n\n\nb", 2), ("a\n\n\nb", 3), ("a\n", 2), ("a\n- ", 2)] {
            let view = makeEditor(text).view
            for key in [Key.home, .end] {
                for modifiers in [NSEvent.ModifierFlags(), .shift] {
                    view.setSelectedRange(NSRange(location: place, length: 0))
                    try press(key, modifiers, in: view)
                    #expect(view.selectedRange() == NSRange(location: place, length: 0), "\(key) in \(text.debugDescription)")
                }
            }
        }
    }

    @Test(arguments: ["prose", "Arabic", "one word"]) func goToTheEdgesOfAMegabyte(name: String) throws {
        let line = HostileText.line(name, length: 1 << 20)
        let editor = makeEditor("before\n\(line)\nafter"), view = editor.view
        let start = 7, end = 7 + line.utf16.count, middle = 500_000
        for (key, edge) in [(Key.home, start), (.end, end)] {
            for (modifiers, expected) in [
                (NSEvent.ModifierFlags(), NSRange(location: edge, length: 0)), (.shift, NSRange(min(middle, edge)..<max(middle, edge))),
            ] {
                view.setSelectedRange(NSRange(location: middle, length: 0))
                view.scrollRangeToVisible(view.selectedRange())
                for _ in 0..<2 {
                    try press(key, modifiers, in: view)
                    #expect(view.selectedRange() == expected)
                }
                editor.show()
                #expect(view.visibleRect.intersects(try #require(view.lineFrame(at: edge == end ? end - 1 : start))))
            }
        }
        // The other paragraphs are still their own.
        view.setSelectedRange(NSRange(location: end + 2, length: 0))
        try press(.end, in: view)
        #expect(view.selectedRange().location == view.document.shownLength)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        try press(.end, in: view)
        #expect(view.selectedRange().location == 6)
    }

    @Test func shiftChangesASelection() throws {
        let view = makeEditor("one two\nthree four\nfive").view
        // From "three" back into the first line, and then to its edges.
        view.setSelectedRange(NSRange(location: 13, length: 0))
        for _ in 0..<9 { try press(.left, .shift, in: view) }
        #expect(view.selectedRange() == NSRange(4..<13))
        try press(.end, .shift, in: view)
        #expect(view.selectedRange() == NSRange(7..<13))
        try press(.home, .shift, in: view)
        #expect(view.selectedRange() == NSRange(0..<13))
        // The arrow keys still move the same edge.
        try press(.right, .shift, in: view)
        #expect(view.selectedRange() == NSRange(1..<13))
    }

    @Test func theCursorComesIntoView() throws {
        let editor = makeEditor(String(repeating: "a line of text\n", count: 500)), view = editor.view
        view.setSelectedRange(NSRange(location: 3, length: 0))
        for key in [Key.home, .home, .end, .end] {
            view.scroll(NSPoint(x: 0, y: 3000))
            editor.show()
            #expect(view.visibleRect.minY > 2000)
            try press(key, in: view)
            wait { view.visibleRect.minY < 50 }
        }
    }

    @Test func otherKeysDoWhatTheyDid() throws {
        let view = makeEditor("one\ntwo two\nthree").view, length = view.document.shownLength
        let cursor = NSRange(location: 7, length: 0)
        for (key, modifiers, expected) in [
            (Key.up, NSEvent.ModifierFlags.command, NSRange(location: 0, length: 0)), (.down, .command, NSRange(location: length, length: 0)),
            (.up, [.command, .shift], NSRange(0..<7)), (.down, [.command, .shift], NSRange(7..<length)),
            (.left, .command, NSRange(location: 4, length: 0)), (.right, .command, NSRange(location: 11, length: 0)),
            (.home, .option, cursor), (.end, .option, cursor),
        ] {
            view.setSelectedRange(cursor)
            try press(key, modifiers, in: view)
            #expect(view.selectedRange() == expected, "\(key) \(modifiers)")
        }
        // The commands of Home and End from somewhere else.
        view.setSelectedRange(cursor)
        view.doCommand(by: #selector(NSResponder.scrollToEndOfDocument(_:)))
        #expect(view.selectedRange() == cursor)
        view.doCommand(by: #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:)))
        #expect(view.selectedRange() == NSRange(7..<length))
    }

    /// As from `~/Library/KeyBindings`.
    private final class OwnBindings: MarkdownTextView {
        override func interpretKeyEvents(_ events: [NSEvent]) { doCommand(by: #selector(moveToEndOfDocument(_:))) }
    }

    @Test func theUsersOwnBindingWins() throws {
        let view = OwnBindings(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.configure(style: .standard)
        view.markdown = "one\ntwo"
        view.setSelectedRange(NSRange(location: 1, length: 0))
        try press(.home, in: view)
        #expect(view.selectedRange().location == 7)
    }

    @Test func aLetterThatCanOnlyBeReadScrolls() throws {
        let editor = makeEditor(String(repeating: "a line of text\n", count: 500)), view = editor.view
        view.isEditable = false
        view.setSelectedRange(NSRange(location: 3, length: 0))
        try press(.end, in: view)
        wait { view.visibleRect.maxY > view.frame.height - 50 && view.visibleRect.minY > 3000 }
        try press(.home, in: view)
        wait { view.visibleRect.minY < 50 }
        #expect(view.selectedRange() == NSRange(location: 3, length: 0))
    }

    @Test func markedTextStays() throws {
        let view = makeEditor("one two").view
        view.setSelectedRange(NSRange(location: 4, length: 0))
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        for key in [Key.home, .end] {
            try press(key, in: view)
            #expect(view.markedRange() == NSRange(location: 4, length: 2))
            #expect(view.selectedRange() == NSRange(location: 6, length: 0))
        }
    }

    @Test func theEmojiPickerFollowsTheCursor() throws {
        let view = makeEditor("one\n").view
        view.setSelectedRange(NSRange(location: 4, length: 0))
        for letter in "a :smi" { view.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        #expect(view.emojiPicker?.picker.isOpen == true)
        try press(.end, in: view)
        #expect(view.emojiPicker?.picker.isOpen == true)
        try press(.home, in: view)
        #expect(view.selectedRange() == NSRange(location: 4, length: 0))
        #expect(view.emojiPicker?.picker.isOpen == false)
        #expect(view.markdown == "one\na :smi")
    }
}
