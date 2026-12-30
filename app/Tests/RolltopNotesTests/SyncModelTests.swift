import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// When the app syncs and what it says about it, with a stand-in for the server.
@MainActor
@Suite struct SyncModelTests {
    private let mac: TestMac
    private let scheduler = ManualScheduler()
    private var client: FakeClient { mac.client }
    private var sync: SyncModel { mac.sync }
    private var account: AccountModel { mac.flow.account }
    private var syncs: Int { client.syncs.withLock { $0 } }

    init() throws {
        mac = try TestMac()
        mac.scheduler = scheduler
    }

    /// The app has opened on a Mac that is signed in, and the first sync is done.
    private func launch(_ result: Result<SyncReport, SyncError> = .success(report())) async throws {
        mac.store.session = session("token")
        answer(result)
        _ = sync
        try await account.restore()
        try await idle()
        #expect(syncs == 1)
    }

    private func answer(_ result: Result<SyncReport, SyncError>) {
        client.onSync = { _, _, _ in try result.get() }
    }

    private func idle() async throws { try await mac.wait { !sync.isRunning } }

    private func advance(_ time: Duration) async throws {
        scheduler.advance(by: time)
        try await idle()
    }

    // MARK: Without an account

    @Test func withoutAnAccountNothingHappens() async throws {
        #expect(sync.state == nil)
        try await account.restore()
        try mac.write("A note")
        sync.syncNow()
        sync.serverDidChange()
        sync.macDidWake()
        sync.networkDidChange(isOnline: false)
        sync.networkDidChange(isOnline: true)
        #expect(!sync.hasWorkBeforeQuitting)
        await sync.finishBeforeQuitting()
        try await advance(.seconds(3600))
        #expect(syncs == 0)
        #expect(sync.state == nil)
        #expect(sync.backup() == nil)
        #expect(await sync.backupInBackground() == nil)
    }

    @Test func signingUpInAndOut() async throws {
        _ = sync
        try mac.write("A note")
        try await account.startSignUp(name: "Ada", address: "address", password: "password")
        try await idle()
        #expect(syncs == 0)
        try await account.finishSignUp()
        try await idle()
        #expect(syncs == 1)
        #expect(sync.state == .synced)
        try await account.signOut()
        #expect(sync.state == nil)
        try mac.write("Another")
        sync.serverDidChange()
        try await advance(.seconds(3600))
        #expect(syncs == 1)
    }

    // MARK: When to sync

