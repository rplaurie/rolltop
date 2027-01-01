import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// Reading and writing letters in several windows.
@MainActor
@Suite struct LetterWindowsTests {
    private let mac: TestMac
    private let hello = letter("Hello"), older = letter("Older", isRead: true, date: .now.addingTimeInterval(-9000))
    private var app: AppModel { mac.app }

    init() async throws {
        mac = try TestMac()
        try mac.write("# One\n1")
        let mail = [hello, older]
        app.contents = {
            let vault = TestVault($0)
            vault.mail = mail
            return vault
        }
        // The notes open again, now with the letters.
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try first.selectSidebar(.inbox)
        #expect(try first.mailbox.rows.count == 2)
    }

    private var first: NotesModel { get throws { try #require(app.notes) } }

    private func window(_ id: UUID?) throws -> NotesModel {
        let id = try #require(id), model = try #require(app.notes(inWindow: id))
        model.windowDidComeToFront()
        return model
    }

    private func openLetter(_ letter: Letter) throws -> NotesModel {
        try window(app.addWindow(showingLetter: letter.entry.id, from: first))
    }

    private func write(_ source: LetterComposer.Source) throws -> (NotesModel, LetterComposer) {
        let model = try window(mac.composers.startInNewWindow(source, from: first))
        return (model, mac.composers.composer(in: model))
    }

    private func type(_ text: String, in composer: LetterComposer) {
        composer.edit(composer.text + text, generation: composer.generation)
    }

    private var drafts: [String] {
        guard let vault = app.vault else { return [] }
        return ((try? vault.drafts()) ?? []).compactMap { try? vault.draft(id: $0.id).body }
    }

    // MARK: Reading

    @Test func aLetterOpensInAWindowOfItsOwn() async throws {
        let second = try openLetter(hello)
        #expect(second.isLetterOpen && second.mailbox.openLetter?.body == hello.body)
        #expect(!second.sidebar.isShown && second.sidebarSelection == .inbox && second.windowTitle == "Rolltop 2")
        // It is read now, which the first window's list shows too.
        #expect(try first.mailbox.openLetter == nil)
        try await mac.wait { try! first.mailbox.rows.map(\.isUnread) == [false, false] }
        // It shows the list after the letter, as the first one does.
        second.mailbox.closeLetter()
        #expect(!second.isDone && second.mailbox.rows.count == 2)
    }

    @Test func aLetterThatShowsComesToTheFront() throws {
        let second = try openLetter(hello)
        try first.windowDidComeToFront()
        #expect(try app.addWindow(showingLetter: hello.entry.id, from: first) == nil)
        #expect(app.frontNotes === second)
        try first.windowDidComeToFront()
        try first.openLetter(hello.entry.id)
        #expect(try app.frontNotes === second && first.mailbox.openLetter == nil)
        try first.openLetter(older.entry.id)
        #expect(try first.mailbox.openLetter?.row.id == older.entry.id)

        // Under an answer it can't be read, so it opens elsewhere too.
        mac.composers.start(.reply(hello.entry), in: second)
        try first.windowDidComeToFront()
        try first.mailbox.closeLetter()
        try first.openLetter(hello.entry.id)
        #expect(try app.frontNotes === first && first.isLetterOpen && second.isWritingLetter)
    }

    @Test func aLetterThatIsGoneOpensNothing() throws {
        let vault = try #require(first.vault as? TestVault)
        vault.mail.removeFirst()
        #expect(try app.addWindow(showingLetter: hello.entry.id, from: first) == nil)
        #expect(try app.allWindows.count == 1 && first.mailbox.errorMessage != nil)
        try first.selectSidebar(.allNotes)
        #expect(try app.addWindow(showingLetter: older.entry.id, from: first) == nil)
    }

    // MARK: Writing

    @Test func anAnswerInTheWindowOfItsLetter() throws {
        let second = try openLetter(hello), composer = mac.composers.composer(in: second)
        mac.composers.start(.reply(hello.entry), in: second)
        #expect(second.isWritingLetter && composer.text == "# Re: Hello\n\n" && composer.recipientName == "Ben")
        #expect(try !first.isWritingLetter && mac.composer.source == nil)
        // The letter is there again after it, and the window stays.
        composer.leave()
        #expect(second.isLetterOpen && !second.isDone)
    }

    @Test func anAnswerInAWindowOfItsOwn() async throws {
        try first.openLetter(hello.entry.id)
        let (second, composer) = try write(.reply(hello.entry))
        // The letter can be read next to it.
        #expect(try first.isLetterOpen && !first.isWritingLetter && second.isWritingLetter && !second.isDone)
        type("Dear Ben", in: composer)
        composer.send()
        try await mac.wait { !composer.isSending }
        #expect(mac.mail.written.map(\.body) == ["# Re: Hello\n\nDear Ben"])
        #expect(mac.mail.written.map(\.recipient) == [.reply(letter: hello.entry.id)])
        #expect(second.isDone && drafts.isEmpty && mac.composer.sentCount == 1)
    }

    /// A window for a letter is like any other once the user has gone somewhere else in it.
    @Test func theWindowStaysForWhatElseIsInIt() throws {
        let (second, composer) = try write(.reply(hello.entry))
        type("Dear Ben", in: composer)
        second.selectSidebar(.drafts)
        #expect(!second.isWritingLetter && !second.isDone)
        #expect(drafts == ["# Re: Hello\n\nDear Ben"])

        let (third, other) = try write(.blank)
        // Another letter takes the place of the first one.
        other.start(.reply(older.entry))
        #expect(!third.isDone)
        // The user has to be able to read this.
        third.errorMessage = "No"
        other.leave()
        #expect(!third.isDone)
        third.errorMessage = nil
        #expect(third.isDone)
        // Without other windows, the app would quit.
        third.stayOpen()
        #expect(!third.isDone)
    }

    @Test func eachWindowWritesItsOwnLetter() throws {
        let (second, composer) = try write(.reply(hello.entry))
        mac.composers.start(.blank, in: try first)
        type("Second", in: composer)
        type("First", in: mac.composer)
        #expect(try first.isWritingLetter && second.isWritingLetter)
        #expect(mac.composers.save() == nil)
        #expect(Set(drafts) == ["# Re: Hello\n\nSecond", "First"])
        mac.composer.leave()
        #expect(try !first.isWritingLetter && second.isWritingLetter)
    }

    /// Otherwise the two would be saved over each other, or sent twice.
    @Test func aLetterIsWrittenInOneWindowAtMost() throws {
        let (second, composer) = try write(.reply(hello.entry))
        try first.windowDidComeToFront()
        #expect(try !mac.composers.start(.reply(hello.entry), in: first))
        #expect(try app.frontNotes === second && !first.isWritingLetter)
        #expect(try mac.composers.startInNewWindow(.reply(hello.entry), from: first) == nil)

        // The answer is a draft by now.
        type("Dear Ben", in: composer)
        composer.save()
        let draft = try #require(app.vault?.drafts().first?.id)
        try first.windowDidComeToFront()
        #expect(try !mac.composers.start(.draft(draft), in: first))
        #expect(app.frontNotes === second && app.allWindows.count == 2)

        // It can open anywhere once that window is closed.
        app.windowDidClose(second)
        #expect(composer.source == nil)
        #expect(try mac.composers.start(.draft(draft), in: first))
        #expect(mac.composer.text == "# Re: Hello\n\nDear Ben" && mac.composer.recipientName == "Ben")
        #expect(try mac.composers.startInNewWindow(.reply(hello.entry), from: first) == nil)
    }

    @Test func aLetterThatCameBackIsChangedOnce() throws {
        _ = try mac.mail.write(to: .person(name: "Bne", address: "1 Nile Road"), title: "Back", body: "# Back")
        mac.mail.waiting[0].status = .noSuchPerson
        let waiting = mac.mail.waiting[0]
        let (second, _) = try write(.waiting(waiting))
        #expect(try !mac.composers.start(.waiting(waiting), in: first))
        #expect(app.frontNotes === second)
    }

    @Test func aDraftThatIsGoneOpensNothing() throws {
        #expect(try mac.composers.startInNewWindow(.draft(UUID()), from: first) == nil)
        #expect(try app.allWindows.count == 1 && first.errorMessage != nil)
    }

    /// Whom a letter is for stays with it in every window, and is forgotten in all at once.
    @Test func theRecipientIsRememberedForAllWindows() throws {
        let (second, composer) = try write(.blank)
        (composer.name, composer.address) = ("Cleo", "1 Nile Road")
        type("Dear Cleo", in: composer)
        app.windowDidClose(second)
        let draft = try #require(app.vault?.drafts().first?.id)
        mac.composers.start(.draft(draft), in: try first)
        #expect(mac.composer.name == "Cleo" && mac.composer.address == "1 Nile Road")
        let (_, other) = try write(.blank)
        other.name = "Dora"
        mac.composers.forgetAddressees()
        #expect(mac.composer.name.isEmpty && other.name.isEmpty)
    }

    @Test func aDraftThatIsDeletedInAnotherWindow() async throws {
        let (_, composer) = try write(.blank)
        type("Dear Ben", in: composer)
        composer.save()
        // The list has it at once, although it was last read before the letter.
        try first.selectSidebar(.drafts)
        let row = try #require(first.mailbox.rows.first)
        try first.mailbox.requestDeletion(of: row)
        try first.mailbox.confirmDeletion()
        try await mac.wait { composer.isDraftGone }
        #expect(composer.text == "Dear Ben")
    }

    // MARK: The vault

    @Test func aClosedWindowKeepsItsLetterAsADraft() throws {
        mac.composers.start(.blank, in: try first)
        type("First", in: mac.composer)
        let (second, composer) = try write(.blank)
        type("Second", in: composer)
        app.windowDidClose(second)
        #expect(drafts == ["Second"] && app.allWindows.count == 1)
        app.windowDidClose(try first)
        #expect(Set(drafts) == ["First", "Second"])
        #expect(try mac.composer.source == nil && !first.isWritingLetter)
    }

    /// Signing in can do that, and the notes close for a moment.
    @Test func windowsComeBackAfterAMoveToAnotherKey() async throws {
        let reading = try openLetter(older), (writing, composer) = try write(.reply(hello.entry))
        type("Dear Ben", in: composer)
        let both = try openLetter(hello)
        mac.composers.start(.blank, in: both)
        _ = try await app.useVaultKey(Data(repeating: 7, count: 32))
        let new = try #require(app.notes(inWindow: writing.id))
        #expect(new.store === app.notes?.store && new.isWritingLetter && !new.isDone)
        #expect(app.notes(inWindow: reading.id)?.mailbox.openLetter?.row.id == older.entry.id)
        #expect(composer.text == "# Re: Hello\n\nDear Ben")
        #expect(composer.save() && drafts == ["# Re: Hello\n\nDear Ben"])
        composer.leave()
        #expect(new.isDone)
        let other = try #require(app.notes(inWindow: both.id))
        #expect(other.isWritingLetter && !other.isLetterOpen)
        mac.composers.composer(in: other).leave()
        #expect(other.isLetterOpen && !other.isDone)
    }
}
