import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The steps of writing a letter, with a stand-in for the core's letters.
@MainActor
@Suite struct LetterComposerTests {
    private let mac: TestMac
    private var mail: FakeLetters { mac.mail }
    private var composer: LetterComposer { mac.composer }
    private var notes: NotesModel { mac.app.notes! }
    private var titles: [String] { notes.notes.map(\.title) }

    init() async throws {
        mac = try TestMac()
        mac.scheduler = ManualScheduler()
        mac.store.session = session("token")
        _ = mac.letters
        try mac.flow.account.restore()
        try await mac.wait { !mac.letters.isExchanging }
    }

    /// The bodies of all notes, also of those that the list doesn't have yet.
    private var bodies: [String] {
        guard let vault = mac.app.vault else { return [] }
        return vault.recentNotes(limit: 99).compactMap { try? vault.note(id: $0.id).body }
    }

    /// Closes the letter and lets the list hear of it.
    private func leave() -> Bool {
        defer { (mac.scheduler as? ManualScheduler)?.advance(by: .zero) }
        return composer.leave()
    }

    private func composeNote(_ text: String = "# Hello\n\nBen") throws -> UUID {
        try mac.write(text)
        let id = try #require(notes.notes.first?.id)
        composer.start(.note(id))
        return id
    }

    private func send() async throws {
        composer.send()
        try await mac.wait { !composer.isSending }
    }

    private func address() {
        composer.name = " Ben "
        composer.address = "221B Baker Street"
    }

    @Test func aNoteGoesOutAsACopy() async throws {
        let id = try composeNote()
        #expect(composer.text == "# Hello\n\nBen")
        composer.edit("# Hi\n\nBen", generation: composer.generation)
        #expect(composer.title == "Hi")
        address()
        try await send()
        #expect(composer.screen == .sent)
        #expect(composer.sentTo == "Ben")
        #expect(mail.written == [.init(recipient: .person(name: " Ben ", address: "221B Baker Street"), title: "Hi", body: "# Hi\n\nBen")])
        composer.stop()
        #expect(composer.source == nil && composer.address.isEmpty)
        #expect(titles == ["Hello"])
        #expect(try mac.app.vault?.note(id: id).body == "# Hello\n\nBen")
    }

    @Test(arguments: [
        ("Hello\n\nBen", "# Hello\n\nBen"), ("- Hello\nBen", "# Hello\nBen"), ("Hello\n---\nBen", "# Hello\nBen"),
        ("# Hello\n\nBen", "# Hello\n\nBen"), ("", ""), ("# \n\nBen", "# \n\nBen"),
    ])
    func aLetterStartsWithTheTitleOfItsNote(note: String, text: String) throws {
        let id = try composeNote(note)
        #expect(composer.text == text)
        #expect(composer.leave())
        #expect(try mac.app.vault?.note(id: id).body == note)
    }

    @Test(arguments: ["Dear Ben", "\n\nDear Ben", "# \n\nDear Ben"])
    func theTitleCanBeDeleted(text: String) async throws {
        let id = try composeNote("# Hello\n\nDear Ben")
        composer.edit(text, generation: composer.generation)
        #expect(composer.title == "")
        // The note that keeps it has one, as every note does.
        composer.save()
        let kept = try #require(mac.app.vault?.recentNotes(limit: 9).first { $0.id != id })
        #expect(kept.title == NoteTitle.title(of: text))
        address()
        try await send()
        #expect(composer.screen == .sent)
        #expect(mail.written.map(\.title) == [""] && mail.written.map(\.body) == [text])
        #expect(leave())
        #expect(titles == ["Hello"])
        #expect(try mac.app.vault?.note(id: id).body == "# Hello\n\nDear Ben")
    }

