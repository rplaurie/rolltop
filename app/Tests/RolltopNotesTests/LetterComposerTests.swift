import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The letter window's steps, with a stand-in for the core's letters.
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

    @Test func aNoteGoesOutAsItIsShown() async throws {
        let id = try composeNote()
        #expect(composer.text == "# Hello\n\nBen")
        #expect(!composer.isTextEditable)
        composer.edit("# Changed", generation: composer.generation)
        #expect(composer.text == "# Hello\n\nBen")
        // It changes in the main window before the user comes back.
        notes.openNote(id)
        notes.edit(id, text: "# Hi\n\nBen")
        #expect(composer.title == "Hello")
        composer.refresh()
        #expect(composer.title == "Hi")
        address()
        try await send()
        #expect(composer.screen == .sent)
        #expect(composer.sentTo == "Ben")
        #expect(mail.written == [.init(recipient: .person(name: " Ben ", address: "221B Baker Street"), title: "Hi", body: "# Hi\n\nBen")])
        #expect(notes.openNoteID == id)
        notes.closeNote()
        composer.stop()
        #expect(composer.source == nil && composer.address.isEmpty)
        #expect(titles == ["Hi"])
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
        #expect(composer.stop())
        #expect(titles == ["Re: Hello"])

        composer.start(.reply(entry))
        composer.edit("# Re: Hello\n\nOne", generation: composer.generation)
        composer.save()
        composer.edit("# Re: Hello\n\nTwo", generation: composer.generation)
        composer.save()
        #expect(titles.count == 2)
        // Something that a closed editor still says.
        composer.edit("# Old", generation: composer.generation - 1)
        try await send()
        #expect(mail.written == [.init(recipient: .reply(letter: entry.id), title: "Re: Hello", body: "# Re: Hello\n\nTwo")])
        #expect(titles == ["Re: Hello"])
        #expect(composer.stop())
        #expect(titles.count == 1)
    }

    @Test func answersToAnswersHaveOneRe() {
        #expect(LetterComposer.openingLine(for: "Re: Hello") == "# Re: Hello\n\n")
        #expect(LetterComposer.openingLine(for: "") == "# ")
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
        // The window is used for another letter meanwhile.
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

    @Test func anEmptyLetterIsNotSent() async throws {
        composer.start(.reply(letter("").entry))
        try await send()
        #expect(composer.failedField == .text)
        #expect(mail.written.isEmpty)
    }

    @Test func lockingKeepsAReplyAsANote() async throws {
        let account = mac.flow.account
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        composer.start(.reply(letter("Hello").entry))
        composer.edit("# Re: Hello\n\nDear Ben", generation: composer.generation)
        // As Lock Now does.
        #expect(composer.save())
        composer.stop()
        try account.lockNow()
        #expect(composer.text.isEmpty && composer.source == nil)
        #expect(await mac.flow.unlock(password: "password") == nil)
        #expect(titles == ["Re: Hello"])
    }
}
