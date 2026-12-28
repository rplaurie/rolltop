import AppKit
@testable import Rolltop
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The letter window and the lists of letters, off the screen, used like a person would.
@MainActor
@Suite struct LetterWindowTests {
    private let mac: TestMac
    private let settings: AppearanceSettings
    private let vault: TestVault
    /// The notes of `vault`, whose letters are made up.
    private let notes: NotesModel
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

    private func openLetterWindow(close: @escaping () -> Void = {}) async throws -> KeyWindow {
        let view = ComposeWindow(composer: mac.composer, account: mac.flow, settings: settings, close: close)
        let window = try await KeyWindow.open(view, width: 680, height: 760)
        try await mac.wait { window.firstResponder is NSTextView }
        return window
    }

    private func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? V }
    }

    /// Types into the field at `index`, or into the letter, once it has the focus.
    private func type(_ text: String, inField index: Int? = nil, in window: KeyWindow) async throws {
        try await mac.wait {
            guard let editor = window.firstResponder as? NSTextView else { return false }
            guard let index else { return editor is MarkdownTextView }
            let fields = views(NSTextField.self, in: window).filter(\.isEditable)
            return fields.indices.contains(index) && editor.delegate === fields[index]
        }
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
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
        #expect(text.string == "# Hello\n\nText")
        #expect(!text.isEditable && text.isSelectable)
        text.selectAll(nil)
        text.perform(.bold)
        text.insertText("x", replacementRange: text.selectedRange())
        text.deleteBackward(nil)
        text.paste(nil)
        #expect(text.string == "# Hello\n\nText")
        #expect(text.registeredDraggedTypes.isEmpty)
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
        mac.composer.start(.note(try #require(mac.app.notes?.notes.first?.id)))
        var closed = 0
        let window = try await openLetterWindow { closed += 1 }
        defer { window.close() }
        // Nothing may offer or remember an address.
        let fields = views(NSTextField.self, in: window).filter(\.isEditable)
        #expect(fields.count == 2)
        #expect(fields.allSatisfy { $0.contentType == nil && !$0.isAutomaticTextCompletionEnabled })
        try await type("Ben", inField: 0, in: window)
        try await window.press(.tab)
        try await type("221B Baker Street", inField: 1, in: window)
        try await mac.wait { mac.composer.address == "221B Baker Street" }
        // Return in a field mustn't send something that can't be taken back.
        try await window.press(.return)
        #expect(mac.mail.written.isEmpty)
        mac.composer.send()
        try await mac.wait { mac.composer.screen == .sent }
        #expect(mac.mail.written.map(\.recipient) == [.person(name: "Ben", address: "221B Baker Street")])
        try await window.settle()
        try await window.press(.escape)
        try await mac.wait { closed == 1 }
        #expect(mac.composer.source == nil)
    }

    @Test func aReplyIsWrittenInTheWindowAndKeptWhenItCloses() async throws {
        try await signIn()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openLetterWindow()
        defer { window.close() }
        let editor = try #require(window.firstResponder as? MarkdownTextView)
        #expect(editor.string == "# Re: Hello\n\n")
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        try await type("Hi Ben", in: window)
        try await mac.wait { mac.composer.text == "# Re: Hello\n\nHi Ben" }
        #expect(window.delegate!.windowShouldClose!(window))
        #expect(mac.app.notes?.notes.map(\.title) == ["Re: Hello"])
    }

    @Test func lockingClosesTheWindowAndKeepsTheReply() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = mac.letters
        mac.composer.start(.reply(vault.mail[0].entry))
        var closed = 0
        let window = try await openLetterWindow { closed += 1 }
        defer { window.close() }
        let editor = try #require(window.firstResponder as? MarkdownTextView)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        try await type("Half a letter", in: window)
        try await mac.wait { mac.composer.text.hasSuffix("Half a letter") }

        // The steps of Lock Now.
        #expect(saveBeforeClosing(mac.composer))
        mac.composer.stop()
        try mac.flow.account.lockNow()
        try await mac.wait { closed == 1 }
        try await mac.wait { views(MarkdownTextView.self, in: window).isEmpty }
        #expect(mac.composer.source == nil && mac.composer.text.isEmpty)

        #expect(await mac.flow.unlock(password: "password") == nil)
        let note = try #require(mac.app.notes?.notes.first)
        #expect(try mac.app.vault?.note(id: note.id).body == "# Re: Hello\n\nHalf a letter")
    }

    /// A slow server can answer while the user already types in another window.
    @Test func anAnswerLeavesTheFocusInTheWindowInFront() async throws {
        struct Search: View {
            @State private var text = ""
            @FocusState private var isFocused: Bool
            var body: some View {
                TextField("Search", text: $text).focused($isFocused).onAppear { isFocused = true }
            }
        }
        try await signIn()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openLetterWindow()
        defer { window.close() }
        window.close()
        let front = try await KeyWindow.open(Search(), width: 300, height: 100)
        defer { front.close() }
        try await mac.wait { front.firstResponder is NSTextView }
        mac.mail.writeError = .TooLarge
        mac.composer.send()
        try await mac.wait { mac.composer.failure != nil }
        // Long enough for the focus to move, if it does.
        try await window.settle()
        try await front.settle()
        #expect((front.firstResponder as? NSTextView)?.delegate === views(NSTextField.self, in: front).first)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], [12.0, 17, 28])
    func everythingFitsAtEveryTextSize(theme: NSAppearance.Name, textSize: Double) async throws {
        try await signIn()
        settings.textSize = textSize
        try mac.write("# Hello\n\nBen")
        mac.composer.start(.note(try #require(mac.app.notes?.notes.first?.id)))
        let view = ComposeWindow(composer: mac.composer, account: mac.flow, settings: settings) {}
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: theme)
        let screen = try #require(NSScreen.main).visibleFrame.size
        #expect(host.fittingSize.width <= screen.width)
        #expect(host.fittingSize.height <= screen.height)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        // The letter still has room.
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let editor = try #require(all(in: host).compactMap { $0 as? EditorCanvas }.first)
        #expect(editor.frame.height > 100)
    }
}