    @Test func anUnsavedNoteIsCopiedAsItIsOnScreen() throws {
        let id = try composeNote()
        composer.stop()
        notes.openNote(id)
        notes.edit(id, text: "# Hello\n\nBen and Cleo")
        composer.start(.note(id))
        #expect(composer.text == "# Hello\n\nBen and Cleo")
        #expect(notes.openNoteID == id)
    }

    @Test(arguments: ["# Hello\n\nBen", "Hello\n\nBen", ""])
    func aCopyThatWasNotChangedIsNotKept(text: String) async throws {
        _ = try composeNote(text)
        let start = composer.text
        #expect(composer.leave())
        #expect(notes.notes.count == 1)

        // Neither is one whose changes were undone, also after they were saved.
        composer.start(.note(notes.notes[0].id))
        composer.edit("# Something else", generation: composer.generation)
        composer.save()
        #expect(bodies.count == 2)
        // The list hears of it later, so that typing isn't held up.
        #expect(notes.notes.count == 1)
        composer.edit(start, generation: composer.generation)
        #expect(leave())
        #expect(bodies.count == 1)
        #expect(notes.notes.count == 1)
        #expect(try mac.app.vault?.note(id: notes.notes[0].id).body == text)
    }

    private enum Elsewhere: CaseIterable { case note, folder, inbox, search, newNote, newFolder, letter }

