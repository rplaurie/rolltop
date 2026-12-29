import AppKit
@testable import Rolltop
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The lists of letters, and writing one in the main window, off the screen, used like a person would.
@MainActor
@Suite struct LetterViewTests {
    private let mac: TestMac
    private let settings: AppearanceSettings
    private let vault: TestVault
    /// The notes of `vault`, whose letters are made up.
    private let notes: NotesModel
    private let focusMode = FocusMode()
    private var parts: LetterParts { LetterParts(letters: mac.letters, composer: mac.composer, account: mac.flow) }

    init() throws {
        mac = try TestMac()
        settings = AppearanceSettings(defaults: mac.defaults, setAppearance: { _ in })
        vault = TestVault(try #require(mac.app.vault))
        vault.mail = [letter("Hello", from: "Ben"), letter("Older", from: "Cleo", isRead: true, date: .now.addingTimeInterval(-9000))]
        notes = NotesModel(vault: vault, defaults: mac.defaults)
    }

    private func signIn() async throws {
        mac.store.session = session("token")
        _ = mac.letters
        try mac.flow.account.restore()
        try await mac.wait { !mac.letters.isExchanging }
    }

    private struct Mailbox: View {
        let notes: NotesModel
        let parts: LetterParts
        @FocusState private var pane: Pane?

        var body: some View {
            ZStack {
                MailboxView(mailbox: notes.mailbox, parts: parts, style: .standard, focusedPane: $pane)
                    .onAppear { pane = .noteList }
                if let open = notes.mailbox.openLetter {
                    LetterPane(open: open, mailbox: notes.mailbox, parts: parts, style: .standard)
                }
            }
        }
    }

    private func openMailbox(_ item: SidebarItem = .inbox) async throws -> KeyWindow {
        notes.selectSidebar(item)
        return try await KeyWindow.open(Mailbox(notes: notes, parts: parts), width: 700, height: 600)
    }

    /// The main window, with the letter that `composer` has begun.
    private func openMainWindow(width: CGFloat = 1000, height: CGFloat = 700) async throws -> KeyWindow {
        try await KeyWindow.open(Main(mac: mac, settings: settings, focusMode: focusMode), width: width, height: height)
    }

    private struct Main: View {
        let mac: TestMac
        let settings: AppearanceSettings
        let focusMode: FocusMode

        var body: some View {
            if let notes = mac.app.notes {
                MainWindow(
                    model: notes, settings: settings, focusMode: focusMode,
                    letters: LetterParts(letters: mac.letters, composer: mac.composer, account: mac.flow)
                )
            }
        }
    }

    /// Writes a note, opens it, and begins a letter with it.
    private func composeNote(_ text: String = "# Hello\n\nBen") throws -> UUID {
        try mac.write(text)
        let note = try #require(mac.app.notes?.notes.first?.id)
        mac.app.notes?.openNote(note)
        mac.composer.start(.note(note))
        return note
    }

    /// The editors that can be seen.
    private func editors(in window: NSWindow) -> [MarkdownTextView] {
        views(MarkdownTextView.self, in: window).filter { view in
            var isVisible = !view.isHiddenOrHasHiddenAncestor
            var parent: NSView? = view
            while let current = parent {
                if current.alphaValue == 0 || current.layer?.opacity == 0 { isVisible = false }
                parent = current.superview
            }
            return isVisible
        }
    }

    /// Puts the cursor at the end of the letter.
    private func editLetter(in window: KeyWindow) async throws -> MarkdownTextView {
        try await mac.wait { editors(in: window).count == 1 }
        let editor = try #require(editors(in: window).first)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        try await window.settle()
        return editor
    }

    private func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? V }
    }

    /// Types where the keyboard focus is, until `isDone`.
    private func type(_ text: String, in window: KeyWindow, until isDone: () -> Bool) async throws {
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try await mac.wait(until: isDone)
        try await window.settle()
    }

    // MARK: The lists

    @Test func theKeyboardOpensALetterThatCannotBeChanged() async throws {
        try await signIn()
        let window = try await openMailbox()
        defer { window.close() }
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125
        )))
        try await mac.wait { notes.mailbox.selection == notes.mailbox.rows[0].id }
        try await window.press(.return)
        try await mac.wait { notes.mailbox.openLetter?.row.title == "Hello" && window.firstResponder is MarkdownTextView }
        #expect(notes.mailbox.unreadCount == 0)

        let text = try #require(window.firstResponder as? MarkdownTextView)
        #expect(text.string == "Hello\n\nText")
        #expect(!text.isEditable && text.isSelectable)
        text.selectAll(nil)
        text.perform(.bold)
        text.insertText("x", replacementRange: text.selectedRange())
        text.deleteBackward(nil)
        text.paste(nil)
        #expect(text.string == "Hello\n\nText")
        #expect(text.registeredDraggedTypes.isEmpty)
    }

    @Test func aLetterWithoutATitleIsShownAsItWasWritten() async throws {
        try await signIn()
        let untitled = letter("", body: "Dear *Ada*,\n\nhello")
        vault.mail = [untitled]
        notes.takeInSyncedChanges()
        let window = try await openMailbox()
        defer { window.close() }
        #expect(notes.mailbox.rows.map(\.preview) == ["Dear Ada, hello"])
        notes.mailbox.open(untitled.entry.id)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let text = try #require(window.firstResponder as? MarkdownTextView)
        #expect(text.markdown == "Dear *Ada*,\n\nhello")
        #expect(text.string == "Dear Ada,\n\nhello")
        let font = text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == EditorStyle.standard.textSize)
    }

    @Test func aClickOpensALetter() async throws {
        try await signIn()
        let window = try await openMailbox()
        defer { window.close() }
        // In the first row, below the title.
        try await window.click(at: NSPoint(x: 300, y: window.contentLayoutRect.maxY - 150))
        try await mac.wait { notes.mailbox.openLetter?.row.title == "Hello" }
    }

    @Test func withoutAnAccountTheMailboxOffersOne() async throws {
        vault.mail = []
        notes.takeInSyncedChanges()
        let window = try await openMailbox()
        defer { window.close() }
        try await window.press(.tab)
        try await window.press(.space)
        try await mac.wait { mac.flow.screen == .signUp }
    }

    // MARK: Writing

    @Test func sendingANoteWithTheKeyboard() async throws {
        try await signIn()
        try mac.write("# Hello\n\nBen")
        let main = try #require(mac.app.notes)
        let note = try #require(main.notes.first?.id)
        let window = try await openMainWindow()
        defer { window.close() }
        main.openNote(note)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let noteEditor = try #require(window.firstResponder as? MarkdownTextView)
        noteEditor.setSelectedRange(NSRange(location: 4, length: 0))
        focusMode.enter()

        mac.composer.start(.note(note))
        try await window.settle()
        #expect(!focusMode.isOn)
        #expect(editors(in: window).map(\.string) == ["Hello\n\nBen"])
        #expect(!editors(in: window).contains(noteEditor))
        // The buttons have their place below the letter.
        let canvas = try #require(editors(in: window).first?.enclosingScrollView)
        #expect(canvas.convert(canvas.bounds, to: nil).minY > 90)
        // Nothing may offer or remember an address.
        let fields = views(NSTextField.self, in: window).filter { $0.isEditable && !($0 is NSSearchField) }
        #expect(fields.suffix(2).allSatisfy { $0.contentType == nil && !$0.isAutomaticTextCompletionEnabled })
        try await mac.wait { window.firstResponder is NSTextView && window.firstResponder !== noteEditor }
        try await type("Ben", in: window) { mac.composer.name == "Ben" }
        try await window.press(.tab)
        try await type("221B Baker Street", in: window) { mac.composer.address == "221B Baker Street" }
        // Return in a field mustn't send something that can't be taken back.
        try await window.press(.return)
        #expect(mac.mail.written.isEmpty)
        mac.composer.send()
        try await mac.wait { mac.composer.screen == .sent }
        #expect(mac.mail.written.map(\.recipient) == [.person(name: "Ben", address: "221B Baker Street")])
        try await window.settle()
        try await window.press(.escape)
        try await mac.wait { mac.composer.source == nil }
        // The note goes on where it was.
        try await mac.wait { window.firstResponder === noteEditor }
        #expect(editors(in: window) == [noteEditor])
        #expect(noteEditor.selectedRange().location == 4)
        #expect(main.openNoteID == note && main.notes.count == 1)
    }

    @Test func theCopyIsEditedAndTheNoteIsNot() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        try await type("!", in: window) { mac.composer.text == "# Hello\n\nBen!" }
        editor.setSelectedRange(NSRange(location: 7, length: 3))
        let bold = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11
        ))
        #expect(window.performKeyEquivalent(with: bold))
        #expect(mac.composer.text == "# Hello\n\n**Ben**!")
        // A failure leaves the editor as it is, with its undo steps.
        mac.mail.writeError = .TooLarge
        mac.composer.send()
        #expect(mac.composer.isSending)
        try await mac.wait { mac.composer.failure != nil }
        try await mac.wait { window.firstResponder === editor && editor.isEditable }
        #expect(editor.undoManager?.canUndo == true)
        #expect(mac.app.notes?.text == "# Hello\n\nBen")
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test(arguments: ["Backspace", "Body Text", "all of it"]) func theHeadingCanBeTakenAwayAndComesBack(way: String) async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        func selectStart(_ length: Int = 0) { editor.setSelectedRange(NSRange(location: 0, length: length)) }
        func event(_ body: () -> Void) async throws {
            body()
            // Undo takes back what was done in one turn of the run loop.
            try await window.settle()
        }
        switch way {
        case "Backspace":
            selectStart()
            try await event { editor.deleteBackward(nil) }
            #expect(mac.composer.text == "Hello\n\nBen")
        case "Body Text":
            selectStart()
            try await event { editor.perform(.heading(0)) }
            #expect(mac.composer.text == "Hello\n\nBen")
        default:
            // With the empty line below it.
            selectStart(7)
            try await event { editor.deleteBackward(nil) }
            #expect(mac.composer.text == "Ben" && editor.string == "Ben")
        }
        #expect(mac.composer.title == "")
        try await event { editor.undoManager?.undo() }
        #expect(mac.composer.text == "# Hello\n\nBen" && mac.composer.title == "Hello")
        try await event { editor.undoManager?.redo() }
        #expect(mac.composer.title == "")
        // The note keeps its title line.
        #expect(mac.app.notes?.text == "# Hello\n\nBen")
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test func anAnswerToALetterWithoutATitleStartsEmpty() async throws {
        try await signIn()
        mac.composer.start(.reply(letter("", body: "Dear Ada").entry))
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        #expect(editor.string.isEmpty)
        try await type("Hi", in: window) { mac.composer.text == "Hi" }
        #expect(editor.string == "Hi")
    }

    @Test func escapeClosesTheLetterButTheEmojiListFirst() async throws {
        try await signIn()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        #expect(editor.string == "Re: Hello\n\n")
        try await type("Hi :smil", in: window) { mac.composer.text.hasSuffix("Hi :smil") }
        try await mac.wait { window.childWindows?.isEmpty == false }
        try await window.press(.escape)
        #expect(mac.composer.source != nil)
        #expect(window.childWindows?.isEmpty != false)
        try await window.press(.escape)
        #expect(mac.composer.source == nil)
        #expect(mac.app.notes?.notes.map(\.title) == ["Re: Hello"])
        try await mac.wait { mac.app.notes?.focusedPane == .noteList }
        #expect(editors(in: window).isEmpty)
    }

    @Test func escapeWorksInAFieldAndWithoutAnAccount() async throws {
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try composeNote()
        try await window.settle()
        try await window.press(.escape)
        #expect(mac.composer.source == nil)

        try await signIn()
        mac.composer.start(.note(try #require(mac.app.notes?.openNoteID)))
        try await mac.wait { (window.firstResponder as? NSTextView).map { !($0 is MarkdownTextView) } == true }
        try await window.press(.escape)
        #expect(mac.composer.source == nil)
    }

    @Test func aReplyGoesBackToTheLetter() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = mac.letters
        try mac.flow.account.lockNow()
        let mail = vault.mail
        mac.app.contents = {
            let vault = TestVault($0)
            vault.mail = mail
            return vault
        }
        #expect(await mac.flow.unlock(password: "password") == nil)
        let main = try #require(mac.app.notes)
        main.selectSidebar(.inbox)
        let window = try await openMainWindow()
        defer { window.close() }
        main.mailbox.open(mail[0].entry.id)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let reading = window.firstResponder
        guard case .letter(let entry) = main.letterTarget else { throw TestMac.TimedOut() }
        mac.composer.start(.reply(entry))
        try await mac.wait { window.firstResponder is MarkdownTextView && window.firstResponder !== reading }
        #expect(editors(in: window).map(\.string) == ["Re: Hello\n\n"])
        #expect(main.letterTarget == nil)
        try await window.press(.escape)
        try await mac.wait { window.firstResponder === reading }
        #expect(main.isLetterOpen)
    }

    @Test func theCoveredNoteCannotBeChangedByAccidentButSyncs() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        func noteEditor() -> MarkdownTextView? {
            views(MarkdownTextView.self, in: window).first { !editors(in: window).contains($0) }
        }
        // It's only transparent, so a drop beside the letter's text would reach it.
        let covered = try #require(noteEditor())
        #expect(!covered.isEditable && covered.registeredDraggedTypes.isEmpty)

        _ = try mac.app.vault?.saveNote(id: note, loadedBody: "# Hello\n\nBen", title: "Hello", body: "# Hello\n\nCleo")
        mac.app.notes?.takeInSyncedChanges()
        try await window.settle()
        #expect(mac.composer.text == "# Hello\n\nBen")
        #expect(noteEditor()?.string == "Hello\n\nCleo" && noteEditor()?.isEditable == false)
        #expect(window.firstResponder === editor)
        try await window.press(.escape)
        try await window.settle()
        #expect(editors(in: window).map(\.string) == ["Hello\n\nCleo"])
        #expect(editors(in: window).first?.isEditable == true)
        #expect(mac.app.notes?.notes.count == 1)
    }

    @Test func closingTheWindowKeepsTheLetter() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try await editLetter(in: window)
        try await type("!", in: window) { mac.composer.text.hasSuffix("!") }
        #expect(window.delegate!.windowShouldClose!(window))
        let kept = try #require(mac.app.vault?.recentNotes(limit: 9).first { $0.id != note })
        #expect(try mac.app.vault?.note(id: kept.id).body == "# Hello\n\nBen!")
    }

    @Test func lockingClosesTheLetterAndKeepsIt() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = mac.letters
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try await editLetter(in: window)
        try await type("Half a letter", in: window) { mac.composer.text.hasSuffix("Half a letter") }

        // The steps of Lock Now.
        #expect(saveBeforeClosing(mac.composer))
        mac.composer.stop()
        try mac.flow.account.lockNow()
        try await mac.wait { views(MarkdownTextView.self, in: window).isEmpty }
        #expect(mac.composer.source == nil && mac.composer.text.isEmpty)

        #expect(await mac.flow.unlock(password: "password") == nil)
        #expect(mac.app.notes?.isWritingLetter == false)
        let note = try #require(mac.app.notes?.notes.first)
        #expect(try mac.app.vault?.note(id: note.id).body == "# Re: Hello\n\nHalf a letter")
    }

    /// A slow server can answer while the user already types somewhere else.
    @Test func anAnswerLeavesTheFocusWhereTheUserTypes() async throws {
        try await signIn()
        let folder = try #require(try mac.app.vault?.createFolder(parentId: nil, title: "Folder").id)
        mac.app.notes?.takeInSyncedChanges()
        let gate = Gate()
        mac.mail.onExchange = { letters, _ in
            await gate.wait()
            for index in letters.waiting.indices { letters.waiting[index].status = .noSuchPerson }
            return lettersReport()
        }
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        try await mac.wait { window.firstResponder is MarkdownTextView }
        mac.composer.send()
        try await mac.wait { mac.composer.screen == .sending }
        try await window.settle()
        mac.app.notes?.beginRenaming(folder)
        try await mac.wait { window.firstResponder is NSTextView && !(window.firstResponder is MarkdownTextView) }
        let naming = window.firstResponder
        gate.open()
        try await mac.wait { mac.composer.failure != nil }
        // Long enough for the focus to move, if it does.
        try await window.settle()
        #expect(window.firstResponder === naming)
        #expect(mac.app.notes?.renamingID == folder)
    }

    @Test(arguments: [NSSize(width: 380, height: 360), NSSize(width: 1400, height: 900)], [12.0, 17, 28])
    func everythingFitsAtEveryTextSize(pane: NSSize, textSize: Double) async throws {
        try await signIn()
        settings.textSize = textSize
        _ = try composeNote()
        let view = ComposePane(
            composer: mac.composer, account: mac.flow, settings: settings, controller: MarkdownEditorController()
        )
        let host = NSHostingView(rootView: view)
        host.frame.size = pane
        host.layoutSubtreeIfNeeded()
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let fields = all(in: host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        #expect(fields.count == 2)
        for field in fields {
            let frame = field.convert(field.bounds, to: host)
            #expect(frame.minX >= 0 && frame.maxX <= pane.width && frame.width > 100)
        }
        // The letter still has room.
        let editor = try #require(all(in: host).compactMap { $0 as? EditorCanvas }.first)
        #expect(editor.frame.height > 100 && editor.frame.width == pane.width)
    }
}
