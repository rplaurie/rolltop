import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The local lock with an account, with stand-ins for the server and the Keychain.
@MainActor
@Suite struct AccountLockTests {
    private let mac: TestMac
    private var app: AppModel { mac.app }
    private var account: AccountModel { mac.flow.account }
    private var titles: [String]? { app.notes?.notes.map(\.title) }

    init() throws {
        mac = try TestMac()
        try mac.write("A note")
    }

    private func signIn(_ password: String = "first password") async throws(AccountFailure) {
        try await account.signIn(name: "Ada", address: "address", password: password)
    }

    private func signInAndLock() async throws {
        try await signIn()
        try await account.turnOnLock(password: "first password")
    }

    /// Whether the token or the identity can be read in the stand-in for the Keychain.
    private var isSessionReadable: Bool { mac.store.session != nil }

    private func isPlainKeyStored(in keys: MemoryKeyStore) -> Bool {
        [keys.key, keys.nextKey].contains { stored in
            if let stored, case .plain = StoredKey(stored) { true } else { false }
        }
    }

    private func expectLocked(_ mac: TestMac, name: String = "Ada", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(mac.app.notes == nil, sourceLocation: sourceLocation)
        #expect(mac.app.vault == nil, sourceLocation: sourceLocation)
        #expect(mac.app.openKey == nil, sourceLocation: sourceLocation)
        #expect(mac.app.lock == nil, sourceLocation: sourceLocation)
        #expect(mac.flow.account.lockedName == name, sourceLocation: sourceLocation)
        #expect(mac.flow.account.session == nil, sourceLocation: sourceLocation)
        #expect(mac.sync.state == nil, sourceLocation: sourceLocation)
    }

    // MARK: On and off

