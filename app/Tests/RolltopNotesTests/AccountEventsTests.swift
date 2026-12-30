import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// What the live connection, sync, letters and the letter being written do, and in which order,
/// when the vault opens or locks and when the account changes.
@MainActor
@Suite struct AccountEventsTests {
    /// What has happened, each with the token of its session.
    private final class Record: Sendable {
        private struct State {
            var events: [String] = []
            var held: (token: String, gate: Gate)?
            var observers: [any SyncObserver] = []
        }

        private let state = Mutex(State())

        func add(_ event: String) { state.withLock { $0.events.append(event) } }
        func has(_ event: String) -> Bool { state.withLock { $0.events.contains(event) } }

        /// What has happened since the last call.
        func take() -> [String] {
            state.withLock { state in
                defer { state.events = [] }
                return state.events
            }
        }

        /// From now on, the server's answers for `token` wait for the gate.
        func holdUp(_ token: String) -> Gate {
            let gate = Gate()
            state.withLock { $0.held = (token, gate) }
            return gate
        }

        /// A request. One that is held up tries to change the vault after that. Returns whether it was.
        func run(_ name: String, for session: AccountSession, in vault: Vault, _ observer: any SyncObserver) async -> Bool {
            let gate = state.withLock { state -> Gate? in
                state.events.append("\(name) \(session.token)")
                guard let held = state.held, held.token == session.token else { return nil }
                state.observers.append(observer)
                return held.gate
            }
            guard let gate else { return false }
            await gate.wait()
            let didWrite = (try? vault.createNote(parentId: nil, title: "Late", body: "Late")) != nil
            if didWrite { observer.vaultChanged(changes: VaultChanges(notes: true)) }
            add("late \(name) \(didWrite ? "wrote" : "stopped")")
            return true
        }

        /// How many of the requests that are held up may still use their vault.
        var running: Int { state.withLock { $0.observers.count { !$0.shouldStop() } } }
    }

    private let mac: TestMac
    private let record = Record()
    private let scheduler = ManualScheduler()
    private var account: AccountModel { mac.flow.account }
    private var composer: LetterComposer { mac.composer }

    init() throws {
        mac = try TestMac()
        mac.scheduler = scheduler
        mac.connect = { [record] session in
            record.add("connect \(session.token)")
            return FakeLive { record.add("disconnect \(session.token)") }
        }
        mac.client.onSync = { [record] vault, session, observer in
            _ = await record.run("sync", for: session, in: vault, observer)
            return report()
        }
        mac.makeLetters = { [record] vault, session in
            let mail = FakeLetters()
            mail.onExchange = { _, observer in
                await record.run("exchange", for: session, in: vault, observer) ? lettersReport(.SignedOut, addedMacs: [2]) : lettersReport()
            }
            return mail
        }
        _ = mac.composer
    }

    private func idle() async throws {
        try await mac.wait { !mac.sync.isRunning && mac.letters.isIdle }
        // For whatever would still start after that.
        for _ in 0..<20 { await Task.yield() }
        try await mac.wait { !mac.sync.isRunning && mac.letters.isIdle }
    }

    /// Checks that everything has started once for this session, the connection first.
    private func expectOneStart(_ token: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await idle()
        let events = record.take()
        #expect(events.first == "connect \(token)", sourceLocation: sourceLocation)
        #expect(events.sorted() == ["connect", "exchange", "sync"].map { "\($0) \(token)" }, sourceLocation: sourceLocation)
        let state = mac.sync.state
        #expect(state == .synced, sourceLocation: sourceLocation)
    }

    private func expectNothing(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        mac.sync.macDidWake()
        mac.letters.macDidWake()
        mac.sync.serverDidChange()
        mac.sync.onLetters()
        scheduler.advance(by: .seconds(3600))
        try await idle()
        let events = record.take()
        #expect(events == [], sourceLocation: sourceLocation)
    }

    private func launch() async throws {
        mac.store.session = session("token")
        await mac.flow.restore()
        try await expectOneStart("token")
    }

    /// Signed in, with the lock on.
    private func launchWithLock() async throws {
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        try await idle()
        _ = record.take()
    }

    // MARK: Launching

    @Test func everythingStartsOnceAtLaunch() async throws {
        try await expectNothing()
        try await launch()
    }

    /// The account can be there before the notes, too: after the notes couldn't be opened.
    @Test func theAccountWaitsForTheNotes() async throws {
        try await launch()
        // Signing in again would move the notes to the account's key.
        mac.keys.isDenied = true
        await #expect(throws: AccountFailure.self) {
            try await account.signIn(name: "Ada", address: "address", password: "password")
        }
        #expect(mac.app.notes == nil && account.signedInName == "Ada")
        try await idle()
        #expect(record.take() == ["disconnect token"])
        try await expectNothing()

