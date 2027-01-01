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
        try await mac.flow.account.restore()
        try await mac.wait { mac.letters.isIdle }
    }

    /// The texts of all drafts.
    private var drafts: [String] {
        guard let vault = mac.app.vault else { return [] }
        return ((try? vault.drafts()) ?? []).compactMap { try? vault.draft(id: $0.id).body }
    }

    /// The drafts in the list.
    private var listed: [DraftEntry] { notes.mailbox.drafts }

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

    /// Lets the server say that nobody has the name and address of a letter.
    private func returnLetters() {
        mail.onExchange = { letters, _ in
            for index in letters.waiting.indices { letters.waiting[index].status = .noSuchPerson }
            return lettersReport()
        }
    }

    private func address() {
        composer.name = " Ben "
        composer.address = "221B Baker Street"
    }

    @Test func aNewLetterGoesStraightToTheRecipient() async throws {
        composer.start(.blank)
        #expect(composer.text.isEmpty && composer.recipient == .person)
        #expect(composer.leave())
        #expect(drafts.isEmpty)

        composer.start(.blank)
        composer.edit("Dear Ben,", generation: composer.generation)
        #expect(composer.save())
        #expect(drafts == ["Dear Ben,"])
        address()
        try await send()
        #expect(mail.written == [.init(recipient: .person(name: " Ben ", address: "221B Baker Street"), title: "", body: "Dear Ben,")])
        #expect(composer.source == nil && drafts.isEmpty && titles.isEmpty)
    }

    @Test func anotherNewLetterKeepsTheFirstAsADraft() throws {
        composer.start(.blank)
        let first = composer.generation
        composer.edit("Dear Ben,", generation: first)
        address()
        composer.start(.blank)
        composer.edit("Late edit", generation: first)
        #expect(composer.text.isEmpty && composer.name.isEmpty && composer.address.isEmpty)
        #expect(drafts == ["Dear Ben,"])
        composer.start(.draft(try #require(listed.first?.id)))
        #expect(composer.text == "Dear Ben," && composer.name == " Ben ")
    }

    @Test func aNoteGoesOutAsACopy() async throws {
        let id = try composeNote()
        #expect(composer.text == "# Hello\n\nBen")
        composer.edit("# Hi\n\nBen", generation: composer.generation)
        #expect(composer.title == "Hi")
        address()
        try await send()
        #expect(composer.sentCount == 1)
        #expect(mail.written == [.init(recipient: .person(name: " Ben ", address: "221B Baker Street"), title: "Hi", body: "# Hi\n\nBen")])
        // It closes at once.
        #expect(composer.source == nil && composer.address.isEmpty)
        #expect(titles == ["Hello"] && drafts.isEmpty)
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
        // The draft that keeps it has none either, and shows how it starts.
        composer.save()
        let kept = try #require(mac.app.vault?.drafts().first)
        #expect(kept.title == "" && kept.preview == "Dear Ben")
        address()
        try await send()
        #expect(composer.source == nil && drafts.isEmpty)
        #expect(mail.written.map(\.title) == [""] && mail.written.map(\.body) == [text])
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
        #expect(drafts == ["# Something else"])
        // The list hears of it once the letter closes.
        #expect(listed.isEmpty)
        composer.edit(start, generation: composer.generation)
        #expect(composer.leave())
        #expect(drafts.isEmpty && listed.isEmpty)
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
        #expect(drafts == ["# Hello\n\nBen, half a letter"])
        // The note stays as it was.
        #expect(try mac.app.vault?.note(id: id).body == "# Hello\n\nBen")
    }

    @Test(arguments: Elsewhere.allCases)
    private func aLetterThatCannotBeKeptStays(place: Elsewhere) throws {
        try mac.write("# Other")
        let id = try composeNote()
        notes.openNote(id)
        composer.start(.note(id))
        let tooLong = "# Hello\n\n" + String(repeating: "x", count: maxNoteBytes)
        composer.edit(tooLong, generation: composer.generation)
        try go(place)
        #expect(composer.source == .note(id) && composer.text == tooLong)
        #expect(composer.isLeavingBlocked && composer.saveFailure != nil)
        #expect(notes.isWritingLetter && notes.openNoteID == id)
        composer.closeWithoutSaving()
        #expect(!notes.isWritingLetter && !composer.isLeavingBlocked)
        #expect(titles.sorted() == ["Hello", "Other"])
    }

    @Test func aNoteThatCannotBeSavedStaysUnderTheLetter() throws {
        let id = try composeNote()
        composer.stop()
        notes.openNote(id)
        notes.edit(id, text: String(repeating: "x", count: maxNoteBytes + 1))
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

        // A changed text has a draft of its own, and the addressee goes with it.
        composer.edit("# Hello\n\nBen, half", generation: composer.generation)
        #expect(composer.leave())
        composer.start(.note(id))
        #expect(composer.name.isEmpty && composer.address.isEmpty)
        composer.stop()
        composer.start(.draft(try #require(listed.first?.id)))
        #expect(composer.text == "# Hello\n\nBen, half")
        #expect(composer.name == " Ben " && composer.address == "221B Baker Street")
    }

    @Test func aKeptReplyStillAnswersTheLetter() async throws {
        let answered = letter("Hello")
        let entry = answered.entry
        try await lockAndUnlock(letters: [answered])
        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        #expect(composer.leave())
        #expect(listed.first?.answers?.letter == entry.id)
        // Also after the notes were locked: it is in the draft itself.
        try await lockAndUnlock(letters: [answered])
        composer.start(.draft(try #require(listed.first?.id)))
        #expect(composer.recipient == .sender && composer.text == "# Re: Hello\n\nHi")
        composer.edit("# Re: Hello\n\nHi Ben", generation: composer.generation)
        try await send()
        #expect(mail.written.last?.recipient == .reply(letter: entry.id))
        #expect(drafts.isEmpty)
    }

    @Test func aReplyFindsItsRecipientWithoutTheLetter() async throws {
        let answered = letter("Hello")
        try await lockAndUnlock(letters: [answered])
        composer.start(.reply(answered.entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        #expect(composer.leave())
        try await lockAndUnlock(letters: [])
        try #require(notes.vault as? TestVault).answeredContact = lettersContact
        composer.start(.draft(try #require(listed.first?.id)))
        try await send()
        #expect(mail.written.last?.recipient == .contact(id: lettersContact))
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
    private func lockAndUnlock(letters: [Letter] = [], withTouchID: Bool = false) async throws {
        if !mac.app.isLockOn {
            try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
            try await mac.flow.account.turnOnLock(password: "password")
            if withTouchID { try await mac.flow.account.turnOnTouchID(password: "password") }
        }
        composer.stop()
        try mac.flow.account.lockNow()
        mac.app.contents = {
            let vault = TestVault($0)
            vault.mail = letters
            return vault
        }
        try await unlock(withTouchID: withTouchID)
    }

    private func unlock(withTouchID: Bool) async throws {
        if withTouchID {
            #expect(await mac.unlockWithTouchID() == nil)
            #expect(mac.enclave.prompts == 1)
        } else {
            #expect(await mac.unlock(password: "password") == nil)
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
        #expect(drafts == ["# Hello\n\nBen, half"] && listed.count == 1)
    }

    @Test func aWrongNameOrAddressCanBeCorrected() async throws {
        _ = try composeNote()
        address()
        mail.writeError = .Recipient(problem: .TooShort(field: .address, min: 12))
        try await send()
        #expect(composer.failedField == .address)
        mail.writeError = .ToYourself
        try await send()
        #expect(composer.failedField == .name)
        #expect(mail.waiting.isEmpty)

        // It's there until the user has changed what it is about.
        composer.didEdit(.address)
        composer.edit("# Hello\n\nBen!", generation: composer.generation)
        #expect(composer.source != nil && composer.failedField == .name)
        composer.edit("# Hello\n\nBen", generation: composer.generation)
        composer.didEdit(.name)
        #expect(composer.failure == nil && composer.failedField == nil)

        mail.writeError = nil
        address()
        returnLetters()
        try await send()
        #expect(composer.source == nil)
        try await mac.wait { mac.letters.returned != nil }
        let returned = try #require(mac.letters.returned)
        // It stays in Sent, until the corrected one takes its place.
        #expect(mail.waiting.count == 1)
        composer.start(.waiting(returned))
        #expect(mac.letters.returned == nil)
        #expect(composer.text == "# Hello\n\nBen")
        #expect(composer.failedField == .name)
        #expect(composer.failure?.hasPrefix("Nobody has this name and address") == true)
        #expect(composer.name == "Ben" && composer.address == "221B Baker Street")
        mail.onExchange = { _, _ in lettersReport(.Offline(message: "")) }
        composer.address = "221 Baker Street"
        try await send()
        try await mac.wait { mac.letters.isIdle }
        let letter = try #require(mac.letters.waiting.first)
        #expect(mail.waiting.map(\.id) == [letter.id] && letter.id != returned.id)
        #expect(mac.letters.status(of: letter).contains("when you’re online"))
        #expect(mac.letters.returned == nil)
        #expect(mail.written.count == 2)
    }

    /// Such a letter can come back long after it was sent.
    @Test func aReturnedLetterIsSaidOnceForEachTry() async throws {
        mail.onExchange = { _, _ in lettersReport(.Offline(message: "")) }
        _ = try composeNote()
        address()
        try await send()
        try await mac.wait { mac.letters.isIdle }
        #expect(mac.letters.returned == nil)
        returnLetters()
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.returned != nil }
        let id = try #require(mac.letters.returned?.id)
        mac.letters.dismissReturned(id)
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.isIdle }
        #expect(mac.letters.returned == nil && mac.letters.waiting.count == 1)
        mac.letters.retry(id)
        try await mac.wait { mac.letters.returned?.id == id }
    }

    @Test func aReturnedAnswerSaysWhoCannotGetIt() async throws {
        let answered = letter("Hello")
        try await lockAndUnlock(letters: [answered])
        let vault = try #require(notes.vault as? TestVault)
        vault.people = [Contact(id: lettersContact, name: "Ben", isNameConfirmed: true)]
        notes.takeInSyncedChanges()
        returnLetters()
        composer.start(.reply(answered.entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        try await send()
        try await mac.wait { mac.letters.returned != nil }
        composer.start(.waiting(try #require(mac.letters.returned)))
        #expect(composer.recipient == .contact(lettersContact))
        #expect(composer.failure?.hasPrefix("“Ben” can’t get letters any more") == true && composer.failedField == .recipient)
    }

    @Test func whatIsMissingIsSaidInOrder() async throws {
        composer.start(.blank)
        for (name, address, text, missing) in [
            ("", "", "", LetterComposer.Field.name), (" \n", "221B Baker Street", "Dear Ben", .name), ("Ben", " \n ", "", .address),
            ("Ben", "221B Baker Street", "", .text),
        ] {
            (composer.name, composer.address) = (name, address)
            composer.edit(text, generation: composer.generation)
            let count = composer.failureCount
            try await send()
            #expect(composer.failedField == missing && composer.failureCount == count + 1 && mail.written.isEmpty)
        }
        // This one isn't in the way of anything.
        composer.edit("Dear Ben", generation: composer.generation)
        #expect(composer.failure == nil)
        try await send()
        #expect(mail.written.count == 1)
    }

    @Test func choosingAContactForgetsWhatWasWrongWithTheAddress() async throws {
        _ = try composeNote()
        composer.name = "Ben"
        try await send()
        #expect(composer.failedField == .address)
        composer.choose(.contact(lettersContact))
        #expect(composer.failure == nil)
        try await send()
        #expect(mail.written.map(\.recipient) == [.contact(id: lettersContact)])
    }

    @Test func whatTheFieldsShowOfAContact() async throws {
        try await lockAndUnlock(letters: [])
        let vault = try #require(notes.vault as? TestVault)
        let ben = Contact(id: lettersContact, name: "Ben", isNameConfirmed: true, address: "221B Baker Street\nLondon")
        let cleo = Contact(id: UUID(), name: "Cleo", isNameConfirmed: false)
        vault.people = [ben, cleo]
        notes.takeInSyncedChanges()
        composer.start(.blank)
        #expect(!composer.isInContacts)
        composer.choose(.contact(ben.id))
        #expect(composer.shownName == "Ben" && composer.shownAddress == ben.address && composer.isInContacts)
        // The same again is no change.
        (composer.shownName, composer.shownAddress) = ("Ben", "221B Baker Street\nLondon")
        #expect(composer.recipient == .contact(ben.id))

        // Their name stays with another address, but not their address with another name.
        composer.shownAddress = "Elsewhere"
        #expect(composer.recipient == .person && composer.name == "Ben" && !composer.isInContacts)
        composer.shownAddress = " 221b baker street london"
        #expect(composer.recipient == .person && composer.isInContacts)
        composer.choose(.contact(ben.id))
        composer.shownName = "Be"
        #expect(composer.recipient == .person && composer.name == "Be" && composer.address.isEmpty)
        #expect(composer.suggestions.contacts == [ben])

        composer.choose(.contact(cleo.id))
        #expect(composer.shownAddress.isEmpty && composer.isInContacts)
        composer.shownAddress = "1 Nile Road"
        composer.edit("Dear Cleo", generation: composer.generation)
        try await send()
        #expect(mail.written.last?.recipient == .person(name: "Cleo", address: "1 Nile Road"))
    }

    @Test func suggestionsAreForgottenWithTheLetter() async throws {
        try await lockAndUnlock(letters: [])
        let vault = try #require(notes.vault as? TestVault)
        vault.people = [Contact(id: lettersContact, name: "Ben", isNameConfirmed: true)]
        notes.takeInSyncedChanges()
        composer.start(.blank)
        composer.shownName = "b"
        #expect(composer.suggestions.isOpen)
        composer.leave()
        #expect(!composer.suggestions.isOpen)
        composer.start(.blank)
        composer.shownName = "b"
        mac.composers.forgetAddressees()
        #expect(!composer.suggestions.isOpen && composer.name.isEmpty)
    }

    @Test func aWaitingLetterCanGoToSomeoneElse() async throws {
        let id = try mail.write(to: .person(name: "Bne", address: "221B Baker Street"), title: "Hello", body: "# Hello")
        mail.waiting[0].status = .noSuchPerson
        composer.start(.waiting(mail.waiting[0]))
        #expect(composer.text == "# Hello" && composer.name == "Bne")
        composer.name = "Ben"
        composer.address = "221B Baker Street"
        try await send()
        #expect(composer.source == nil)
        #expect(!mail.waiting.contains { $0.id == id })
        #expect(mail.written.last?.body == "# Hello")
    }

    @Test func aReplyKeepsItsTextAsADraftUntilItIsSent() async throws {
        let entry = letter("Hello").entry
        composer.start(.reply(entry))
        #expect(composer.text == "# Re: Hello\n\n")
        // Nothing was typed, so nothing is kept.
        #expect(composer.stop())
        #expect(drafts.isEmpty)

        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        #expect(composer.leave())
        #expect(listed.map(\.title) == ["Re: Hello"] && titles.isEmpty)

        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nOne", generation: composer.generation)
        composer.save()
        // What hasn't been saved yet goes out too.
        composer.edit("# Re: Hello\n\nTwo", generation: composer.generation)
        #expect(drafts.count == 2)
        // Something that a closed editor still says.
        composer.edit("# Old", generation: composer.generation - 1)
        try await send()
        #expect(mail.written == [.init(recipient: .reply(letter: entry.id), title: "Re: Hello", body: "# Re: Hello\n\nTwo")])
        #expect(composer.leave())
        #expect(drafts == ["# Re: Hello\n\nHi"])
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
        try await mac.wait { mac.letters.isIdle }
        _ = try composeNote()
        address()
        #expect(!composer.asksForPassword)
        try await send()
        #expect(composer.failedField == .password && composer.asksForPassword)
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
        #expect(composer.source == nil && mail.written.count == 1)
        #expect(composer.password.isEmpty)
    }

    /// A Mac that was signed in before Rolltop kept the user's address.
    private func updatedMac(afterOpening report: LettersReport = lettersReport()) async throws -> TestMac {
        let mac = try TestMac()
        mac.scheduler = ManualScheduler()
        mac.store.session = sessionWithoutAddress("token")
        mac.mail.onExchange = { _, _ in report }
        _ = mac.letters
        try await mac.flow.account.restore()
        try await mac.wait { mac.letters.isIdle }
        return mac
    }

    private func write(_ text: String, on mac: TestMac) {
        mac.composer.start(.blank)
        mac.composer.edit(text, generation: mac.composer.generation)
        (mac.composer.name, mac.composer.address) = ("Ben", "221B Baker Street")
    }

    private func send(on mac: TestMac) async throws {
        mac.composer.send()
        try await mac.wait { !mac.composer.isSending && mac.letters.isIdle }
    }

    @Test(arguments: [false, true])
    func theUsersAddressIsAskedForOnce(keychainFails: Bool) async throws {
        let mac = try await updatedMac()
        let composer = mac.composer
        write("One", on: mac)
        #expect(!composer.asksForOwnAddress)
        try await send(on: mac)
        #expect(composer.failedField == .ownAddress && composer.asksForOwnAddress && !composer.asksForPassword)
        for wrong in ["221B Baker Street", "12 Shady Lane London", "x"] {
            composer.ownAddress = wrong
            try await send(on: mac)
            #expect(composer.failedField == .ownAddress && composer.ownAddress == wrong)
        }
        #expect(mac.mail.written.isEmpty && mac.flow.account.needsAddress)
        composer.ownAddress = " 12 shady lane, \n\nLondon"
        mac.store.isDenied = keychainFails
        try await send(on: mac)
        #expect(composer.source == nil && composer.ownAddress.isEmpty)
        #expect(mac.mail.written.map(\.body) == ["One"])
        #expect(mac.flow.account.session?.address == "12 shady lane,\nLondon")
        #expect(mac.flow.account.session?.token == "token")
        write("Two", on: mac)
        try await send(on: mac)
        #expect(mac.mail.written.count == 2)

        // After that, Rolltop knows it, unless it couldn't be saved.
        mac.store.isDenied = false
        let next = try await mac.relaunched()
        #expect(next.flow.account.signedInName == "Ada Lovelace")
        #expect(next.letters.needsAddress == keychainFails)
    }

    @Test func theAddressAndThePasswordAreAskedForTogether() async throws {
        let mac = try await updatedMac(afterOpening: lettersReport(.NeedsPassword))
        let composer = mac.composer
        write("One", on: mac)
        try await send(on: mac)
        #expect(composer.asksForOwnAddress && composer.asksForPassword && composer.failedField == .ownAddress)
        composer.ownAddress = "12 Shady Lane, London"
        try await send(on: mac)
        #expect(composer.failedField == .password && mac.letters.needsAddress)
        composer.password = "wrong"
        mac.mail.passwordError = .WrongPassword
        try await send(on: mac)
        #expect(composer.failedField == .password && !composer.asksForOwnAddress && composer.asksForPassword)
        mac.mail.passwordError = nil
        try await send(on: mac)
        #expect(composer.source == nil && mac.mail.written.count == 1)
    }

    /// Nobody else who uses this Mac sees what was typed.
    @Test func theUsersAddressIsForgottenWithTheLetter() async throws {
        let mac = try await updatedMac()
        write("One", on: mac)
        try await send(on: mac)
        mac.composer.ownAddress = "12 Shady Lane"
        mac.composer.leave()
        #expect(mac.composer.ownAddress.isEmpty)
        write("Two", on: mac)
        #expect(!mac.composer.asksForOwnAddress)
        mac.composer.ownAddress = "12 Shady Lane"
        try await mac.flow.account.signOut()
        #expect(mac.composer.ownAddress.isEmpty && mac.composer.source != nil)
    }

    @Test func theNextLetterDoesNotWaitForOneOnItsWay() async throws {
        let gate = Gate()
        mail.onExchange = { letters, _ in
            await gate.wait()
            letters.waiting = []
            return lettersReport()
        }
        composer.start(.reply(letter("Hello").entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        try await send()
        #expect(composer.source == nil && drafts.isEmpty)
        try await mac.wait { mac.letters.waiting.count == 1 }
        _ = try composeNote()
        gate.open()
        try await mac.wait { mac.letters.isIdle }
        #expect(mail.waiting.isEmpty && mac.letters.returned == nil)
        #expect(composer.source != nil)
    }

    /// Checking the password can take a while.
    @Test func goingBackToWritingStopsSending() async throws {
        mail.onExchange = { _, _ in lettersReport(.NeedsPassword) }
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.needsPassword && mac.letters.isIdle }
        let gate = Gate()
        mail.onTurnOn = { await gate.wait() }
        _ = try composeNote()
        address()
        composer.password = "password"
        composer.send()
        try await mac.wait { !mail.passwords.isEmpty }
        #expect(!composer.canEdit)
        composer.escape()
        #expect(composer.source != nil)
        #expect(composer.canEdit && composer.password.isEmpty)
        gate.open()
        for _ in 0..<20 { await Task.yield() }
        #expect(mail.written.isEmpty && composer.source != nil)
        #expect(composer.name == " Ben ")
    }

    /// A reply says whom it goes to by itself, so nothing else would keep it from being sent.
    @Test func aLetterOnItsWayNeverGoesOutFromAnotherAccount() async throws {
        mail.onExchange = { _, _ in lettersReport(.NeedsPassword) }
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.needsPassword && mac.letters.isIdle }
        let gate = Gate()
        mail.onTurnOn = { await gate.wait() }
        composer.start(.reply(letter("Hello").entry))
        composer.edit("# Re: Hello\n\nHi", generation: composer.generation)
        composer.password = "password"
        composer.send()
        try await mac.wait { !mail.passwords.isEmpty }

        let account = mac.flow.account
        try await account.signOut()
        mac.client.accountID = "other"
        try await account.signIn(name: "Cleo", address: "address", password: "password")
        try await mac.wait { mac.letters.isIdle }
        gate.open()
        for _ in 0..<20 { await Task.yield() }
        try await mac.wait { !composer.isSending }
        #expect(mail.written.isEmpty)
        // The text is still there, for the user to decide.
        #expect(composer.text == "# Re: Hello\n\nHi" && composer.canEdit && composer.password.isEmpty)
    }

    @Test func aWaitingLetterWithoutATitleStaysWithoutOne() throws {
        let id = try mail.write(to: .person(name: "Bne", address: "221B Baker Street"), title: "", body: "Dear Ben")
        mail.waiting[0].status = .noSuchPerson
        composer.start(.waiting(mail.waiting[0]))
        #expect(mail.waiting[0].id == id && composer.text == "Dear Ben" && composer.title == "")
        // Nothing has changed.
        #expect(composer.leave())
        #expect(drafts.isEmpty)
    }

    @Test(arguments: ["", "# ", "#", "\n\n", "# \n\n"]) func anEmptyLetterIsNotSent(text: String) async throws {
        composer.start(.reply(letter("").entry))
        #expect(composer.text.isEmpty)
        composer.edit(text, generation: composer.generation)
        try await send()
        #expect(composer.failure == "There’s nothing in this letter yet." && composer.failedField == .text)
        #expect(mail.written.isEmpty)
    }

    @Test func writingAndSavingWorkWithoutAnAccount() async throws {
        try await mac.flow.account.signOut()
        let id = try composeNote()
        #expect(composer.canEdit)
        composer.edit("# Hello\n\nBen, half", generation: composer.generation)
        composer.send()
        #expect(composer.failedField == .account && !composer.isSending && mail.written.isEmpty)
        composer.saveDraft()
        #expect(composer.source == nil && composer.failure == nil)
        #expect(listed.count == 1 && drafts == ["# Hello\n\nBen, half"])
        #expect(try mac.app.vault?.note(id: id).body == "# Hello\n\nBen")
    }

    /// The user asked for it, so a copy that wasn't changed is kept too.
    @Test func saveDraftKeepsWhatIsThere() throws {
        _ = try composeNote()
        composer.saveDraft()
        #expect(composer.source == nil && drafts == ["# Hello\n\nBen"] && listed.count == 1)
        // Not a second time.
        composer.start(.draft(try #require(listed.first?.id)))
        composer.saveDraft()
        #expect(listed.count == 1)
        composer.start(.reply(letter("").entry))
        composer.saveDraft()
        #expect(composer.source == nil && listed.count == 1)
        // Also if what was typed has just been undone.
        composer.start(.reply(letter("Hi").entry))
        composer.edit("# Re: Hi\n\nBen", generation: composer.generation)
        composer.save()
        composer.edit("# Re: Hi\n\n", generation: composer.generation)
        composer.saveDraft()
        #expect(Set(listed.map(\.title)) == ["Hello", "Re: Hi"])
        try mac.app.vault.map { vault in _ = try vault.deleteDraft(id: #require(listed.first { $0.title == "Re: Hi" }?.id), knownBody: nil) }
        notes.takeInSyncedChanges()

        composer.start(.draft(try #require(listed.first?.id)))
        composer.edit("# Changed", generation: composer.generation)
        composer.saveDraft()
        #expect(drafts == ["# Changed"])
    }

    @Test func discardAsksOnlyAboutWhatWasTyped() throws {
        let id = try composeNote()
        composer.requestDiscard()
        #expect(composer.source == nil && drafts.isEmpty)

        composer.start(.note(id))
        composer.edit("# Hello\n\nBen, half", generation: composer.generation)
        composer.save()
        composer.requestDiscard()
        #expect(composer.isAskingToDiscard && composer.source != nil && drafts.count == 1)
        composer.isAskingToDiscard = false
        composer.discard()
        #expect(composer.source == nil && drafts.isEmpty && listed.isEmpty)
        #expect(try mac.app.vault?.note(id: id).body == "# Hello\n\nBen")

        // The text of a draft was typed before.
        let draft = try addDraft("# Hello")
        composer.start(.draft(draft))
        composer.requestDiscard()
        #expect(composer.isAskingToDiscard)
        // Another Mac's text stays.
        _ = try mac.app.vault?.saveDraft(id: draft, loadedBody: "# Hello", title: "Theirs", body: "# Theirs", answers: nil)
        composer.discard()
        #expect(composer.source == nil && drafts == ["# Theirs"])
    }

    @Test(arguments: [false, true])
    func lockingKeepsAReplyAsADraft(unlockingWithTouchID: Bool) async throws {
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
        #expect(listed.map(\.title) == ["Re: Hello"] && titles.isEmpty)
        // The next letter works as before, and going elsewhere still closes it.
        try composer.start(.draft(#require(listed.first?.id)))
        #expect(composer.text == "# Re: Hello\n\nDear Ben" && notes.isWritingLetter)
        notes.selectSidebar(.inbox)
        #expect(composer.source == nil && !notes.isWritingLetter)
    }

    // MARK: Drafts

    private func addDraft(_ text: String) throws -> UUID {
        composer.start(.reply(letter("").entry))
        composer.edit(text, generation: composer.generation)
        #expect(composer.leave())
        return try #require(listed.first?.id)
    }

    /// What another Mac does with a draft, and the sync that brings it here.
    private func elsewhere(_ change: (Vault) throws -> Void) throws {
        try change(try #require(mac.app.vault))
        notes.takeInSyncedChanges()
    }

    @Test func aDraftIsOpenedAndGoesOnBeingOne() throws {
        let id = try addDraft("# Hello")
        composer.start(.draft(id))
        #expect(composer.text == "# Hello" && notes.isWritingLetter)
        #expect(composer.leave())
        #expect(listed.map(\.id) == [id])
        composer.start(.draft(id))
        composer.edit("# Hello, Ben", generation: composer.generation)
        #expect(composer.leave())
        #expect(listed.map(\.id) == [id] && listed.map(\.title) == ["Hello, Ben"])
    }

    @Test func aDraftFollowsAnotherMac() throws {
        let id = try addDraft("# Hello")
        composer.start(.draft(id))
        let generation = composer.generation
        try elsewhere { _ = try $0.saveDraft(id: id, loadedBody: "# Hello", title: "Hi", body: "# Hi", answers: nil) }
        #expect(composer.text == "# Hi" && composer.generation > generation)

        // What is being typed stays, and the other text is kept beside it.
        composer.edit("# Mine", generation: composer.generation)
        try elsewhere { _ = try $0.saveDraft(id: id, loadedBody: "# Hi", title: "Theirs", body: "# Theirs", answers: nil) }
        #expect(composer.text == "# Mine")
        #expect(composer.leave())
        #expect(Set(drafts) == ["# Mine", "# Theirs"])
    }

    @Test func aDraftThatIsGoneElsewhereComesBackOnlyWithAChange() throws {
        let id = try addDraft("# Hello")
        composer.start(.draft(id))
        try elsewhere { _ = try $0.deleteDraft(id: id, knownBody: nil) }
        #expect(composer.isDraftGone && composer.text == "# Hello")
        #expect(composer.leave())
        #expect(drafts.isEmpty)

        let second = try addDraft("# Hello")
        composer.start(.draft(second))
        try elsewhere { _ = try $0.moveDraft(id: second, parentId: nil, loadedBody: "# Hello", title: "Hello", body: "# Hello") }
        #expect(composer.isDraftGone)
        composer.edit("# More", generation: composer.generation)
        #expect(composer.leave())
        // The note isn't touched.
        #expect(titles == ["Hello"] && drafts == ["# More"])
        #expect(!composer.isDraftGone)
    }

    @Test func aSentDraftGoesUnlessItWasChangedElsewhere() async throws {
        let id = try addDraft("# Hello")
        composer.start(.draft(id))
        address()
        composer.recipient = .person
        // The sync that would tell hasn't come yet.
        _ = try mac.app.vault?.saveDraft(id: id, loadedBody: "# Hello", title: "Theirs", body: "# Theirs", answers: nil)
        try await send()
        composer.stop()
        #expect(mail.written.last?.body == "# Hello")
        #expect(drafts == ["# Theirs"])
        composer.start(.draft(id))
        composer.recipient = .person
        address()
        try await send()
        composer.stop()
        #expect(drafts.isEmpty && listed.isEmpty)
    }
}