    @Test func turningItOnAndOff() async throws {
        #expect(!account.isLockOn)
        try await signInAndLock()
        #expect(mac.client.typed == ["first password"])
        #expect(account.isLockOn)
        #expect(!isPlainKeyStored(in: mac.keys))
        #expect(!isSessionReadable)
        // Everything goes on as before.
        #expect(titles == ["A note"])
        #expect(account.signedInName == "Ada")

        let next = try await mac.relaunched()
        expectLocked(next)
        #expect(await next.unlock(password: "wrong") == "That isn’t the password.")
        expectLocked(next)
        // Without a connection.
        next.client.error = .Connection(message: "offline")
        #expect(await next.unlock(password: "first password") == nil)
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        #expect(next.flow.account.session == session("signed in"))

        await #expect(throws: AccountFailure.vault(.wrongPassword(name: "Ada"))) {
            try await next.flow.account.turnOffLock(password: "wrong")
        }
        #expect(next.flow.account.isLockOn && !isPlainKeyStored(in: next.keys))
        try await next.flow.account.turnOffLock(password: "first password")
        #expect(!next.flow.account.isLockOn)
        #expect(next.keys.key == accountKey)
        #expect(next.store.opened(with: accountKey) == session("signed in"))
        #expect(try await next.relaunched().flow.account.signedInName == "Ada")
    }

    @Test func turningItOnNeedsTheRightPasswordAndKey() async throws {
        await #expect(throws: AccountFailure.account(.SessionEnded)) { try await account.turnOnLock(password: "p") }
        try await signIn()
        mac.client.error = .WrongPassword
        await #expect(throws: AccountFailure.account(.WrongPassword)) { try await account.turnOnLock(password: "p") }
        mac.client.error = nil
        // The recovery key couldn't open the notes.
        mac.client.vaultKey = Data(repeating: 9, count: 32)
        await #expect(throws: AccountFailure.otherKey) { try await account.turnOnLock(password: "p") }
        #expect(!account.isLockOn)
        #expect(mac.keys.key == accountKey)
        #expect(mac.store.opened(with: accountKey) == session("signed in"))
    }

    /// Crashes after every Keychain call of the vault key, and before the session is saved.
    @Test(arguments: [true, false])
    func aCrashWhileTurningItOnOrOff(isTurningOn: Bool) async throws {
        for calls in (-1)... {
            let mac = try TestMac()
            try mac.write("A note")
            try await mac.flow.account.signIn(name: "Ada", address: "address", password: "p")
            if !isTurningOn { try await mac.flow.account.turnOnLock(password: "p") }
            if calls < 0 { mac.store.losesNextSave = true } else { mac.keys.callsUntilCrash = calls }
            if isTurningOn {
                try? await mac.flow.account.turnOnLock(password: "p")
            } else {
                try? await mac.flow.account.turnOffLock(password: "p")
            }

            let next = try await mac.relaunched()
            if next.app.lockedName != nil {
                #expect(!isPlainKeyStored(in: next.keys))
                #expect(await next.unlock(password: "p") == nil)
            }
            #expect(next.app.notes?.notes.map(\.title) == ["A note"], "\(calls)")
            #expect(next.flow.account.signedInName == "Ada", "\(calls)")
            // The session stays sealed even with the lock off.
            #expect(next.store.session == nil && next.store.opened(with: accountKey) != nil, "\(calls)")
            #expect(next.flow.account.isLockOn != isPlainKeyStored(in: next.keys), "\(calls)")
            if calls >= 0, !mac.keys.hasCrashed { break }
        }
    }

    enum Change: CaseIterable {
        case turnOn, turnOff, changePassword, signInAgain, newAccount, move, resetOnLockScreen
    }

    /// A Mac that is ready for `change`, with the password "old".
    private func prepare(_ change: Change) async throws -> TestMac {
        let mac = try TestMac(), account = mac.flow.account
        try mac.write("A note")
        if change == .move {
            // Notes with another key than the one of the account that they join.
            try await account.startSignUp(name: "Grace", address: "address", password: "old")
            try await account.finishSignUp()
            mac.client.vaultKey = try #require(mac.keys.key)
        } else {
            try await account.signIn(name: "Ada", address: "address", password: "old")
        }
        if change != .turnOn { try await account.turnOnLock(password: "old") }
        switch change {
        case .newAccount:
            mac.client.error = .SessionEnded
            try? await account.changePassword(current: "old", new: "?")
            mac.client.error = nil
            try await account.startSignUp(name: "Grace", address: "address", password: "new")
        case .move:
            mac.client.accountID = "other"
            try? await account.signIn(name: "Ada", address: "address", password: "new")
            #expect(account.waitingName == "Ada")
        case .resetOnLockScreen:
            return try await mac.relaunched()
        default:
            break
        }
        return mac
    }

    private func make(_ change: Change, on account: AccountModel) async throws(AccountFailure) {
        switch change {
        case .turnOn: try await account.turnOnLock(password: "old")
        case .turnOff: try await account.turnOffLock(password: "old")
        case .changePassword: try await account.changePassword(current: "old", new: "new")
        case .signInAgain: try await account.signIn(name: "Ada", address: "address", password: "new")
        case .newAccount: try await account.finishSignUp()
        case .move: try await account.joinNotes()
        case .resetOnLockScreen:
            try await account.resetPassword(name: "Ada", address: "address", recoveryKey: "words", newPassword: "new")
        }
    }

    /// The Keychain fails at every call, once or from then on, also when a key is read back.
    /// The app goes on, and what it shows is what the next launch finds. Signing out then
    /// leaves notes without a lock.
    @Test(arguments: Change.allCases, [true, false])
    func theLockIsShownAsItIsAfterAFailure(change: Change, onlyOneCallFails: Bool) async throws {
        var unchecked = 0
        for call in 0... {
            var hasFailed = false
            for signsOut in [false, true] {
                let context: Comment = "call \(call), signs out: \(signsOut)"
                let mac = try await prepare(change), account = mac.flow.account
                mac.keys.failingCalls = call..<(onlyOneCallFails ? call + 1 : .max)
                let failure: AccountFailure?
                do throws(AccountFailure) {
                    try await make(change, on: account)
                    failure = nil
                } catch {
                    failure = error
                }
                hasFailed = mac.keys.hasFailed
                mac.keys.failingCalls = 0..<0
                if case .lockNotChecked = failure { unchecked += 1 }

                let isOn = account.isLockOn, isOff = account.isLockOff, name = account.signedInName
                if !hasFailed { #expect(failure == nil && isOn == (change != .turnOff), context) }
                // The token is readable only while the lock is off.
                if isOn { #expect(mac.store.session == nil, context) }
                // The passwords that open the lock as the app shows it.
                let passwords = ["old", "new"].filter { password in
                    mac.app.lock.map { mac.app.opener.opens($0, password: password) } ?? true
                }
                // Notes that take the account's new password are not left without the account.
                if mac.app.lock != nil, passwords == ["new"] { #expect(name != nil, context) }
                if signsOut {
                    guard name != nil else { continue }
                    try await account.signOut()
                    #expect(account.isLockOff && account.signedInName == nil, context)
                    let next = try await mac.relaunched()
                    #expect(next.app.notes?.notes.map(\.title) == ["A note"], context)
                    #expect(next.flow.account.isLockOff && next.flow.account.signedInName == nil, context)
                    continue
                }

                let next = try await mac.relaunched()
                let asksForPassword = next.app.lockedName != nil
                if isOn || isOff {
                    #expect(isOn == asksForPassword && isOff != asksForPassword, context)
                } else {
                    // Then the window says that the Keychain can't be read.
                    guard case .failed(.keyStore) = mac.app.state else { return #expect(Bool(false), context) }
                }
                if asksForPassword {
                    var opened: [String] = []
                    for password in passwords where next.app.notes == nil {
                        if await next.unlock(password: password) == nil { opened.append(password) }
                    }
                    #expect(opened.count == 1, context)
                    // With the lock shown, exactly its password opens the notes.
                    if mac.app.lock != nil { #expect(opened == passwords, context) }
                }
                #expect(next.app.notes?.notes.map(\.title) == ["A note"], context)
                #expect(next.flow.account.isLockOn == asksForPassword, context)
                // While the notes can't be opened, the app doesn't know who is signed in.
                if mac.app.notes != nil { #expect(next.flow.account.signedInName == name, context) }
                #expect(isPlainKeyStored(in: next.keys) != asksForPassword && next.keys.nextKey == nil, context)
                if name != nil { #expect(next.store.session == nil && next.store.account != nil, context) }
            }
            // There was no call left to fail.
            if !hasFailed { break }
        }
        // Moving the notes opens them again, which reads the key.
        let isChecked = change == .move || change == .resetOnLockScreen
        #expect(unchecked == (isChecked ? 0 : 2))
    }

    /// The session stays sealed with the lock off.
    @Test func aSealedSessionOpensWithoutTheLock() async throws {
        try await signIn()
        mac.store.account = try SavedAccount.seal(session("signed in"), vaultKey: accountKey)
        #expect(try await mac.relaunched().flow.account.signedInName == "Ada")
        // With another vault key it is of no use, and the user signs in again.
        mac.store.account = try SavedAccount.seal(session("signed in"), vaultKey: Data(repeating: 9, count: 32))
        #expect(try await mac.relaunched().flow.account.signedInName == nil)
    }

    @Test func aSealedAccountReadsBack() throws {
        let sealed = try SavedAccount.seal(session("token"), vaultKey: accountKey)
        #expect(SavedAccount.stored(try SavedAccount.data(sealed)) == sealed)
        #expect(SavedAccount.stored(try SavedAccount.data(.open(session("token")))) == .open(session("token")))
        #expect(SavedAccount.stored(Data("nonsense".utf8)) == nil)
        let text = String(decoding: try SavedAccount.data(sealed), as: UTF8.self)
        #expect(!text.contains("identity") && !text.contains("token"))
    }

    // MARK: Lock Now

    @Test func lockingNowSavesAndStopsEverything() async throws {
        let live = FakeLive()
        mac.connect = { _ in live }
        _ = mac.sync
        try await signInAndLock()
        try await mac.wait { mac.sync.state == .synced }
        let notes = try #require(app.notes), vault = try #require(app.vault)
        notes.createNote(in: nil)
        notes.edit(try #require(notes.openNoteID), text: "Unsaved text")

        try account.lockNow()
        expectLocked(mac)
        #expect(app.lockCount == 1)
        #expect(live.isClosed.withLock { $0 })
        #expect(mac.client.hasForgottenMasterKey)
        #expect(throws: VaultError.self) { try vault.entries() }
        let syncs = mac.client.syncs.withLock { $0 }
        mac.sync.syncNow()
        mac.sync.macDidWake()
        #expect(!mac.sync.isRunning)
        #expect(mac.client.syncs.withLock { $0 } == syncs)

        #expect(await mac.unlock(password: "first password") == nil)
        #expect(titles.map(Set.init) == ["A note", "Unsaved text"])
        #expect(account.signedInName == "Ada")
        try await mac.wait { mac.sync.state == .synced }
        #expect(mac.client.syncs.withLock { $0 } > syncs)
    }

    /// The vault closes under a sync that waits for the server.
    @Test func lockingNowDuringASync() async throws {
        let gate = Gate()
        try await signInAndLock()
        mac.client.onSync = { vault, _, _ in
            await gate.wait()
            _ = try vault.entries()
            return report()
        }
        mac.sync.syncNow()
        try await mac.wait { mac.client.syncs.withLock { $0 } == 1 }
        try account.lockNow()
        try await mac.wait { !mac.sync.isRunning }
        gate.open()
        expectLocked(mac)
        mac.client.onSync = { _, _, _ in report() }
        #expect(await mac.unlock(password: "first password") == nil)
        try await mac.wait { mac.sync.state == .synced }
    }

    @Test func aNoteThatCantBeSavedStaysOpen() async throws {
        try await signInAndLock()
        let notes = try #require(app.notes)
        notes.createNote(in: nil)
        notes.edit(try #require(notes.openNoteID), text: String(repeating: "a", count: 2 << 20))
        #expect(throws: AccountFailure.unsavedNote) { try account.lockNow() }
        #expect(app.notes === notes)
        #expect(account.signedInName == "Ada")
        notes.discardChanges()
        try account.lockNow()
        expectLocked(mac)
    }

    // MARK: The password changes

    @Test func changingThePassword() async throws {
        try await signInAndLock()
        mac.client.error = .WrongPassword
        await #expect(throws: AccountFailure.account(.WrongPassword)) {
            try await account.changePassword(current: "?", new: "second password")
        }
        mac.client.error = nil
        let before = mac.keys.key
        try await account.changePassword(current: "first password", new: "second password")
        #expect(mac.keys.key != before)
        #expect(!isSessionReadable)

        let next = try await mac.relaunched()
        #expect(await next.unlock(password: "first password") != nil)
        #expect(await next.unlock(password: "second password") == nil)
        #expect(next.flow.account.session == session("changed"))
    }

    @Test func aChangedPasswordThatTheLockDoesntGet() async throws {
        try await signInAndLock()
        // The next key can't be saved.
        mac.keys.callsUntilCrash = 1
        await #expect {
            try await account.changePassword(current: "first password", new: "second password")
        } throws: {
            if case AccountFailure.lockNotChanged = $0 { true } else { false }
        }
        let next = try await mac.relaunched()
        #expect(await next.unlock(password: "first password") == nil)
        #expect(next.flow.account.session == session("changed"))
    }

    /// This Mac can't know, so the old password unlocks until the user signs in again.
    @Test func aPasswordChangedOnAnotherMac() async throws {
        try await signInAndLock()
        // Signing in with the open notes.
        try await signIn("second password")
        var next = try await mac.relaunched()
        #expect(await next.unlock(password: "first password") != nil)
        #expect(await next.unlock(password: "second password") == nil)

        // Or on the lock screen.
        next = try await next.relaunched()
        next.flow.open(.changePassword)
        #expect(next.flow.screen == nil)
        next.flow.open(.signIn)
        #expect(next.flow.name == "Ada")
        next.flow.address = "address"
        next.flow.password = "third password"
        next.flow.submit()
        await next.waitUntilIdle()
        #expect(next.flow.screen == .done(.signedIn))
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        #expect(next.flow.account.isLockOn)
        #expect(!isPlainKeyStored(in: next.keys) && next.store.session == nil)
        next = try await next.relaunched()
        #expect(await next.unlock(password: "third password") == nil)
    }

    @Test func aForgottenPassword() async throws {
        try await signInAndLock()
        let next = try await mac.relaunched()
        next.flow.open(.resetPassword)
        next.flow.address = "address"
        next.flow.recoveryKey = "words"
        next.flow.newPassword = "new password"
        next.flow.repeatedPassword = "new password"
        next.flow.submit()
        await next.waitUntilIdle()
        #expect(next.flow.screen == .done(.passwordReset))
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        let last = try await next.relaunched()
        expectLocked(last)
        #expect(await last.unlock(password: "new password") == nil)
        #expect(last.flow.account.session == session("reset"))
    }

    // MARK: Signing out

    /// Takes neither a password nor a connection.
    @Test func signingOutTurnsTheLockOff() async throws {
        try await signInAndLock()
        #expect(!account.isLockOff)
        let notes = app.notes
        mac.client.error = .Connection(message: "offline")
        mac.flow.open(.signOut)
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.screen == .done(.signedOut))
        #expect(mac.flow.failure == nil)
        #expect(account.isLockOff && !account.isLockOn)
        #expect(app.notes === notes)
        #expect(mac.store.account == nil)
        #expect(mac.keys.key == accountKey && mac.keys.nextKey == nil)
        await mac.client.waitForEnd()
        #expect(mac.client.ended == ["signed in"])

        let next = try await mac.relaunched()
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        #expect(next.flow.account.isLockOff)
        #expect(next.flow.account.signedInName == nil)
    }

    /// Also after unlocking, when the key comes from the password.
    @Test func signingOutAfterUnlocking() async throws {
        try await signInAndLock()
        let next = try await mac.relaunched()
        // While the notes are locked, the app doesn't have the key.
        next.flow.open(.signOut)
        #expect(next.flow.screen == nil)
        await #expect(throws: AccountFailure.self) { try await next.flow.account.signOut() }
        expectLocked(next)
        #expect(next.store.account != nil)

        #expect(await next.unlock(password: "first password") == nil)
        try await next.flow.account.signOut()
        #expect(try await next.relaunched().app.notes?.notes.map(\.title) == ["A note"])
    }

    /// Crashes after every Keychain call of the vault key, before and after the session is
    /// deleted. If the session can't be deleted, that is also the crash right before it.
    @Test(arguments: [true, false])
    func aCrashWhileSigningOut(deletesSession: Bool) async throws {
        for calls in 0... {
            let mac = try TestMac()
            try mac.write("A note")
            try await mac.flow.account.signIn(name: "Ada", address: "address", password: "p")
            try await mac.flow.account.turnOnLock(password: "p")
            mac.keys.callsUntilCrash = calls
            mac.store.isDenied = !deletesSession
            let failure: AccountFailure?
            do throws(AccountFailure) {
                try await mac.flow.account.signOut()
                failure = nil
            } catch {
                failure = error
            }
            // The app already shows what the Keychain holds.
            #expect(mac.flow.account.isLockOn != isPlainKeyStored(in: mac.keys), "\(calls)")
            #expect((mac.flow.account.signedInName == nil) == (mac.store.account == nil), "\(calls)")
            switch (calls, deletesSession) {
            case (0, _): #expect(failure.map { if case .lockStillOn = $0 { true } else { false } } == true)
            case (_, false): #expect(failure == .onlyLockTurnedOff("Access denied."))
            case (1, true): #expect(failure == .lockNotChecked(.off, "Access denied."))
            default: #expect(failure == nil)
            }

            let next = try await mac.relaunched(), account = next.flow.account
            #expect((next.app.lockedName != nil) == (calls == 0))
            if next.app.lockedName != nil { #expect(await next.unlock(password: "p") == nil) }
            #expect(next.app.notes?.notes.map(\.title) == ["A note"], "\(calls)")
            #expect(account.isLockOn != isPlainKeyStored(in: next.keys), "\(calls)")
            #expect((account.signedInName == nil) == (calls > 0 && deletesSession), "\(calls)")
            // The user can finish it, without a password.
            if account.signedInName != nil {
                next.flow.open(.signOut)
                next.flow.submit()
                await next.waitUntilIdle()
                #expect(next.flow.screen == .done(.signedOut) && next.flow.failure == nil, "\(calls)")
            }
            #expect(next.keys.key == accountKey && next.store.account == nil, "\(calls)")
            #expect(try await next.relaunched().flow.account.isLockOff, "\(calls)")
            if !mac.keys.hasCrashed { break }
        }
    }

    @Test func aLockThatCantBeTurnedOffStopsSigningOut() async throws {
        try await signInAndLock()
        let flow = mac.flow
        flow.open(.signOut)
        mac.keys.isDenied = true
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .signOut)
        #expect(flow.failure?.hasPrefix("You’re still signed in, and the lock is still on.") == true)
        #expect(account.isLockOn && account.signedInName == "Ada")
        #expect(mac.store.account != nil && mac.client.ended.isEmpty)

        // Now the lock goes, but the session doesn't.
        mac.keys.isDenied = false
        mac.store.isDenied = true
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .signOut)
        #expect(flow.failure?.hasPrefix("The lock is off now, but you’re still signed in") == true)
        #expect(account.isLockOff && account.signedInName == "Ada")
        #expect(mac.client.ended.isEmpty)

        mac.store.isDenied = false
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .done(.signedOut))
        #expect(flow.failure == nil)
        #expect(account.signedInName == nil)
    }

    /// The Keychain takes the key, but doesn't give it back. That is no plain success.
    @Test(arguments: [AccountFlow.Screen.signOut, .turnOffLock])
    func aLockThatCantBeChecked(screen: AccountFlow.Screen) async throws {
        try await signInAndLock()
        mac.keys.callsUntilCrash = 1
        mac.flow.open(screen)
        mac.flow.password = "first password"
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.screen == .done(screen == .signOut ? .signedOut : .lockOff))
        #expect(mac.flow.failure?.contains("couldn’t check") == true)
        #expect(account.isLockOff)
        #expect(try await mac.relaunched().flow.account.isLockOff)
    }

    /// The same when turning it on or changing its password.
    @Test(arguments: [AccountFlow.Screen.turnOnLock, .changePassword, .signIn])
    func aNewLockThatCantBeChecked(screen: AccountFlow.Screen) async throws {
        try await signIn()
        if screen != .turnOnLock { try await account.turnOnLock(password: "first password") }
        mac.flow.open(screen)
        mac.flow.address = "address"
        mac.flow.password = screen == .signIn ? "new password" : "first password"
        mac.flow.newPassword = "new password"
        mac.flow.repeatedPassword = "new password"
        let password = screen == .turnOnLock ? "first password" : "new password"
        // The call that reads back the current key.
        mac.keys.failingCalls = 3..<4
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.keys.hasFailed)
        let outcome: AccountFlow.Outcome = switch screen {
        case .turnOnLock: .lockOn
        case .changePassword: .passwordChanged
        default: .signedIn
        }
        #expect(mac.flow.screen == .done(outcome))
        #expect(mac.flow.failure?.contains("couldn’t check") == true)
        #expect(account.isLockOn && !account.isLockOff)
        #expect(!isSessionReadable)

        let next = try await mac.relaunched()
        expectLocked(next)
        #expect(await next.unlock(password: password) == nil)
        #expect(next.flow.account.signedInName == "Ada")
    }

    /// The password was changed on another Mac, for example. The app finds out from a sync,
    /// or when it next needs the server.
    @Test func aSessionThatTheServerEndsKeepsTheLock() async throws {
        try await signInAndLock()
        mac.client.onSync = { _, _, _ in throw SyncError.SignedOut }
        mac.sync.syncNow()
        try await mac.wait { mac.sync.state == .problem(.signedOut) }
        #expect(account.isLockOn && !isPlainKeyStored(in: mac.keys))

        try await endSession()
        #expect(account.isLockOn && !isPlainKeyStored(in: mac.keys))
        #expect(mac.store.account == nil)
        let next = try await mac.relaunched()
        expectLocked(next)
        #expect(await next.unlock(password: "first password") == nil)
        #expect(next.flow.account.signedInName == nil)
        #expect(next.flow.account.isLockOn)
        // Without an account, the lock can still be turned off.
        try await next.flow.account.turnOffLock(password: "first password")
        #expect(next.keys.key == accountKey)
    }

    private func endSession() async throws {
        mac.client.error = .SessionEnded
        await #expect(throws: AccountFailure.account(.SessionEnded)) {
            try await account.changePassword(current: "first password", new: "?")
        }
        mac.client.error = nil
        #expect(account.signedInName == nil)
    }

    @Test(arguments: ["id", "other"])
    func signingInAgainLeavesTheLockOff(accountID: String) async throws {
        // Notes with another key than the one of the account that they join.
        try await account.startSignUp(name: "Grace", address: "address", password: "old password")
        try await account.finishSignUp()
        mac.client.vaultKey = try #require(mac.keys.key)
        try await account.turnOnLock(password: "old password")
        try await account.signOut()

        mac.client.accountID = accountID
        if accountID == "id" {
            try await signIn("new password")
        } else {
            await #expect(throws: AccountFailure.otherAccount) { try await signIn("new password") }
            try await account.joinNotes()
        }
        #expect(account.isLockOff)
        #expect(mac.keys.key == accountKey && mac.keys.nextKey == nil)
        var next = try await mac.relaunched()
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        #expect(next.flow.account.session == session("signed in", accountID: accountID))

        // And it can be turned on again.
        next.client.vaultKey = accountKey
        try await next.flow.account.turnOnLock(password: "new password")
        next = try await next.relaunched()
        expectLocked(next)
        #expect(await next.unlock(password: "new password") == nil)
    }

    // MARK: Other accounts

    /// The notes were in an account with another key, and join the one of `FakeClient`.
    @Test func movingToAnotherAccount() async throws {
        let localKey = try #require(mac.keys.key)
        try await account.startSignUp(name: "Grace", address: "address", password: "old password")
        try await account.finishSignUp()
        mac.client.vaultKey = localKey
        try await account.turnOnLock(password: "old password")

        mac.client.accountID = "other"
        await #expect(throws: AccountFailure.otherAccount) { try await signIn("new password") }
        try await account.joinNotes()
        #expect(account.isLockOn)
        #expect(!isPlainKeyStored(in: mac.keys))
        #expect(titles == ["A note"])
        #expect(app.lock?.key == accountKey)

        let next = try await mac.relaunched()
        expectLocked(next)
        #expect(await next.unlock(password: "old password") != nil)
        #expect(await next.unlock(password: "new password") == nil)
        #expect(next.flow.account.session == session("signed in", accountID: "other"))
    }

    @Test func anotherAccountDoesntUnlock() async throws {
        try await account.startSignUp(name: "Grace", address: "address", password: "old password")
        try await account.finishSignUp()
        mac.client.vaultKey = try #require(mac.keys.key)
        try await account.turnOnLock(password: "old password")
        let next = try await mac.relaunched()
        let stored = next.keys.key
        await #expect(throws: AccountFailure.vault(.locked(name: "Ada"))) {
            try await next.flow.account.signIn(name: "Ada", address: "address", password: "p")
        }
        expectLocked(next)
        #expect(next.keys.key == stored && next.keys.nextKey == nil)
        await next.client.waitForEnd()
        #expect(next.client.ended == ["signed in"])
        await #expect(throws: AccountFailure.vault(.locked(name: "Ada"))) {
            try await next.flow.account.startSignUp(name: "Ada", address: "address", password: "p")
        }
        #expect(await next.unlock(password: "old password") == nil)
        #expect(next.flow.account.session == session("signed up"))
    }

    /// The server has ended the session of the old one, which keeps the lock on.
    @Test func aNewAccountGetsTheLock() async throws {
        try await signInAndLock()
        try await endSession()
        try await account.startSignUp(name: " Grace ", address: "address", password: "new password")
        // Nothing has changed yet.
        #expect(app.lock?.name == "Ada")
        try await account.finishSignUp()
        let next = try await mac.relaunched()
        expectLocked(next, name: "Grace")
        #expect(await next.unlock(password: "first password") != nil)
        #expect(await next.unlock(password: "new password") == nil)
        #expect(next.flow.account.session == session("signed up"))
    }

    /// Without the lock, the account is still sealed.
    @Test func withoutTheLockOnlyTheKeyIsPlain() async throws {
        try await signIn()
        #expect(mac.keys.key == accountKey)
        #expect(mac.store.opened(with: accountKey) == session("signed in"))
        #expect(throws: AccountFailure.unsavedNote) { try account.lockNow() }
        #expect(app.notes != nil)
    }
}
