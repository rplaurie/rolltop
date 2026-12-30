import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// Everything that uses the Keychain, while it takes its time or fails. The notes stay usable,
/// and an answer that comes too late changes nothing.
@MainActor
@Suite struct KeychainAccessTests {
    private let mac: TestMac
    private var app: AppModel { mac.app }
    private var flow: AccountFlow { mac.flow }
    private var account: AccountModel { mac.flow.account }

    init() throws {
        mac = try TestMac()
        try mac.write("A note")
    }

    private func signIn(locked: Bool = false, withTouchID: Bool = false) async throws {
        try await account.signIn(name: "Ada", address: "address", password: "old")
        if locked { try await account.turnOnLock(password: "old") }
        if withTouchID { try await account.turnOnTouchID(password: "old") }
    }

    // MARK: Off the main thread

    @Test func nothingHoldsUpTheMainThread() async throws {
        // `TestMac` itself opens the vault there.
        let calls = mac.keys.mainThreadCalls
        #expect(calls > 0)
        try await account.startSignUp(name: "Grace", address: "address", password: "old")
        try await account.finishSignUp()
        mac.client.vaultKey = try #require(mac.keys.key)
        try await account.turnOnLock(password: "old")
        try await account.turnOffLock(password: "old")
        try await account.signOut()
        mac.client.vaultKey = accountKey
        mac.client.accountID = "other"
        await #expect(throws: AccountFailure.otherAccount) { try await signIn() }
        try await account.joinNotes()
        try await account.turnOnLock(password: "old")
        try await account.turnOnTouchID(password: "old")
        try account.lockNow()
        #expect(await mac.unlock(password: "old") == nil)
        try account.lockNow()
        #expect(await mac.unlockWithTouchID() == nil)
        #expect(account.signedInName == "Ada")
        try await account.changePassword(current: "old", new: "new")
        mac.client.error = .SessionEnded
        await #expect(throws: AccountFailure.account(.SessionEnded)) {
            try await account.changePassword(current: "new", new: "?")
        }
        mac.client.error = nil
        mac.client.accountID = "id"
        try await account.signIn(name: "Ada", address: "address", password: "new")
        try await account.signOut()
        await app.checkTouchID()
        #expect(mac.keys.mainThreadCalls == calls)
        #expect(mac.store.mainThreadCalls == 0)
    }

    /// The whole launch, which `TestMac` does in another way.
    @Test func openingTheNotesAndTheAccount() async throws {
        try await signIn(locked: true)
        for unlocks in [false, true] {
            if unlocks { try await account.turnOffLock(password: "old") }
            app.vault?.close()
            let keys = mac.keys.relaunched()
            let next = AppModel(opener: VaultOpener(vaultURL: app.opener.vaultURL, keyStore: keys, wrapper: QuickWrapper(isSalted: true)))
            let flow = AccountFlow(account: AccountModel(app: next, client: mac.client, store: mac.store, defaults: mac.defaults))
            keys.isDenied = true
            await flow.openNotes()
            guard case .failed(.keyStore) = next.state else { return #expect(Bool(false), "expected a failure") }
            keys.isDenied = false
            // The second one does nothing.
            async let first: Void = flow.openNotes()
            async let second: Void = flow.openNotes()
            _ = await (first, second)
            if !unlocks {
                #expect(next.lockedName == "Ada" && flow.account.session == nil)
                #expect(await flow.unlock(password: "old") == nil)
                await flow.restore()
            }
            #expect(next.notes?.notes.map(\.title) == ["A note"])
            #expect(flow.account.session == session("signed in"))
            #expect(keys.mainThreadCalls == 0 && mac.store.mainThreadCalls == 0)
            next.vault?.close()
            if !unlocks { try await reopen() }
        }
    }

    /// Opens the notes of `mac` again after another model has used them.
    private func reopen() async throws {
        let saved = mac.store.account
        try? account.lockNow()
        mac.store.account = saved
        #expect(await mac.unlock(password: "old") == nil)
    }

    enum Action: CaseIterable {
        case restore, signUp, signOut, signOutWithLock, turnOnLock, turnOffLock, changePassword, move
    }

    @Test(arguments: Action.allCases)
    func theNotesStayUsableMeanwhile(action: Action) async throws {
        switch action {
        case .signUp: try await account.startSignUp(name: "Ada", address: "address", password: "password")
        case .signOutWithLock, .turnOffLock, .changePassword: try await signIn(locked: true)
        case .move:
            try await account.startSignUp(name: "Grace", address: "address", password: "old")
            try await account.finishSignUp()
        default: try await signIn()
        }
        let slow = SlowAnswer()
        defer { slow.answer() }
        // The move closes the vault. Delay the account write once it has reopened.
        if action != .move { mac.keys.slowAnswer = slow }
        mac.store.slowAnswer = slow
        let task = Task { [account] in
            switch action {
            case .restore: try await account.restore()
            case .signUp: try await account.finishSignUp()
            case .signOut, .signOutWithLock: try await account.signOut()
            case .turnOnLock: try await account.turnOnLock(password: "old")
            case .turnOffLock: try await account.turnOffLock(password: "old")
            case .changePassword: try await account.changePassword(current: "old", new: "new")
            case .move: try await account.signIn(name: "Ada", address: "address", password: "new")
            }
        }
        try await mac.wait { slow.isAwaited }
        // The main thread is free, or this couldn't run.
        let notes = try #require(app.notes)
        notes.createNote(in: nil)
        let note = try #require(notes.openNoteID)
        notes.edit(note, text: "Written meanwhile")
        #expect(notes.save())
        #expect(slow.isAwaited)
        if action != .restore {
            #expect(account.isWorking)
            await #expect(throws: AccountFailure.busy) { try await account.signOut() }
        }
        slow.answer()
        try await task.value
        app.notes?.closeNote()
        #expect(app.notes.map { Set($0.notes.map(\.title)) } == ["A note", "Written meanwhile"])
        #expect(!account.isWorking && mac.store.mainThreadCalls == 0)
        switch action {
        case .restore: #expect(account.session == session("signed in"))
        case .signUp: #expect(mac.client.signUpKey == mac.keys.key)
        case .signOut, .signOutWithLock: #expect(account.isLockOff && account.session == nil && mac.store.account == nil)
        case .turnOnLock, .changePassword: #expect(account.isLockOn && mac.store.session == nil && mac.store.account != nil)
        case .turnOffLock: #expect(account.isLockOff && mac.store.opened(with: accountKey) == session("signed in"))
        case .move: #expect(mac.keys.key == accountKey && mac.store.opened(with: accountKey) == session("signed in"))
        }
    }

    // MARK: Answers that come too late

    @Test(arguments: [true, false])
    func lockNowWinsOverReadingTheAccount(withTouchID: Bool) async throws {
        try await signIn(locked: true, withTouchID: withTouchID)
        try account.lockNow()
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        // The notes open without waiting for the account.
        #expect(await (withTouchID ? flow.unlockWithTouchID() : flow.unlock(password: "old")) == nil)
        #expect(app.notes != nil && account.session == nil)
        try await mac.wait { slow.isAwaited }
        try account.lockNow()
        #expect(app.lockedName == "Ada")
        slow.answer()
        // Everything that was asked before this is done.
        await app.keychain.read {}
        #expect(app.lockedName == "Ada" && app.notes == nil && account.session == nil)
        #expect(await mac.unlock(password: "old") == nil)
        #expect(account.session == session("signed in"))
    }

    /// The app quit before the session was sealed. It can be sealed only with the key, which is
    /// gone once the notes are locked.
    @Test func lockingNowTakesTheKeyAway() async throws {
        try await signIn(locked: true)
        try account.lockNow()
        mac.store.session = session("signed in")
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        #expect(await flow.unlock(password: "old") == nil)
        try await mac.wait { slow.isAwaited }
        try account.lockNow()
        slow.answer()
        await app.keychain.read {}
        #expect(mac.store.session == session("signed in") && account.session == nil)
        // The next time seals it.
        #expect(await mac.unlock(password: "old") == nil)
        #expect(account.session == session("signed in"))
        #expect(mac.store.session == nil && mac.store.account != nil)
    }

    /// Something that waits for the account hasn't begun.
    @Test func lockNowWinsOverWhatWaitsForTheAccount() async throws {
        try await signIn(locked: true)
        try account.lockNow()
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        #expect(await flow.unlock(password: "old") == nil)
        flow.open(.signOut)
        flow.submit()
        try await mac.wait { slow.isAwaited && account.canCancel }
        #expect(!account.isWorking && flow.canStop)
        try account.lockNow()
        slow.answer()
        await mac.waitUntilIdle()
        #expect(app.lockedName == "Ada" && flow.screen == .signOut)
        #expect(mac.store.account != nil && mac.client.ended.isEmpty)
        #expect(await mac.unlock(password: "old") == nil)
        #expect(account.session == session("signed in") && account.isLockOn)
    }

    /// Whoever signs out right after unlocking also ends the session that is still being read.
    @Test func signingOutWaitsForTheAccount() async throws {
        try await signIn(locked: true)
        try account.lockNow()
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        #expect(await flow.unlock(password: "old") == nil)
        let signingOut = Task { try await account.signOut() }
        try await mac.wait { slow.isAwaited && account.canCancel }
        slow.answer()
        try await signingOut.value
        await mac.client.waitForEnd()
        #expect(mac.client.ended == ["signed in"])
        #expect(account.session == nil && mac.store.account == nil && account.isLockOff)
        await flow.restore()
        #expect(account.session == nil)
    }

    /// The session of the notes that are about to move goes first, also if it is still being read
    /// when the server answers.
    @Test func switchingAccountsWaitsForTheOneBefore() async throws {
        mac.store.session = session("before", accountID: "before")
        let slow = SlowAnswer()
        mac.client.duringSignIn = { [mac] in
            mac.store.slowAnswer = slow
            mac.flow.account.startRestoring()
        }
        let signingIn = Task { try await signIn() }
        try await mac.wait { slow.isAwaited }
        #expect(mac.keys.key != accountKey)
        slow.answer()
        try await signingIn.value
        await mac.client.waitForEnd()
        #expect(mac.client.ended == ["before"])
        #expect(account.session == session("signed in") && mac.store.opened(with: accountKey) == session("signed in"))
        #expect(mac.keys.key == accountKey)
    }

    // MARK: Failures

    @Test func tryingAgain() async throws {
        mac.store.session = session("token")
        mac.store.isDenied = true
        await flow.restore()
        #expect(flow.restoreFailure?.contains("Access denied.") == true && account.session == nil)
        mac.store.isDenied = false
        // Clicked twice.
        async let first: Void = flow.restore()
        async let second: Void = flow.restore()
        _ = await (first, second)
        #expect(flow.restoreFailure == nil && account.session == session("token"))
    }

    /// A failure that comes too late isn't shown either.
    @Test func aLateFailure() async throws {
        try await signIn(locked: true)
        try account.lockNow()
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        mac.store.isDenied = true
        #expect(await flow.unlock(password: "old") == nil)
        try await mac.wait { slow.isAwaited }
        let restoring = Task { await flow.restore() }
        await Task.yield()
        try account.lockNow()
        slow.answer()
        await restoring.value
        #expect(flow.restoreFailure == nil && app.lockedName == "Ada")
    }

    // MARK: Quitting

    /// Quitting waits for everything that belongs to a change, and not for the server or for a
    /// question that changes nothing.
    @Test(arguments: [Action.signOutWithLock, .turnOnLock, .changePassword, .move])
    func quittingLosesNoWrite(action: Action) async throws {
        if action == .move {
            // This is several changes: the old session goes, the notes move and the new one comes.
            try await account.startSignUp(name: "Grace", address: "address", password: "old")
            try await account.finishSignUp()
            mac.client.vaultKey = try #require(mac.keys.key)
            try await account.turnOnLock(password: "old")
            mac.client.accountID = "other"
            await #expect(throws: AccountFailure.otherAccount) { try await signIn() }
        } else {
            try await signIn(locked: action != .turnOnLock)
        }
        let slow = SlowAnswer()
        switch action {
        // This begins with the session, and the others with the key.
        case .move: mac.store.slowAnswer = slow
        default: mac.keys.slowAnswer = slow
        }
        let change = Task { [account] in
            switch action {
            case .turnOnLock: try await account.turnOnLock(password: "old")
            case .changePassword: try await account.changePassword(current: "old", new: "new")
            case .move: try await account.joinNotes()
            default: try await account.signOut()
            }
        }
        try await mac.wait { slow.isAwaited }
        #expect(app.keychain.isChanging)
        let quitting = Task { await app.keychain.finish() }
        slow.answer()
        await quitting.value
        // What the next launch finds, without waiting for the app.
        let keys = mac.keys, store = mac.store
        #expect(keys.nextKey == nil)
        switch action {
        case .turnOnLock, .changePassword, .move:
            #expect(keys.key.map { if case .locked = StoredKey($0) { true } else { false } } == true)
            #expect(store.session == nil && store.account != nil)
            if action == .move { #expect(app.lock?.key == accountKey) }
        default: #expect(keys.key == accountKey && store.account == nil)
        }
        try await change.value
        #expect(!app.keychain.isChanging)
    }

    @Test func quittingWaitsOnlyForChanges() async throws {
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        let restoring = Task { await flow.restore() }
        try await mac.wait { slow.isAwaited }
        #expect(!app.keychain.isChanging && !app.keychain.isWriting)
        app.keychain.finishNow()
        await app.keychain.finish()
        slow.answer()
        await restoring.value
    }

    /// In the order they were asked for, also when no task can run on the main actor.
    @Test func theLastMomentWaitsForAllChanges() async {
        let queue = KeychainQueue(), log = Mutex<[Int]>([])
        let changes = (0..<20).map { number in Task { await queue.change { log.withLock { $0.append(number) } } } }
        await changes[0].value
        queue.finishNow()
        #expect(!queue.isWriting)
        for change in changes { await change.value }
        #expect(log.withLock { $0 } == Array(0..<20))
    }

    // MARK: What the window shows

    @Test func onlyASlowAnswerShowsThatSomethingHasBegun() async throws {
        let scheduler = ManualScheduler()
        let flow = AccountFlow(account: account, scheduler: scheduler)
        await flow.restore()
        // A quick answer never shows it.
        scheduler.advance(by: .seconds(60))
        #expect(!flow.isKeychainSlow)

        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        let restoring = Task { await flow.restore() }
        try await mac.wait { slow.isAwaited }
        #expect(!flow.isKeychainSlow)
        scheduler.advance(by: AccountFlow.slowDelay)
        #expect(flow.isKeychainSlow)
        slow.answer()
        await restoring.value
        #expect(!flow.isKeychainSlow)
    }
}
