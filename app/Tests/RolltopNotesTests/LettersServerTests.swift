import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

private let server = ProcessInfo.processInfo.environment["ROLLTOP_TEST_SERVER"]

/// Two people who write to each other through the Worker in `cf dev`.
/// `scripts/test-server.sh swift test …` starts it.
@MainActor
@Suite(.enabled(if: server != nil, "There is no local server. Run this with scripts/test-server.sh."))
struct LettersServerTests {
    private let client: AccountClient
    private let id = UUID().uuidString

    init() throws { client = try AccountClient.withServer(url: #require(server)) }

    private func makeMac() throws -> TestMac {
        let client = client
        let mac = try TestMac(client: client)
        mac.makeLetters = { try? Letters(client: client, vault: $0, session: $1) }
        mac.connect = { try? LiveConnection(client: client, session: $0) }
        _ = mac.letters
        return mac
    }

    private func signUp(_ name: String, address: String) async throws -> TestMac {
        let mac = try makeMac()
        try await mac.flow.account.startSignUp(name: "\(name) \(id)", address: address, password: "\(name)'s password")
        try await mac.flow.account.finishSignUp()
        // The password that was just typed also turns on letters.
        try await mac.wait { mac.letters.isTurnedOn }
        return mac
    }

    private func send(from mac: TestMac) async throws {
        mac.composer.send()
        try await mac.wait { !mac.composer.isSending && mac.letters.isIdle }
    }

    @Test func twoPeople() async throws {
        let ada = try await signUp("Ada", address: "12 St James’s Square, London")
        let ben = try await signUp("Ben", address: "221B Baker Street, London")
        let adasNotes = try #require(ada.app.notes), bensNotes = try #require(ben.app.notes)

        // Nobody lives at the first address.
        try ada.write("# Hello\n\nDear **Ben**")
        let note = try #require(adasNotes.notes.first?.id)
        ada.composer.start(.note(note))
        ada.composer.name = "Ben \(id)"
        ada.composer.address = "221C Baker Street, London"
        try await send(from: ada)
        #expect(ada.composer.source == nil)
        ada.composer.start(.waiting(try #require(ada.letters.returned)))
        #expect(ada.composer.failedField == .name && ada.composer.address == "221C Baker Street, London")
        ada.composer.address = "221B Baker Street, London"
        try await send(from: ada)
        #expect(ada.composer.source == nil)
        #expect(ada.letters.waiting.isEmpty)
        #expect(adasNotes.notes.map(\.title) == ["Hello"])

        // Ben asks for nothing: the live connection tells their Mac.
        try await ben.wait { ben.letters.unreadCount == 1 }
        bensNotes.selectSidebar(.inbox)
        let arrived = try #require(bensNotes.mailbox.rows.first)
        #expect(arrived.name == "Ada \(id)" && arrived.isFirstFromSender)
        bensNotes.mailbox.open(arrived.id)
        #expect(bensNotes.mailbox.openLetter?.body == "# Hello\n\nDear **Ben**")
        #expect(ben.letters.unreadCount == 0)

        // Ada's letter says Ada's address, and the server finds Ada there.
        try await ben.wait { bensNotes.mailbox.openLetter?.writersAddress != nil }
        #expect(bensNotes.mailbox.openLetter?.writersAddress == "12 St James’s Square, London")
        #expect(bensNotes.mailbox.contacts.map(\.address) == ["12 St James’s Square, London"])
        #expect(bensNotes.mailbox.contacts.map(\.isNameConfirmed) == [true])

        guard case .letter(let entry) = arrived else {
            Issue.record("Not a letter: \(arrived)")
            return
        }
        ben.composer.start(.reply(entry))
        ben.composer.edit("# Re: Hello\n\nDear Ada", generation: ben.composer.generation)
        try await send(from: ben)
        #expect(ben.composer.source == nil)
        #expect(bensNotes.mailbox.drafts.isEmpty)
        #expect(bensNotes.notes.allSatisfy { $0.title != "Re: Hello" })
        bensNotes.selectSidebar(.sent)
        #expect(bensNotes.mailbox.rows.map(\.title) == ["Re: Hello"])

        // Ada wrote to Ben's name and address, so Ben is a contact under what she typed.
        try await ada.wait { ada.letters.unreadCount == 1 }
        adasNotes.selectSidebar(.inbox)
        #expect(adasNotes.mailbox.rows.map(\.title) == ["Re: Hello"] && !adasNotes.mailbox.rows[0].isFirstFromSender)
        #expect(adasNotes.mailbox.contacts.map(\.name) == ["Ben \(id)"])
        #expect(adasNotes.mailbox.contacts.map(\.address) == ["221B Baker Street, London"])
        adasNotes.selectSidebar(.sent)
        #expect(adasNotes.mailbox.rows.map(\.title) == ["Hello"])

        // Ada's second Mac gets the copies by syncing.
        let second = try makeMac()
        try await second.flow.account.signIn(name: "Ada \(id)", address: "12 St James’s Square, London", password: "Ada's password")
        try await second.wait { second.letters.unreadCount == 1 && second.letters.isTurnedOn }
        #expect(second.letters.macs.count == 2)

        // Signing out there also turns its letters off.
        try await second.letters.turnOffHere(password: "Ada's password")
        #expect(!second.letters.isTurnedOn)
        try await second.flow.account.signOut()

        // From Sent, Ada writes a new letter to Ben without making another note.
        ada.composer.start(.blank)
        ada.composer.edit("See you on Sunday.", generation: ada.composer.generation)
        ada.composer.recipient = .contact(try #require(adasNotes.mailbox.contacts.first?.id))
        try await send(from: ada)
        try await ben.wait { ben.letters.unreadCount == 1 }
        bensNotes.selectSidebar(.inbox)
        bensNotes.mailbox.open(try #require(bensNotes.mailbox.rows.first(where: \.isUnread)?.id))
        #expect(bensNotes.mailbox.openLetter?.body == "See you on Sunday.")
        adasNotes.selectSidebar(.allNotes)
        #expect(adasNotes.notes.map(\.id) == [note] && adasNotes.mailbox.drafts.isEmpty)

        for mac in [ada, ben] { try await mac.flow.account.signOut() }
    }
}