        mac.keys.isDenied = false
        await mac.flow.openNotes()
        #expect(mac.app.notes != nil)
        try await expectOneStart("token")
    }

    // MARK: Another account or key

    @Test func everythingStopsBeforeTheNotesMoveToAnotherAccount() async throws {
        try await launch()
        try mac.write("Note")
        let note = try #require(mac.app.notes?.notes.first?.id)
        composer.start(.note(note))
        composer.name = "Ben"
        composer.address = "221B Baker Street"
        let gate = record.holdUp("token")
        mac.sync.syncNow()
        mac.letters.macDidWake()
        try await mac.wait { record.running == 2 }
        _ = record.take()

        mac.client.accountID = "other"
        mac.keys.beforeMove = { [record, mac] in
            let running = record.running
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    let isPrivate = mac.composer.name.isEmpty && mac.composer.address.isEmpty && mac.letters.waiting.isEmpty
                    record.add("move, \(running) running, \(mac.flow.account.signedInName ?? "nobody") signed in, \(isPrivate ? "private" : "exposed")")
                }
            }
        }
        try await account.signIn(name: "Ben", address: "address", password: "password")
        try await mac.wait { !mac.sync.isRunning && mac.letters.isIdle }
        let events = record.take()
        #expect(Array(events.prefix(3)) == ["disconnect token", "move, 0 running, nobody signed in, private", "connect signed in"])
        #expect(events.dropFirst(3).sorted() == ["exchange signed in", "sync signed in"])

        // The answers for the old account come only now.
        gate.open()
        try await mac.wait { record.has("late sync stopped") && record.has("late exchange stopped") }
        try await idle()
        #expect(record.take().count == 2)
        #expect(mac.app.notes?.notes.map(\.title) == ["Note"])
        let state = mac.sync.state
        #expect(state == .synced)
        #expect(mac.letters.problem == nil)
        #expect(mac.letters.notices(for: .inbox).isEmpty)
    }

    /// The user signs in to the same account again, which has another key than the notes.
    @Test func theNotesOpenAgainAfterAFailedKeyChange() async throws {
        try await launch()
        let old = try #require(mac.app.vault), key = mac.keys.key
        mac.keys.beforeMove = { [record] in
            record.add("move, \(record.running) running")
            throw MemoryKeyStore.Denied()
        }
        await #expect(throws: AccountFailure.self) {
            try await account.signIn(name: "Ada", address: "address", password: "password")
        }
        #expect(mac.keys.key == key && mac.app.vault != nil && mac.app.vault !== old)
        try await idle()
        let events = record.take()
        #expect(Array(events.prefix(3)) == ["disconnect token", "move, 0 running", "connect token"])
        #expect(events.dropFirst(3).sorted() == ["exchange token", "sync token"])

        // And once more, when it works.
        mac.keys.beforeMove = { [record] in record.add("move") }
        try await account.signIn(name: "Ada", address: "address", password: "password")
        #expect(record.take().prefix(2) == ["disconnect token", "move"])
        #expect(mac.keys.key == accountKey)
    }

    /// The one for another account ends the old session first, and stays signed out.
    @Test func aFailedMoveToAnotherAccountStartsNothing() async throws {
        try await launch()
        mac.client.accountID = "other"
        mac.keys.beforeMove = { throw MemoryKeyStore.Denied() }
        await #expect(throws: AccountFailure.self) {
            try await account.signIn(name: "Ben", address: "address", password: "password")
        }
        #expect(mac.app.notes != nil && account.signedInName == nil)
        #expect(record.take() == ["disconnect token"])
        try await expectNothing()
    }

    @Test func signingOutAndInStartsOnce() async throws {
        try await launch()
        try await account.signOut()
        #expect(record.take() == ["disconnect token"])
        try await expectNothing()
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await expectOneStart("signed in")
    }

    // MARK: The lock

    @Test func lockingStopsAndUnlockingStartsOnce() async throws {
        try await launchWithLock()
        for _ in 0..<2 {
            try account.lockNow()
            #expect(record.take() == ["disconnect signed in"])
            try await expectNothing()
            #expect(await mac.unlock(password: "password") == nil)
            try await expectOneStart("signed in")
        }
    }

    /// The server has ended the session, and the user locks the notes before signing in again.
    @Test func anEndedSessionIsStillKnownAfterUnlocking() async throws {
        try await launchWithLock()
        mac.client.onSync = { _, _, _ in throw SyncError.SignedOut }
        mac.sync.syncNow()
        try await mac.wait { mac.sync.state == .problem(.signedOut) }
        #expect(account.isLockOn)
        try account.lockNow()
        #expect(mac.sync.state == nil)
        #expect(await mac.unlock(password: "password") == nil)
        try await idle()
        #expect(account.isLockOn)
        #expect(mac.sync.state == .problem(.signedOut))
    }

    /// The lock stays on when the server ends the session, so there may be no account then.
    @Test(arguments: [true, false])
    func lockingForgetsWhomALetterIsFor(isSignedIn: Bool) async throws {
        try await launchWithLock()
        try mac.write("Note")
        let note = try #require(mac.app.notes?.notes.first?.id)
        if !isSignedIn {
            mac.client.error = .SessionEnded
            await #expect(throws: AccountFailure.self) { try await account.changePassword(current: "password", new: "new") }
            #expect(account.signedInName == nil && account.isLockOn)
        }
        composer.start(.note(note))
        composer.name = "Ben"
        composer.address = "221B Baker Street"
        composer.password = "password"
        try account.lockNow()
        #expect(composer.name.isEmpty && composer.address.isEmpty && composer.password.isEmpty)
    }
}