    @Test func editsAreGrouped() async throws {
        try await launch()
        #expect(sync.state == .synced)
        try mac.write("One")
        #expect(sync.state == .syncing)
        try await advance(.seconds(2))
        try mac.write("Two")
        try await advance(.seconds(2))
        #expect(syncs == 1)
        try await advance(.seconds(1))
        #expect(syncs == 2)
        #expect(sync.state == .synced)
        try await advance(.seconds(60))
        #expect(syncs == 2)

        // Typing that doesn't stop.
        let notes = try #require(mac.app.notes)
        notes.createNote(in: nil)
        for second in 0..<30 {
            notes.edit(try #require(notes.openNoteID), text: "\(second)")
            try await advance(.seconds(1))
        }
        #expect(syncs == 3)
    }

    @Test func wakingUpTheNetworkAndTheServer() async throws {
        try await launch()
        sync.macDidWake()
        try await idle()
        sync.serverDidChange()
        try await idle()
        #expect(syncs == 3)
        // Nothing new for a Mac that was online already.
        sync.networkDidChange(isOnline: true)
        sync.networkDidChange(isOnline: false)
        try await idle()
        #expect(syncs == 3)
        sync.networkDidChange(isOnline: true)
        try await idle()
        #expect(syncs == 4)
    }

    @Test func onlyOneSyncAtATime() async throws {
        let running = Mutex(0), gate = Gate()
        let most = Mutex(0)
        client.onSync = { _, _, _ in
            let now = running.withLock { $0 += 1; return $0 }
            most.withLock { $0 = max($0, now) }
            await gate.wait()
            running.withLock { $0 -= 1 }
            return report()
        }
        mac.store.session = session("token")
        _ = sync
        try await account.restore()
        try await mac.wait { syncs == 1 }
        for _ in 0..<5 {
            sync.syncNow()
            sync.serverDidChange()
            sync.macDidWake()
        }
        try mac.write("Meanwhile")
        scheduler.advance(by: .seconds(3))
        #expect(sync.state == .syncing)
        gate.open()
        try await idle()
        // All of them together get one more.
        #expect(syncs == 2)
        #expect(most.withLock { $0 } == 1)
        #expect(sync.state == .synced)
    }

    // MARK: What is backed up

    /// The core has the tests of what the server has confirmed. Here it never confirms anything.
    @Test func nothingIsBackedUpBeforeTheFirstSync() async throws {
        try mac.write("One")
        try await launch(.failure(.Offline(message: "")))
        try mac.write("Two")
        _ = try mac.app.vault?.saveDraft(id: nil, loadedBody: "", title: "Three", body: "# Three", answers: nil)
        #expect(sync.backup() == Backup(notes: 0, folders: 0, letters: 0, waiting: 3))
        #expect(await sync.backupInBackground() == sync.backup())
        answer(.failure(.SignedOut))
        sync.syncNow()
        try await idle()
        #expect(sync.backup()?.waiting == 3)
        try await account.signOut()
        #expect(sync.backup() == nil)
    }

    @Test(arguments: [
        (0, 0, 0, 0, "Nothing backed up yet"),
        (0, 0, 0, 1, "Nothing backed up yet, 1 change waiting"),
        (1, 0, 0, 0, "1 note backed up, nothing waiting"),
        (1204, 0, 0, 3, "\(1204.formatted()) notes backed up, 3 changes waiting"),
        (0, 1, 2, 0, "1 folder and 2 letters backed up, nothing waiting"),
        (5, 2, 1, 2000, "5 notes, 2 folders and 1 letter backed up, \(2000.formatted()) changes waiting"),
    ] as [(UInt32, UInt32, UInt32, UInt32, String)])
    func theBackupInWords(notes: UInt32, folders: UInt32, letters: UInt32, waiting: UInt32, words: String) {
        #expect(Backup(notes: notes, folders: folders, letters: letters, waiting: waiting).summary == words)
    }

    // MARK: Changes that a sync brings

    @Test func changesShowAlsoIfTheSyncFailsLater() async throws {
        try await launch()
        client.onSync = { vault, _, observer in
            _ = try vault.createNote(parentId: nil, title: "Synced", body: "Synced")
            observer.vaultChanged(changes: VaultChanges(notes: true))
            throw SyncError.Offline(message: "")
        }
        sync.serverDidChange()
        try await idle()
        #expect(mac.app.notes?.notes.map(\.title) == ["Synced"])
        #expect(sync.state == .offline)
        #expect(!sync.hasWorkBeforeQuitting)
    }

    @Test func changesShowWhileTheSyncGoesOn() async throws {
        try await launch()
        let gate = Gate()
        client.onSync = { vault, _, observer in
            _ = try vault.createNote(parentId: nil, title: "Synced", body: "Synced")
            observer.vaultChanged(changes: VaultChanges(notes: true))
            await gate.wait()
            return report()
        }
        sync.serverDidChange()
        try await mac.wait { mac.app.notes?.notes.count == 1 }
        #expect(sync.isRunning)
        gate.open()
        try await idle()
    }

    // MARK: Errors

    @Test func waitsLongerAfterEachError() async throws {
        try await launch(.failure(.Offline(message: "")))
        #expect(sync.state == .offline)
        for (count, delay) in [5, 10, 20, 40, 80, 160, 300, 300].enumerated() {
            // Writing doesn't make it try sooner.
            try mac.write("Note")
            try await advance(.seconds(delay) - .milliseconds(1))
            #expect(syncs == count + 1)
            #expect(sync.state == .offline)
            try await advance(.milliseconds(1))
            #expect(syncs == count + 2)
        }
        // After a success it starts from the beginning.
        answer(.success(report()))
        sync.networkDidChange(isOnline: true)
        try await idle()
        #expect(sync.state == .synced)
        #expect(syncs == 10)
        answer(.failure(.Unavailable))
        sync.macDidWake()
        try await idle()
        #expect(sync.state == .delayed)
        try await advance(.seconds(5))
        #expect(syncs == 12)
    }

    @Test func aServerInTroubleIsLeftAlone() async throws {
        try await launch(.failure(.Unavailable))
        sync.serverDidChange()
        try mac.write("Note")
        try await advance(.seconds(4))
        #expect(syncs == 1)
        // But the user decides.
        sync.syncNow()
        #expect(sync.state == .syncing)
        try await idle()
        #expect(syncs == 2)
    }

    @Test func theServersTryAgainInIsFollowed() async throws {
        try await launch(.failure(.RateLimited(retryAfterSeconds: 120)))
        #expect(sync.state == .delayed)
        try mac.write("Note")
        sync.syncNow()
        sync.serverDidChange()
        sync.macDidWake()
        sync.networkDidChange(isOnline: false)
        sync.networkDidChange(isOnline: true)
        answer(.success(report()))
        try await advance(.seconds(119))
        #expect(syncs == 1)
        #expect(sync.state == .delayed)
        try await advance(.seconds(1))
        #expect(syncs == 2)
        #expect(sync.state == .synced)
    }

    /// The core allows a day at most, but nothing here may depend on that.
    @Test(arguments: [301, 86400, .max] as [UInt32])
    func aLongRateLimitCanBeCutShort(seconds: UInt32) async throws {
        try await launch(.failure(.RateLimited(retryAfterSeconds: seconds)))
        #expect(sync.state == .delayed)
        // Neither writing nor another Mac does that.
        try mac.write("Note")
        try await advance(.seconds(30))
        sync.serverDidChange()
        try await idle()
        #expect(syncs == 1)

        // The network can, but not each time that it comes and goes.
        for _ in 1...5 {
            sync.networkDidChange(isOnline: false)
            sync.networkDidChange(isOnline: true)
            sync.macDidWake()
            try await idle()
            try await advance(.seconds(20))
        }
        #expect(syncs == 2)
        try await advance(.seconds(200))
        sync.networkDidChange(isOnline: false)
        sync.networkDidChange(isOnline: true)
        try await idle()
        #expect(syncs == 3)

        // The user doesn't have to wait for that. But many clicks are still one try.
        for _ in 1...5 {
            sync.syncNow()
            try await idle()
            #expect(sync.state == .delayed)
        }
        #expect(syncs == 4)
        try await advance(.seconds(5))
        answer(.success(report()))
        sync.syncNow()
        #expect(sync.state == .syncing)
        try await idle()
        #expect(syncs == 5)
        #expect(sync.state == .synced)
    }

    @Test func whatAskedBeforeARateLimitWaitsToo() async throws {
        try await launch()
        let gate = Gate()
        client.onSync = { _, _, _ in
            await gate.wait()
            throw SyncError.RateLimited(retryAfterSeconds: .max)
        }
        sync.serverDidChange()
        try await mac.wait { syncs == 2 }
        sync.syncNow()
        gate.open()
        try await idle()
        #expect(syncs == 2)
        #expect(sync.state == .delayed)
    }

    /// Many Macs mustn't all come back at once.
    @Test func everyWaitIsSpread() async throws {
        mac.jitter = 1.25...1.25
        try await launch(.failure(.Offline(message: "")))
        for (count, (result, delay)) in ([
            (.failure(.RateLimited(retryAfterSeconds: 1)), 6.25),
            // The one before has counted as a failure, but the server wants more than that.
            (.failure(.RateLimited(retryAfterSeconds: 120)), 12.5),
            (.failure(.Unavailable), 150),
            (.success(report(waiting: 1, isStorageFull: true, limit: 2_000_000, limitGrowsIn: 1000)), 50),
            (.success(report()), 1250),
        ] as [(Result<SyncReport, SyncError>, Double)]).enumerated() {
            answer(result)
            try await advance(.seconds(delay) - .milliseconds(1))
            #expect(syncs == count + 1)
            try await advance(.milliseconds(1))
            #expect(syncs == count + 2)
        }
        try await advance(.seconds(3600))
        #expect(syncs == 6)
    }

    @Test func aLimitThatMakesNoSenseCanBeShown() {
        #expect(SyncProblem.storageFull(limit: .max).message.contains("It has room for"))
    }

    @Test func signedOutElsewhere() async throws {
        try await launch(.failure(.SignedOut))
        #expect(sync.state == .problem(.signedOut))
        #expect(sync.state?.needsSignIn == true)
        // It stays until the user does something, also after a relaunch.
        #expect(mac.store.account != nil)
        try mac.write("Note")
        sync.syncNow()
        sync.serverDidChange()
        sync.macDidWake()
        try await advance(.seconds(3600))
        #expect(syncs == 1)
        #expect(sync.state == .problem(.signedOut))

        answer(.success(report()))
        mac.flow.open(.signIn)
        #expect(mac.flow.name == "Ada")
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await idle()
        #expect(sync.state == .synced)
        #expect(mac.app.notes?.notes.map(\.title) == ["Note"])
    }

    @Test func whatNeedsTheUser() async throws {
        try await launch()
        try mac.write("Long note")
        let note = try #require(mac.app.notes?.notes.first?.id)
        for (result, problem) in [
            (report(waiting: 2, isStorageFull: true, limit: 1000), SyncProblem.storageFull(limit: 1000)),
            (report(waiting: 1, tooLarge: [note]), .tooLarge(titles: ["Long note"], first: note)),
            (report(waiting: 1, unreadable: 3), .unreadable(3)),
        ] {
            answer(.success(result))
            sync.syncNow()
            try await idle()
            #expect(sync.state == .problem(problem))
            let before = syncs
            // Trying again wouldn't help.
            try await advance(.seconds(3600))
            #expect(syncs == before)
        }
        answer(.failure(.WrongKey))
        sync.syncNow()
        try await idle()
        #expect(sync.state == .problem(.wrongKey))
    }

    @Test func aBigVaultFollowsWhenTheAccountGetsMoreRoom() async throws {
        try await launch(.success(report(waiting: 40, isStorageFull: true, limit: 2_000_000, limitGrowsIn: 7200)))
        #expect(sync.state == .partlySynced(used: 2_000_000, limit: 2_000_000))
        // No tries that can't work.
        try await advance(.seconds(7199))
        #expect(syncs == 1)
        answer(.success(report(waiting: 20, isStorageFull: true, limit: 3_000_000, limitGrowsIn: 86400)))
        try await advance(.seconds(1))
        #expect(syncs == 2)
        #expect(sync.state == .partlySynced(used: 3_000_000, limit: 3_000_000))
        // What the user writes meanwhile is sent as always: small changes may fit.
        try mac.write("New")
        try await advance(.seconds(3))
        #expect(syncs == 3)
        answer(.success(report()))
        try await advance(.seconds(86400))
        #expect(syncs == 4)
        #expect(sync.state == .synced)
    }

    /// The user hears about what they can solve themselves. The rest still follows.
    @Test func anotherProblemDoesNotHoldUpTheRest() async throws {
        let note = UUID()
        try await launch(.success(report(waiting: 9, tooLarge: [note], isStorageFull: true, limit: 2_000_000, limitGrowsIn: 7200)))
        #expect(sync.state == .problem(.tooLarge(titles: [""], first: note)))
        answer(.success(report(tooLarge: [note])))
        try await advance(.seconds(7200))
        #expect(syncs == 2)
    }

    @Test func aFullServerIsAskedOnceAnHour() async throws {
        try await launch(.success(report(waiting: 1, isStorageFull: true, limit: 2_000_000, limitGrowsIn: 60, serverIsFull: true)))
        #expect(sync.state == .serverFull)
        try await advance(.seconds(3599))
        #expect(syncs == 1)
        answer(.success(report()))
        try await advance(.seconds(1))
        #expect(syncs == 2)
        #expect(sync.state == .synced)
    }

    @Test func changesThatDidNotGetThroughAreTriedAgain() async throws {
        try await launch(.success(report(waiting: 1)))
        #expect(sync.state == .delayed)
        answer(.success(report()))
        try await advance(.seconds(5))
        #expect(syncs == 2)
        #expect(sync.state == .synced)
    }

    // MARK: Accounts and keys

    @Test func signingOutStopsARunningSync() async throws {
        try await launch()
        let gate = Gate(), wasStopped = Mutex(false)
        client.onSync = { _, _, observer in
            await gate.wait()
            wasStopped.withLock { $0 = observer.shouldStop() }
            throw SyncError.Stopped
        }
        sync.serverDidChange()
        try await mac.wait { syncs == 2 }
        try await account.signOut()
        #expect(sync.state == nil)
        // Nobody waits for it.
        try await idle()
        gate.open()
        try await mac.wait { wasStopped.withLock { $0 } }
        try await idle()
        #expect(syncs == 2)
        #expect(sync.state == nil)
    }

    @Test(arguments: SessionEnd.allCases, [.success(report(waiting: 1)), .failure(.RateLimited(retryAfterSeconds: 60)), .failure(.SignedOut)] as [Result<SyncReport, SyncError>])
    func aLateAnswerDoesNothing(ending: SessionEnd, late: Result<SyncReport, SyncError>) async throws {
        _ = sync
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        try await idle()
        let gate = Gate(), wasStopped = Mutex<Bool?>(nil), before = syncs
        client.onSync = { _, _, observer in
            await gate.wait()
            wasStopped.withLock { $0 = observer.shouldStop() }
            return try late.get()
        }
        sync.serverDidChange()
        try await mac.wait { syncs == before + 1 }
        answer(.success(report()))
        try await ending.happen(on: mac)
        try await idle()
        let after = syncs, state = sync.state
        #expect(state == (ending == .otherAccount ? .synced : nil))
        gate.open()
        try await mac.wait { wasStopped.withLock { $0 } != nil }
        #expect(wasStopped.withLock { $0 } == true)
        try await advance(.seconds(3600))
        #expect(syncs == after && sync.state == state)
        // Nothing keeps the next one from starting.
        if ending == .lock { #expect(await mac.unlock(password: "password") == nil) }
        sync.serverDidChange()
        try await idle()
        #expect(sync.state == (ending == .signOut ? nil : .synced))
        #expect((syncs > after) == (ending != .signOut))
    }

    /// The user signs out during a sync, and in to an account with another key.
    @Test func movingToAnotherKeyNeverOverlapsWithASync() async throws {
        try await launch()
        try mac.write("Note")
        let gate = Gate(), couldRead = Mutex<Bool?>(nil)
        let used = Mutex([(token: String, vault: Vault)]())
        client.onSync = { vault, session, _ in
            used.withLock { $0.append((session.token, vault)) }
            guard session.token == "token" else { return report() }
            await gate.wait()
            // The old sync can't touch the notes any more.
            couldRead.withLock { $0 = (try? vault.entries()) != nil }
            throw SyncError.Stopped
        }
        sync.syncNow()
        try await mac.wait { syncs == 2 }
        try await account.signOut()
        let oldKey = mac.keys.key
        try await account.signIn(name: "Ada", address: "address", password: "password")
        #expect(mac.keys.key == accountKey && oldKey != accountKey)
        #expect(mac.app.notes?.notes.map(\.title) == ["Note"])
        // The new account doesn't wait for an answer that nobody needs.
        try await idle()
        #expect(sync.state == .synced)
        gate.open()
        try await mac.wait { couldRead.withLock { $0 } != nil }
        #expect(couldRead.withLock { $0 } == false)
        let syncsUsed = used.withLock { $0 }
        #expect(syncsUsed.map(\.token) == ["token", "signed in"])
        #expect(syncsUsed.last?.vault === mac.app.vault)
        #expect(sync.state == .synced)
    }

    /// Another account is signed in to while the old, ended session is still there.
    @Test func theOldAccountIsGoneBeforeTheNotesMove() async throws {
        try await launch(.failure(.SignedOut))
        client.accountID = "other"
        client.onSync = { _, _, _ in report() }
        // The notes can't move.
        mac.keys.isDenied = true
        await #expect(throws: AccountFailure.self) {
            try await account.signIn(name: "Ada", address: "address", password: "password")
        }
        #expect(mac.store.account == nil)
        #expect(account.signedInName == nil)
        #expect(sync.state == nil)
        sync.macDidWake()
        try await idle()
        #expect(syncs == 1)
    }

    /// The old session ends in the middle of a sync, but only because there is a new one.
    @Test func changingThePasswordDuringASync() async throws {
        try await launch()
        let gate = Gate()
        client.onSync = { _, session, _ in
            if session.token == "changed" { return report() }
            await gate.wait()
            throw SyncError.SignedOut
        }
        sync.serverDidChange()
        try await mac.wait { syncs == 2 }
        try await account.changePassword(current: "old", new: "new password")
        try await idle()
        gate.open()
        try await Task.sleep(for: .milliseconds(20))
        #expect(sync.state == .synced)
        #expect(syncs == 3)
    }

    // MARK: Live updates

    @Test func aLiveConnectionLastsAsLongAsTheSession() async throws {
        var lives: [(token: String, live: FakeLive)] = []
        mac.connect = {
            lives.append(($0.token, FakeLive()))
            return lives.last?.live
        }
        _ = sync
        try mac.write("Note")
        #expect(lives.isEmpty)
        try await launch()
        #expect(lives.map(\.token) == ["token"])
        let first = try #require(lives.first?.live)
        first.send(.lookForNews(records: false, letters: true))
        first.send(.lookForNews(records: true, letters: false))
        try await mac.wait { syncs == 2 }
        try await idle()
        sync.macDidWake()
        sync.networkDidChange(isOnline: false)
        sync.networkDidChange(isOnline: true)
        #expect(first.checks.withLock { $0 } == 2)
        try await idle()

        // A new password ends the session, but that's no news.
        try await account.changePassword(current: "old", new: "new password")
        #expect(first.isClosed.withLock { $0 })
        #expect(lives.map(\.token) == ["token", "changed"])
        try await idle()
        #expect(sync.state == .synced)

        // On another Mac it is.
        let before = syncs
        lives[1].live.send(.signedOut)
        try await mac.wait { sync.state == .problem(.signedOut) }
        #expect(lives[1].live.isClosed.withLock { $0 })
        sync.syncNow()
        try await advance(.seconds(3600))
        #expect(syncs == before)
        #expect(lives.count == 2)

        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await idle()
        #expect(lives.map(\.token) == ["token", "changed", "signed in"])
        #expect(sync.state == .synced)
        try await account.signOut()
        #expect(lives[2].live.isClosed.withLock { $0 })
        #expect(lives.count == 3)
    }

    /// The live connection hears of it while a sync is waiting for its answer.
    @Test func aLateResultDoesNotHideThatTheSessionHasEnded() async throws {
        let live = FakeLive(), gate = Gate()
        mac.connect = { _ in live }
        try await launch()
        client.onSync = { _, _, _ in
            await gate.wait()
            throw SyncError.Offline(message: "")
        }
        sync.syncNow()
        try await mac.wait { syncs == 2 }
        live.send(.signedOut)
        try await mac.wait { sync.state == .problem(.signedOut) }
        gate.open()
        try await idle()
        try await Task.sleep(for: .milliseconds(20))
        #expect(sync.state == .problem(.signedOut))
        #expect(syncs == 2)
    }

    /// The Mac slept, and the answer will never come.
    @Test(arguments: [true, false])
    func aDeadConnectionHoldsNothingUp(afterSleep: Bool) async throws {
        try await launch()
        let gate = Gate(), wasStopped = Mutex(false), calls = Mutex(0)
        client.onSync = { _, _, observer in
            guard calls.withLock({ $0 += 1; return $0 }) == 1 else { return report() }
            await gate.wait()
            wasStopped.withLock { $0 = observer.shouldStop() }
            throw SyncError.Offline(message: "")
        }
        sync.serverDidChange()
        try await mac.wait { syncs == 2 }
        if afterSleep {
            sync.macDidWake()
        } else {
            sync.networkDidChange(isOnline: false)
            sync.networkDidChange(isOnline: true)
        }
        try await idle()
        #expect(syncs == 3)
        #expect(sync.state == .synced)
        gate.open()
        try await mac.wait { wasStopped.withLock { $0 } }
        #expect(sync.state == .synced)
    }

    @Test func aNoteThatCannotBeSavedKeepsTheUserSignedIn() async throws {
        try await launch(.failure(.SignedOut))
        client.accountID = "other"
        let notes = try #require(mac.app.notes)
        notes.createNote(in: nil)
        notes.edit(try #require(notes.openNoteID), text: String(repeating: "x", count: maxNoteBytes + 1))
        await #expect(throws: AccountFailure.unsavedNote) {
            try await account.signIn(name: "Ada", address: "address", password: "password")
        }
        #expect(mac.store.opened(with: try #require(mac.keys.key)) == session("token"))
        #expect(account.signedInName == "Ada")
    }

    // MARK: Quitting

    @Test func quittingSendsTheLastChanges() async throws {
        try await launch()
        #expect(!sync.hasWorkBeforeQuitting)
        try mac.write("Last words")
        #expect(sync.hasWorkBeforeQuitting)
        await sync.finishBeforeQuitting()
        #expect(syncs == 2)
        #expect(!sync.hasWorkBeforeQuitting)
    }

    @Test func quittingDoesNotWaitForASlowServer() async throws {
        try await launch()
        let gate = Gate()
        client.onSync = { _, _, _ in
            await gate.wait()
            return report()
        }
        try mac.write("Last words")
        let quitting = Task { await sync.finishBeforeQuitting() }
        try await mac.wait { syncs == 2 }
        scheduler.advance(by: SyncModel.quitLimit)
        await quitting.value
        #expect(sync.isRunning)
        gate.open()
        try await idle()

        // Offline it doesn't even try.
        answer(.failure(.Offline(message: "")))
        sync.syncNow()
        try await idle()
        try mac.write("More")
        #expect(!sync.hasWorkBeforeQuitting)
    }
}