    private func go(_ place: Elsewhere) throws {
        switch place {
        case .note: notes.openNote(try #require(notes.notes.last { $0.id != notes.openNoteID }?.id))
        case .folder: notes.selectSidebar(.allNotes)
        case .inbox: notes.selectSidebar(.inbox)
        case .search: notes.searchText = "o"
        case .newNote: notes.createNote(in: nil)
        case .newFolder: notes.createFolder(in: nil)
        case .letter: composer.start(.reply(letter("Other").entry))
        }
    }

    @Test(arguments: Elsewhere.allCases, [true, false])
    private func goingElsewhereKeepsAChangedLetter(place: Elsewhere, isNoteOpen: Bool) throws {
        try mac.write("# Other")
        let id = try composeNote()
        if isNoteOpen { notes.openNote(id); composer.start(.note(id)) }
        #expect(notes.isWritingLetter)
        #expect(notes.moveTarget == nil && notes.deletionTarget == nil && !notes.isNoteShown)
        composer.edit("# Hello\n\nBen, half a letter", generation: composer.generation)
        try go(place)
        #expect(notes.isWritingLetter == (place == .letter))
        let bodies = try mac.app.vault!.recentNotes(limit: 9).map { try mac.app.vault!.note(id: $0.id).body }
        #expect(bodies.count { $0 == "# Hello\n\nBen, half a letter" } == 1)
        #expect(bodies.contains("# Hello\n\nBen"))
    }

    @Test(arguments: Elsewhere.allCases)
    private func aLetterThatCannotBeKeptStays(place: Elsewhere) throws {
        try mac.write("# Other")
        let id = try composeNote()
        notes.openNote(id)
        composer.start(.note(id))
        let tooLong = "# Hello\n\n" + String(repeating: "x", count: Int(mac.app.vault!.maxNoteBytes()))
        composer.edit(tooLong, generation: composer.generation)
        try go(place)
        #expect(composer.source == .note(id) && composer.text == tooLong)
        #expect(composer.isLeavingBlocked && composer.saveFailure != nil)
        #expect(notes.isWritingLetter && notes.openNoteID == id)
        composer.discard()
        #expect(!notes.isWritingLetter && !composer.isLeavingBlocked)
        #expect(titles.sorted() == ["Hello", "Other"])
    }

    @Test func aNoteThatCannotBeSavedStaysUnderTheLetter() throws {
        let id = try composeNote()
        composer.stop()
        notes.openNote(id)
        notes.edit(id, text: String(repeating: "x", count: Int(mac.app.vault!.maxNoteBytes()) + 1))
        composer.start(.note(id))
        #expect(composer.leave())
        #expect(notes.openNoteID == id && notes.text.count > 9)
        composer.start(.note(id))
        notes.selectSidebar(.inbox)
        #expect(notes.isLeavingBlocked && notes.openNoteID == id && !notes.isWritingLetter)
    }

    // MARK: Whom it was for

    @Test func theAddresseeIsRememberedWithTheText() throws {
        let id = try composeNote()
        address()
        // To look something up, for example.
        notes.selectSidebar(.inbox)
        #expect(composer.address.isEmpty)
        composer.start(.note(id))
        #expect(composer.name == " Ben " && composer.address == "221B Baker Street")
        composer.leave()
        notes.selectSidebar(.allNotes)
        composer.start(.note(id))
        #expect(composer.name == " Ben ")

        // A changed text has a note of its own, and the addressee goes with it.
        composer.edit("# Hello\n\nBen, half", generation: composer.generation)
        #expect(leave())
        composer.start(.note(id))
        #expect(composer.name.isEmpty && composer.address.isEmpty)
        composer.stop()
        composer.start(.note(try #require(notes.notes.first { $0.id != id }?.id)))
        #expect(composer.text == "# Hello\n\nBen, half")
        #expect(composer.name == " Ben " && composer.address == "221B Baker Street")
    }

    @Test func aKeptReplyGoesToTheSameContact() async throws {
        let entry = letter("Hello").entry
        let contact = try #require(entry.contact)
        // Contacts come from an exchange, so these are made up.
        try await lockAndUnlock(people: [Contact(id: contact, name: "Ben", isNameConfirmed: true)])
        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        #expect(leave())
        composer.start(.note(try #require(notes.notes.first?.id)))
        #expect(composer.recipient == .contact(contact))
    }

    @Test func aSentLetterIsNotRemembered() async throws {
        let id = try composeNote()
        address()
        try await send()
        composer.stop()
        composer.start(.note(id))
        #expect(composer.name.isEmpty && composer.address.isEmpty)
    }

    @Test(arguments: [false, true])
    func lockingAndSigningOutForgetTheAddressee(unlockingWithTouchID: Bool) async throws {
        let id = try composeNote()
        address()
        try await lockAndUnlock(withTouchID: unlockingWithTouchID)
        composer.start(.note(id))
        #expect(composer.name.isEmpty && composer.address.isEmpty)

        address()
        composer.stop()
        composer.start(.note(id))
        #expect(!composer.address.isEmpty)
        // Also in the letter that is open then.
        try await mac.flow.account.signOut()
        #expect(composer.name.isEmpty && composer.address.isEmpty)
        composer.stop()
        try await mac.flow.account.signIn(name: "Cleo", address: "address", password: "password")
        composer.start(.note(id))
        #expect(composer.name.isEmpty && composer.address.isEmpty)
    }

    /// As Lock Now does.
    private func lockAndUnlock(people: [Contact] = [], withTouchID: Bool = false) async throws {
        if !mac.app.isLockOn {
            try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
            try await mac.flow.account.turnOnLock(password: "password")
            if withTouchID { try await mac.flow.account.turnOnTouchID(password: "password") }
        }
        composer.stop()
        try mac.flow.account.lockNow()
        mac.app.contents = {
            let vault = TestVault($0)
            vault.people = people
            return vault
        }
        try await unlock(withTouchID: withTouchID)
    }

    private func unlock(withTouchID: Bool) async throws {
        if withTouchID {
            #expect(await mac.flow.unlockWithTouchID() == nil)
            #expect(mac.enclave.prompts == 1)
        } else {
            #expect(await mac.flow.unlock(password: "password") == nil)
        }
        #expect(mac.app.notes != nil)
    }

    /// Signing up from the letter can move the notes to another key.
    @Test func theLetterStaysWhileTheNotesMoveToAnAccount() async throws {
        _ = try composeNote()
        composer.edit("# Hello\n\nBen, half", generation: composer.generation)
        let old = notes
        #expect(try await mac.app.useVaultKey(Data(repeating: 9, count: 32)) == nil)
        #expect(notes !== old && notes.isWritingLetter)
        #expect(composer.text == "# Hello\n\nBen, half")
        notes.selectSidebar(.inbox)
        #expect(composer.source == nil)
        (mac.scheduler as? ManualScheduler)?.advance(by: .zero)
        notes.selectSidebar(.allNotes)
        #expect(titles == ["Hello", "Hello"])
    }

    @Test func aWrongNameOrAddressCanBeCorrected() async throws {
        _ = try composeNote()
        mail.writeError = .Recipient(problem: .TooShort(field: .address, min: 12, actual: 3))
        try await send()
        #expect(composer.failedField == .address)
        mail.writeError = .ToYourself
        try await send()
        #expect(composer.failedField == .name)
        #expect(mail.waiting.isEmpty)

        mail.writeError = nil
        address()
        mail.onExchange = { letters, _ in
            for index in letters.waiting.indices { letters.waiting[index].status = .noSuchPerson }
            return lettersReport()
        }
        try await send()
        #expect(composer.screen == .writing)
        #expect(composer.failure?.hasPrefix("Nobody has this name and address") == true)
        // It stays in Sent, until the corrected one takes its place.
        #expect(mail.waiting.count == 1)
        mail.onExchange = { _, _ in lettersReport(.Offline(message: "")) }
        composer.address = "221 Baker Street"
        try await send()
        guard case .waiting(let letter) = composer.screen else { throw TestMac.TimedOut() }
        #expect(mail.waiting.map(\.id) == [letter.id])
        #expect(mac.letters.status(of: letter).contains("when you’re online"))
        #expect(mail.written.count == 2)
    }

    @Test func aWaitingLetterCanGoToSomeoneElse() async throws {
        let id = try mail.write(to: .person(name: "Bne", address: "221B Baker Street"), title: "Hello", body: "# Hello")
        mail.waiting[0].status = .noSuchPerson
        composer.start(.waiting(mail.waiting[0]))
        #expect(composer.text == "# Hello" && composer.name == "Bne")
        composer.name = "Ben"
        composer.address = "221B Baker Street"
        try await send()
        #expect(composer.screen == .sent)
        #expect(!mail.waiting.contains { $0.id == id })
        #expect(mail.written.last?.body == "# Hello")
    }

    @Test func aReplyKeepsItsTextAsANoteUntilItIsSent() async throws {
        let entry = letter("Hello").entry
        composer.start(.reply(entry))
        #expect(composer.text == "# Re: Hello\n\n")
        // Nothing was typed, so nothing is kept.
        #expect(composer.stop())
        #expect(titles.isEmpty)

        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        #expect(leave())
        #expect(titles == ["Re: Hello"])

        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nOne", generation: composer.generation)
        composer.save()
        // What hasn't been saved yet goes out too.
        composer.edit("# Re: Hello\n\nTwo", generation: composer.generation)
        #expect(bodies.count == 2)
        // Something that a closed editor still says.
        composer.edit("# Old", generation: composer.generation - 1)
        try await send()
        #expect(mail.written == [.init(recipient: .reply(letter: entry.id), title: "Re: Hello", body: "# Re: Hello\n\nTwo")])
        #expect(leave())
        #expect(titles == ["Re: Hello"])
        #expect(bodies == ["# Re: Hello\n\nHi"])
    }

    @Test func answersToAnswersHaveOneRe() {
        #expect(LetterComposer.openingLine(for: "Re: Hello") == "# Re: Hello\n\n")
        // Neither has a title.
        #expect(LetterComposer.openingLine(for: "") == "")
        // The title of the answer is the same text, not formatted.
        for title in ["*a* `b`", "~~a~~", "[a](b)", "2 * 3 # 4"] {
            #expect(NoteTitle.title(of: LetterComposer.openingLine(for: title)) == "Re: \(title)")
        }
        #expect(LetterComposer.openingLine(for: "2 * 3 # 4") == "# Re: 2 * 3 # 4\n\n")
    }

    @Test func lettersAreTurnedOnBeforeTheFirstOne() async throws {
        mail.onExchange = { _, _ in lettersReport(.NeedsPassword) }
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.needsPassword }
        try await mac.wait { !mac.letters.isExchanging }
        _ = try composeNote()
        address()
        try await send()
        #expect(composer.failedField == .password)
        composer.password = "wrong"
        mail.passwordError = .WrongPassword
        try await send()
        #expect(composer.failedField == .password)
        #expect(mail.written.isEmpty)
        mail.passwordError = nil
        mail.onExchange = { letters, _ in
            letters.waiting = []
            return lettersReport()
        }
        try await send()
        #expect(composer.screen == .sent)
        #expect(composer.password.isEmpty)
    }

    @Test func closingWhileSendingLetsTheLetterGo() async throws {
        let gate = Gate()
        mail.onExchange = { letters, _ in
            await gate.wait()
            letters.waiting = []
            return lettersReport()
        }
        composer.start(.reply(letter("Hello").entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        composer.send()
        try await mac.wait { composer.screen == .sending }
        #expect(composer.stop())
        #expect(titles.isEmpty)
        // The user writes another letter meanwhile.
        _ = try composeNote()
        gate.open()
        try await mac.wait { !mac.letters.isExchanging }
        #expect(mail.waiting.isEmpty)
        #expect(composer.screen == .writing && composer.source != nil)
    }

    @Test func signingOutMeanwhileIsNotTakenForSent() async throws {
        let gate = Gate()
        mail.onExchange = { _, _ in
            await gate.wait()
            return lettersReport()
        }
        _ = try composeNote()
        address()
        composer.send()
        try await mac.wait { composer.screen == .sending }
        try await mac.flow.account.signOut()
        gate.open()
        try await mac.wait { !composer.isSending }
        #expect(composer.screen == .unknown)
    }

    @Test func aWaitingLetterWithoutATitleStaysWithoutOne() throws {
        let id = try mail.write(to: .person(name: "Bne", address: "221B Baker Street"), title: "", body: "Dear Ben")
        mail.waiting[0].status = .noSuchPerson
        composer.start(.waiting(mail.waiting[0]))
        #expect(mail.waiting[0].id == id && composer.text == "Dear Ben" && composer.title == "")
        // Nothing has changed.
        #expect(composer.leave())
        #expect(bodies.isEmpty)
    }

    @Test(arguments: ["", "# ", "#", "\n\n", "# \n\n"]) func anEmptyLetterIsNotSent(text: String) async throws {
        composer.start(.reply(letter("").entry))
        #expect(composer.text.isEmpty)
        composer.edit(text, generation: composer.generation)
        try await send()
        #expect(composer.failedField == .text)
        #expect(mail.written.isEmpty)
    }

    @Test(arguments: [false, true])
    func lockingKeepsAReplyAsANote(unlockingWithTouchID: Bool) async throws {
        let account = mac.flow.account
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        if unlockingWithTouchID { try await account.turnOnTouchID(password: "password") }
        composer.start(.reply(letter("Hello").entry))
        composer.edit("# Re: Hello\n\nDear Ben", generation: composer.generation)
        // As Lock Now does.
        #expect(composer.save())
        composer.stop()
        try account.lockNow()
        #expect(composer.text.isEmpty && composer.source == nil)
        try await unlock(withTouchID: unlockingWithTouchID)
        #expect(titles == ["Re: Hello"])
        // The next letter works as before, and going elsewhere still closes it.
        try composer.start(.note(#require(notes.notes.first?.id)))
        #expect(composer.text == "# Re: Hello\n\nDear Ben" && notes.isWritingLetter)
        notes.selectSidebar(.inbox)
        #expect(composer.source == nil && !notes.isWritingLetter)
    }
}
