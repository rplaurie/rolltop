import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// What the app knows of the outbox, and when it may say that a letter was sent.
@MainActor
@Suite struct OutboxTests {
    private let mac: TestMac
    private let scheduler = ManualScheduler()
    private var mail: FakeLetters { mac.mail }
    private var letters: LettersModel { mac.letters }
    private var account: AccountModel { mac.flow.account }
    private var reads: Int { mail.reads.withLock { $0 } }
    private var exchanges: Int { mail.exchanges.withLock { $0 } }
    private let ben = LetterRecipient.person(name: "Ben", address: "221B Baker Street")

    /// Signed in, with the first exchange done.
    init() async throws {
        mac = try TestMac()
        mac.scheduler = scheduler
        mac.store.session = session("token")
        _ = mac.composer
        try await account.restore()
        try await idle()
    }

    private func idle() async throws { try await mac.wait { letters.isIdle } }

    private func write() throws -> UUID { try letters.write(to: ben, title: "Hello", body: "# Hello") }

    private func stayOffline() { mail.onExchange = { _, _ in lettersReport(.Offline(message: "")) } }

    /// Every answer that anyone could have got about a letter, after each look at the outbox.
    private func record(_ id: @escaping () -> UUID?) -> () -> [LetterDelivery] {
        final class Record { var answers: [LetterDelivery] = [] }
        let record = Record(), onRefresh = letters.onRefresh, letters = letters
        letters.onRefresh = {
            onRefresh()
            if let id = id() { record.answers.append(letters.delivery(of: id)) }
        }
        return { record.answers }
    }

    // MARK: How often

    @Test func theOutboxIsReadOnceForEachChange() async throws {
        // Once when the account was there, and once after the exchange.
        #expect(reads == 2 && exchanges == 1)
        let id = try write()
        try await idle()
        #expect(reads == 4 && exchanges == 2)
        #expect(letters.delivery(of: id) == .sent)

        // The one that takes another's place, too.
        mail.onExchange = { letters, _ in
            for index in letters.waiting.indices { letters.waiting[index].status = .noSuchPerson }
            return lettersReport()
        }
        _ = try write()
        try await idle()
        let before = reads, returned = try #require(letters.returned)
        mac.composer.start(.waiting(returned))
        mac.composer.address = "221 Baker Street"
        mac.composer.send()
        try await mac.wait { !mac.composer.isSending && letters.isIdle }
        #expect(reads == before + 2)
        #expect(letters.delivery(of: returned.id) == .discarded)
        try letters.discard(try #require(letters.waiting.first?.id))
        #expect(letters.waiting.isEmpty)
        try await idle()
        #expect(reads == before + 3)
    }

    // MARK: Failures

    @Test func aFailedLookIsNotAnEmptyOutbox() async throws {
        stayOffline()
        let id = try write()
        try await idle()
        let letter = try #require(letters.waiting.first)
        mac.app.notes?.selectSidebar(.sent)
        mail.outboxError = .Vault(message: "disk")
        mail.waiting = []
        letters.macDidWake()
        try await idle()
        #expect(letters.outboxFailure == .Vault(message: "disk"))
        #expect(letters.waiting == [letter] && letters.delivery(of: id) == .waiting(letter))
        #expect(mac.app.notes?.mailbox.rows.map(\.id) == [id])
        mail.outboxError = nil
        letters.macDidWake()
        try await idle()
        #expect(letters.outboxFailure == nil && letters.waiting.isEmpty)
        #expect(letters.delivery(of: id) == .sent)
    }

    /// The exchange went well, but nobody has seen that the letter is gone.
    @Test func aLetterThatNoLookHasFoundIsNotKnownToBeSent() async throws {
        mail.outboxError = .Vault(message: "disk")
        let id = try write(), before = exchanges
        try await idle()
        #expect(mail.waiting.isEmpty && exchanges == before + 1)
        #expect(letters.delivery(of: id) == .unknown)
        #expect(letters.delivery(of: UUID()) == .unknown)
        // It looks again by itself.
        mail.outboxError = nil
        scheduler.advance(by: .seconds(6))
        try await idle()
        #expect(letters.delivery(of: id) == .sent)
    }

    @Test func eachPartFailsByItself() async throws {
        let change = FakeKeyChange(name: "Ben")
        stayOffline()
        mail.changes = [change]
        let id = try write()
        try await idle()
        let before = exchanges
        (mail.changesError, mail.macsError) = (.Vault(message: "disk"), .Vault(message: "disk"))
        (mail.changes, mail.list) = ([], [])
        mail.waiting[0].status = .keyChanged
        // A change that can't be read hasn't been accepted.
        mac.app.notes?.takeInSyncedChanges()
        try await idle()
        #expect(exchanges == before)
        #expect(letters.keyChanges.count == 1 && letters.isTurnedOn)
        #expect(letters.returned?.id == id)

        mail.outboxError = .Vault(message: "disk")
        (mail.changesError, mail.macsError) = (nil, nil)
        mac.app.notes?.takeInSyncedChanges()
        try await idle()
        #expect(letters.keyChanges.isEmpty && !letters.isTurnedOn && exchanges == before + 1)
        #expect(letters.returned?.id == id)
    }

    @Test func aDamagedLetterIsNotKnownToBeSent() async throws {
        stayOffline()
        let id = try write()
        try await idle()
        mail.waiting = []
        mail.unreadable = 1
        letters.macDidWake()
        try await idle()
        #expect(letters.waiting.isEmpty && letters.delivery(of: id) == .unknown)
    }

    // MARK: Taking it back

    @Test(arguments: [false, true]) func aDiscardedLetterWasNotSent(isUnreadable: Bool) async throws {
        stayOffline()
        let id = try write()
        try await idle()
        if isUnreadable { mail.outboxError = .Vault(message: "disk") }
        try letters.discard(id)
        // Before anyone has looked again.
        #expect(letters.waiting.isEmpty && letters.delivery(of: id) == .discarded)
        try await idle()
        #expect(letters.waiting.isEmpty && letters.delivery(of: id) == .discarded)
    }

    @Test func aLetterThatMayBeSentStays() async throws {
        stayOffline()
        let id = try write()
        mail.waiting[0].mayBeSent = true
        try await idle()
        #expect(throws: LettersError.MayBeSent) { try letters.discard(id) }
        try await idle()
        #expect(letters.waiting.map(\.mayBeSent) == [true])
        #expect(letters.delivery(of: id) == .waiting(mail.waiting[0]))
    }

    // MARK: Late results

    /// Holds up the next look at the outbox, which has already found what it found. The
    /// returned function lets it end.
    private func holdNextRead() -> () -> Void {
        let gate = DispatchSemaphore(value: 0), isFirst = Mutex(true)
        mail.onRead = {
            if isFirst.withLock({ first in defer { first = false }; return first }) { gate.wait() }
        }
        return { gate.signal() }
    }

    /// The look has begun before the letter was written, so it doesn't have it.
    @Test func aLookFromBeforeTheLetterSaysNothingAboutIt() async throws {
        stayOffline()
        let before = reads, release = holdNextRead()
        letters.retry(UUID())
        try await mac.wait { reads == before + 1 }
        var id: UUID?
        let answers = record { id }
        id = try write()
        release()
        try await idle()
        #expect(answers().allSatisfy { $0 == .waiting(mail.waiting[0]) } && !answers().isEmpty)
        #expect(letters.waiting.map(\.id) == [id])
    }

    private enum Ending: CaseIterable { case signOut, lock, otherSession }

    /// The user signs out, or locks the notes, while a letter is on its way or while the outbox
    /// is read after that.
    @Test(arguments: Ending.allCases, [false, true])
    private func nothingIsSentOnceTheSessionIsOver(ending: Ending, isReading: Bool) async throws {
        mail.onExchange = { _, _ in lettersReport() }
        if ending == .lock {
            mac.client.vaultKey = try #require(mac.keys.key)
            try await account.turnOnLock(password: "password")
            try await idle()
        }
        let gate = Gate(), before = exchanges
        mail.onExchange = { letters, _ in
            await gate.wait()
            // Another one is still there, which mustn't show once the session is over.
            letters.waiting = [waitingLetter("Other")]
            return lettersReport()
        }
        let id = try write(), answers = record { id }
        try await mac.wait { exchanges == before + 1 }
        #expect(letters.delivery(of: id) == .waiting(mail.waiting[0]))
        let earlier = reads
        var release = {}
        if isReading {
            release = holdNextRead()
            gate.open()
            try await mac.wait { reads == earlier + 1 }
        }
        switch ending {
        case .signOut: try await account.signOut()
        case .lock: try account.lockNow()
        case .otherSession:
            // It leaves before the new session looks, which can't know then that it was there.
            mail.waiting = []
            try await account.changePassword(current: "a", new: "b")
        }
        #expect(letters.delivery(of: id) != .sent)
        if ending != .otherSession { #expect(letters.waiting.isEmpty) }
        gate.open()
        release()
        try await idle()
        if ending != .otherSession { #expect(letters.waiting.isEmpty) }
        #expect(!answers().contains(.sent) && letters.delivery(of: id) != .sent)
    }

    /// The notes close for a moment, while the user stays signed in.
    @Test func aClosedVaultSaysNothing() async throws {
        stayOffline()
        let id = try write(), answers = record { id }
        try await idle()
        let letter = try #require(letters.waiting.first)
        let before = reads, release = holdNextRead()
        letters.macDidWake()
        try await mac.wait { reads == before + 1 }
        mail.outboxError = .Stopped
        // Without this, they would be open again after a few milliseconds.
        let slow = SlowAnswer()
        mac.keys.slowAnswer = slow
        let moved = Task { try await mac.app.useVaultKey(Data(repeating: 9, count: 32)) }
        try await mac.wait { slow.isAwaited }
        #expect(mac.app.vault == nil && letters.waiting == [letter])
        // The look that has begun before ends while they are closed.
        release()
        try await idle()
        #expect(mac.app.vault == nil && letters.waiting == [letter])
        slow.answer()
        _ = try await moved.value
        // The new notes show it at once.
        mac.app.notes?.selectSidebar(.sent)
        #expect(mac.app.notes?.mailbox.rows.map(\.id) == [id])
        try await idle()
        #expect(answers().allSatisfy { $0 == .waiting(letter) } && letters.waiting == [letter])
    }
}
