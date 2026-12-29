import CryptoKit
import Foundation
import LocalAuthentication
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// Unlocking with Touch ID, with stand-ins for the Secure Enclave, the prompt and the file.
@MainActor
@Suite struct TouchIDTests {
    /// Notes of the account "Ada", locked with the password "old".
    private func lockedMac(withTouchID: Bool = true) async throws -> TestMac {
        let mac = try TestMac()
        try mac.write("A note")
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "old")
        try await mac.flow.account.turnOnLock(password: "old")
        if withTouchID { try await mac.flow.account.turnOnTouchID(password: "old") }
        return mac
    }

    /// The next launch, once it is known whether Touch ID is on.
    private func relaunch(_ mac: TestMac) async throws -> TestMac {
        let next = try mac.relaunched()
        await next.app.checkTouchID()
        return next
    }

    private func titles(_ mac: TestMac) -> [String]? { mac.app.notes?.notes.map(\.title) }

    /// The lock screen is there without Touch ID, and the password opens the notes.
    private func expectOnlyPassword(
        _ password: String = "old", opens mac: TestMac, _ context: Comment? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await mac.app.checkTouchID()
        #expect(mac.app.lockedName != nil, context, sourceLocation: sourceLocation)
        #expect(!mac.flow.account.canUnlockWithTouchID, context, sourceLocation: sourceLocation)
        #expect(await mac.flow.unlockWithTouchID() != nil, context, sourceLocation: sourceLocation)
        #expect(await mac.flow.unlock(password: password) == nil, context, sourceLocation: sourceLocation)
        #expect(titles(mac) == ["A note"], context, sourceLocation: sourceLocation)
    }

    // MARK: On and off

    @Test func turningItOnAndUnlocking() async throws {
        let mac = try await lockedMac(withTouchID: false), account = mac.flow.account
        await mac.app.checkTouchID()
        #expect(account.canTurnOnTouchID && !account.isTouchIDOn)
        #expect(mac.touchIDStore.copy == nil)
        let stored = mac.keys.key

        mac.client.error = .Connection(message: "offline")
        mac.flow.open(.turnOnTouchID)
        mac.flow.password = "wrong"
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.failure == "That isn’t the password." && mac.flow.failedField == .password)
        #expect(!account.isTouchIDOn && mac.touchIDStore.copy == nil)
        mac.flow.password = "old"
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.screen == .done(.touchIDOn) && mac.flow.failure == nil)
        #expect(account.isTouchIDOn && !account.canTurnOnTouchID && !account.canUnlockWithTouchID)
        #expect(mac.enclave.prompts == 0)
        // The Keychain items are as before.
        #expect(mac.keys.key == stored && mac.keys.nextKey == nil && mac.store.session == nil)

        let next = try await relaunch(mac)
        #expect(next.flow.account.canUnlockWithTouchID && !next.flow.account.canTurnOnTouchID)
        #expect(next.enclave.prompts == 0)
        #expect(await next.flow.unlockWithTouchID() == nil)
        #expect(titles(next) == ["A note"])
        #expect(next.flow.account.session == session("signed in"))
        #expect(next.flow.account.isLockOn && next.flow.account.isTouchIDOn)

        // Lock Now, and the password still works.
        try next.flow.account.lockNow()
        #expect(next.flow.account.canUnlockWithTouchID)
        #expect(await next.flow.unlock(password: "old") == nil)
        // The lock is a whole one: its password can be checked.
        try await next.flow.account.turnOffLock(password: "old")
        #expect(!next.flow.account.isTouchIDOn)
        await next.app.checkTouchID()
        #expect(next.touchIDStore.copy == nil)
    }

    @Test func itIsOfferedOnlyWithALockAndAUsableSensor() async throws {
        let mac = try TestMac(), account = mac.flow.account
        try await account.signIn(name: "Ada", address: "address", password: "old")
        #expect(!account.canTurnOnTouchID)
        await #expect(throws: AccountFailure.touchID(.unavailable)) { try await account.turnOnTouchID(password: "old") }
        try await account.turnOnLock(password: "old")
        await mac.app.checkTouchID()
        #expect(account.canTurnOnTouchID)
        mac.enclave.isUsable = false
        await #expect(throws: AccountFailure.touchID(.unavailable)) { try await account.turnOnTouchID(password: "old") }
        await mac.app.checkTouchID()
        #expect(!account.canTurnOnTouchID)
        #expect(mac.touchIDStore.copy == nil)
    }

    @Test func turningItOff() async throws {
        let mac = try await lockedMac(), account = mac.flow.account
        mac.touchIDStore.cannotDelete = true
        await #expect(throws: TouchIDFailure.notTurnedOff("Access denied.")) { try await account.turnOffTouchID() }
        #expect(account.isTouchIDOn)
        mac.touchIDStore.cannotDelete = false
        try await account.turnOffTouchID()
        #expect(!account.isTouchIDOn && account.isLockOn && account.touchIDNotice == nil)
        await expectOnlyPassword(opens: try await relaunch(mac))
    }

    @Test func failuresWhileTurningItOn() async throws {
        for step in 0..<4 {
            let mac = try await lockedMac(withTouchID: false), account = mac.flow.account
            let stored = mac.keys.key
            switch step {
            case 0: mac.enclave.cannotSeal = true
            case 1: mac.touchIDStore.cannotSave = true
            case 2: mac.touchIDStore.cannotLoad = true
            default: mac.enclave.fingerprints = nil
            }
            await #expect(throws: AccountFailure.self) { try await account.turnOnTouchID(password: "old") }
            #expect(!account.isTouchIDOn && account.isLockOn && mac.keys.key == stored, "\(step)")
            let next = try await relaunch(mac)
            #expect(await next.flow.unlock(password: "old") == nil, "\(step)")
            #expect(titles(next) == ["A note"], "\(step)")
        }
    }

    // MARK: Failures while unlocking

    /// None of these say anything about the copy, however often they happen.
    @Test(arguments: [
        (FingerprintError.cancelled, TouchIDFailure.cancelled), (.notRecognized, .notRecognized),
        (.lockedOut, .lockedOut), (.unavailable, .unavailable), (.refused, .didNotOpen),
    ])
    func aFailedPromptLeadsBackToThePassword(error: FingerprintError, failure: TouchIDFailure) async throws {
        let mac = try await relaunch(try await lockedMac())
        mac.enclave.error = error
        for _ in 0..<3 { #expect(await mac.flow.unlockWithTouchID() == failure.message) }
        #expect(mac.enclave.prompts == 3)
        #expect(mac.app.lockedName == "Ada" && mac.flow.account.canUnlockWithTouchID)
        #expect(await mac.flow.unlock(password: "old") == nil)
        #expect(mac.flow.account.isTouchIDOn)
        try mac.flow.account.lockNow()
        mac.enclave.error = nil
        #expect(await mac.flow.unlockWithTouchID() == nil)
        #expect(titles(mac) == ["A note"])
    }

    /// Such as with the lid closed. It comes back.
    @Test func aSensorThatCantBeUsedNow() async throws {
        let mac = try await lockedMac()
        mac.enclave.isUsable = false
        mac.enclave.fingerprints = nil
        let next = try await relaunch(mac)
        #expect(!next.flow.account.canUnlockWithTouchID && next.flow.account.isTouchIDOn)
        #expect(await next.flow.unlockWithTouchID() == TouchIDFailure.unavailable.message)
        #expect(next.enclave.prompts == 0)
        #expect(next.flow.account.touchIDNotice == nil)
        next.enclave.isUsable = true
        next.enclave.fingerprints = mac.enclave.relaunched().fingerprints ?? Data("one finger".utf8)
        await next.app.checkTouchID()
        #expect(await next.flow.unlockWithTouchID() == nil)
    }

    @Test(arguments: [Data("two fingers".utf8), Data()], [true, false])
    func otherFingerprintsTurnItOff(fingerprints: Data, canDelete: Bool) async throws {
        let mac = try await lockedMac()
        mac.enclave.fingerprints = fingerprints
        // Noticed at launch.
        var next = try await relaunch(mac)
        #expect(next.touchIDStore.copy == nil)
        #expect(next.flow.account.touchIDNotice == TouchIDFailure.fingerprintsChanged.message)
        await expectOnlyPassword(opens: next)
        #expect(next.enclave.prompts == 0)

        // Or only when the user wants to use it, even if the file can't be deleted.
        mac.enclave.fingerprints = Data("one finger".utf8)
        next = try await relaunch(mac)
        next.touchIDStore.cannotDelete = !canDelete
        next.enclave.fingerprints = fingerprints
        #expect(await next.flow.unlockWithTouchID() == TouchIDFailure.fingerprintsChanged.message)
        await expectOnlyPassword(opens: next)

        // The password turns it on again.
        try await next.flow.account.turnOnTouchID(password: "old")
        #expect(next.flow.account.touchIDNotice == nil)
        #expect(await (try await relaunch(next)).flow.unlockWithTouchID() == nil)
    }

    @Test func fingerprintsThatChangeWhileThePromptIsOpen() async throws {
        let mac = try await relaunch(try await lockedMac())
        mac.enclave.duringPrompt = { mac.enclave.fingerprints = Data("two fingers".utf8) }
        #expect(await mac.flow.unlockWithTouchID() == TouchIDFailure.fingerprintsChanged.message)
        #expect(mac.touchIDStore.copy == nil)
        await expectOnlyPassword(opens: mac)
    }

    /// The file is damaged, or what comes out doesn't open the notes. Never an error
    /// screen, and off only after the second time in a row.
    @Test(arguments: [nil, Data(repeating: 9, count: 32), Data("short".utf8)])
    func aCopyThatDoesntOpenTheNotes(wrongSecret: Data?) async throws {
        let mac = try await relaunch(try await lockedMac()), account = mac.flow.account
        func fail(_ fails: Bool) {
            mac.enclave.error = fails && wrongSecret == nil ? .damaged : nil
            mac.enclave.wrongSecret = fails ? wrongSecret : nil
        }
        fail(true)
        #expect(await mac.flow.unlockWithTouchID() == TouchIDFailure.didNotOpen.message)
        #expect(mac.app.lockedName == "Ada" && account.canUnlockWithTouchID)
        fail(false)
        #expect(await mac.flow.unlockWithTouchID() == nil)
        try account.lockNow()

        fail(true)
        #expect(await mac.flow.unlockWithTouchID() == TouchIDFailure.didNotOpen.message)
        #expect(await mac.flow.unlockWithTouchID() == TouchIDFailure.turnedOff.message)
        #expect(mac.touchIDStore.copy == nil && account.touchIDNotice == TouchIDFailure.turnedOff.message)
        await expectOnlyPassword(opens: mac)
    }

    /// macOS accepts the fingerprint but never lets the key be used. The user isn't stuck.
    @Test func aKeyThatIsAlwaysRefused() async throws {
        let mac = try await relaunch(try await lockedMac()), account = mac.flow.account
        mac.enclave.error = .refused
        for _ in 0..<3 { #expect(await mac.flow.unlockWithTouchID() == TouchIDFailure.didNotOpen.message) }
        #expect(await mac.flow.unlock(password: "old") == nil)
        #expect(titles(mac) == ["A note"] && account.isTouchIDOn && account.touchIDNotice == nil)
        try await account.turnOffTouchID()
        #expect(!account.isTouchIDOn && mac.touchIDStore.copy == nil)
        await expectOnlyPassword(opens: try await relaunch(mac))
    }

    @Test func aDamagedFile() async throws {
        let mac = try await lockedMac()
        mac.touchIDStore.copy = Data("nonsense".utf8)
        await expectOnlyPassword(opens: try await relaunch(mac))
        mac.touchIDStore.copy = nil
        await expectOnlyPassword(opens: try await relaunch(mac))
    }

    /// The Keychain fails at every call. Then the password, or trying again, opens the notes.
    @Test(arguments: [true, false])
    func theKeychainFailsWhileUnlocking(onlyOneCallFails: Bool) async throws {
        let start = try await lockedMac()
        for call in 0... {
            let mac = try await relaunch(start)
            let stored = mac.keys.key, copy = mac.touchIDStore.copy
            mac.keys.failingCalls = call..<(onlyOneCallFails ? call + 1 : .max)
            let failure = await mac.flow.unlockWithTouchID()
            let hasFailed = mac.keys.hasFailed
            mac.keys.failingCalls = 0..<0
            #expect(mac.keys.key == stored && mac.touchIDStore.copy == copy, "\(call)")
            #expect((failure == nil) == (mac.app.notes != nil), "\(call)")
            if mac.app.notes == nil {
                mac.app.open()
                #expect(await mac.flow.unlock(password: "old") == nil, "\(call)")
            }
            #expect(titles(mac) == ["A note"], "\(call)")
            if !hasFailed { break }
        }
    }

    // MARK: Off the main thread

    @Test func nothingHoldsUpTheMainThread() async throws {
        let mac = try await lockedMac()
        let next = try await relaunch(mac), calls = next.keys.mainThreadCalls
        #expect(await next.flow.unlockWithTouchID() == nil)
        try next.flow.account.lockNow()
        #expect(await next.flow.unlock(password: "wrong") != nil)
        #expect(await next.flow.unlockWithTouchID() == nil)
        try await next.flow.account.turnOffTouchID()
        try await next.flow.account.turnOnTouchID(password: "old")
        #expect(next.keys.mainThreadCalls == calls)
        // Turning off the lock asks the Keychain there, as it did before.
        try await next.flow.account.signOut()
        await next.app.checkTouchID()
        for mac in [mac, next] { #expect(!mac.enclave.wasOnMainThread && !mac.touchIDStore.wasOnMainThread) }
    }

    /// macOS doesn't answer. The lock screen has no button for Touch ID, but works.
    @Test func thePasswordDoesntWaitForMacOS() async throws {
        let mac = try await lockedMac()
        let next = try await relaunch(mac)
        #expect(await next.flow.unlock(password: "old") == nil)
        await next.app.checkTouchID()
        let answer = DispatchSemaphore(value: 0)
        next.enclave.statusWaits = answer
        try next.flow.account.lockNow()
        #expect(await next.flow.unlock(password: "old") == nil)
        #expect(titles(next) == ["A note"])
        next.enclave.statusWaits = nil
        for _ in 0..<10 { answer.signal() }
        await next.app.checkTouchID()
        #expect(next.flow.account.isTouchIDOn)
    }

    // MARK: Going on while the prompt is open

    @Test func aLateAnswerOpensNothing() async throws {
        let mac = try await relaunch(try await lockedMac()), account = mac.flow.account
        let gate = Gate()
        mac.enclave.duringPrompt = { await gate.wait() }
        let prompt = Task { await mac.flow.unlockWithTouchID() }
        try await mac.wait { mac.enclave.prompts == 1 }
        // The password works, and closes the prompt.
        let cancels = mac.enclave.cancels
        #expect(await mac.flow.unlock(password: "old") == nil)
        #expect(mac.enclave.cancels > cancels)
        try account.lockNow()
        gate.open()
        #expect(await prompt.value == nil)
        #expect(mac.app.lockedName == "Ada" && mac.app.notes == nil && account.session == nil)
        #expect(await mac.flow.unlockWithTouchID() == nil)
    }

    /// As when the app quits.
    @Test func cancellingThePrompt() async throws {
        let mac = try await relaunch(try await lockedMac())
        mac.enclave.duringPrompt = { mac.app.cancelTouchID() }
        #expect(await mac.flow.unlockWithTouchID() == nil)
        #expect(mac.app.lockedName == "Ada" && mac.app.notes == nil)
    }

    // MARK: The lock changes

    enum Change: CaseIterable {
        case turnOffLock, signOut, changePassword, signInAgain, newAccount, move, resetOnLockScreen
    }

    /// A Mac with Touch ID on that is ready for `change`.
    private func prepare(_ change: Change) async throws -> TestMac {
        let mac: TestMac
        if change == .move {
            // Notes with another key than the one of the account that they join.
            mac = try TestMac()
            try mac.write("A note")
            try await mac.flow.account.startSignUp(name: "Grace", address: "address", password: "old")
            try await mac.flow.account.finishSignUp()
            mac.client.vaultKey = try #require(mac.keys.key)
            try await mac.flow.account.turnOnLock(password: "old")
            try await mac.flow.account.turnOnTouchID(password: "old")
            mac.client.accountID = "other"
            try? await mac.flow.account.signIn(name: "Ada", address: "address", password: "new")
            #expect(mac.flow.account.waitingName == "Ada")
        } else {
            mac = try await lockedMac()
        }
        if change == .newAccount {
            mac.client.error = .SessionEnded
            try? await mac.flow.account.changePassword(current: "old", new: "?")
            mac.client.error = nil
            try await mac.flow.account.startSignUp(name: "Grace", address: "address", password: "new")
        }
        #expect(mac.flow.account.isTouchIDOn)
        return change == .resetOnLockScreen ? try await relaunch(mac) : mac
    }

    private func make(_ change: Change, on account: AccountModel) async throws(AccountFailure) {
        switch change {
        case .turnOffLock: try await account.turnOffLock(password: "old")
        case .signOut: try await account.signOut()
        case .changePassword: try await account.changePassword(current: "old", new: "new")
        case .signInAgain: try await account.signIn(name: "Ada", address: "address", password: "new")
        case .newAccount: try await account.finishSignUp()
        case .move: try await account.joinNotes()
        case .resetOnLockScreen:
            try await account.resetPassword(name: "Ada", address: "address", recoveryKey: "words", newPassword: "new")
        }
    }

    @Test(arguments: Change.allCases, [true, false])
    func everyChangeOfTheLockTurnsItOff(change: Change, canDelete: Bool) async throws {
        let mac = try await prepare(change), account = mac.flow.account
        let old = mac.touchIDStore.copy
        mac.touchIDStore.cannotDelete = !canDelete
        // A file that can't be deleted never gets in the way.
        try await make(change, on: account)
        // At once, and the file goes right after.
        #expect(!account.isTouchIDOn)
        await mac.app.checkTouchID()
        #expect((mac.touchIDStore.copy == nil) == canDelete)
        // Not even with the old file back.
        mac.touchIDStore.copy = old
        let next = try await relaunch(mac)
        #expect(next.touchIDStore.copy == nil)
        if change == .turnOffLock || change == .signOut {
            #expect(titles(next) == ["A note"] && !next.flow.account.isTouchIDOn)
            // Nor for a new lock with the same password.
            guard change == .turnOffLock else { return }
            try await next.flow.account.turnOnLock(password: "old")
            next.touchIDStore.copy = old
            await expectOnlyPassword(opens: try await relaunch(next))
        } else {
            await expectOnlyPassword("new", opens: next)
        }
    }

    /// Crashes after every Keychain call. Touch ID then works only for the lock it was made
    /// for, and one of the passwords always opens the notes.
    @Test(arguments: Change.allCases)
    func aCrashWhileTheLockChanges(change: Change) async throws {
        for calls in 0... {
            let mac = try await prepare(change)
            let old = mac.touchIDStore.copy, stored = mac.keys.key
            mac.keys.callsUntilCrash = calls
            try? await make(change, on: mac.flow.account)
            await mac.app.checkTouchID()
            // The file is the last thing to go.
            mac.touchIDStore.copy = old
            for usesTouchID in [true, false] {
                let next = try await relaunch(mac)
                if next.app.lockedName != nil {
                    if next.keys.key != stored { #expect(!next.flow.account.canUnlockWithTouchID, "\(calls)") }
                    if usesTouchID { _ = await next.flow.unlockWithTouchID() }
                    for password in ["old", "new"] where next.app.notes == nil {
                        _ = await next.flow.unlock(password: password)
                    }
                }
                #expect(titles(next) == ["A note"], "\(calls), \(usesTouchID)")
                next.app.vault?.close()
            }
            if !mac.keys.hasCrashed { break }
        }
    }

    /// The account window says that it's off, but only if it was on.
    @Test(arguments: [true, false])
    func theWindowSaysWhatAPasswordChangeDoes(withTouchID: Bool) async throws {
        let mac = try await lockedMac(withTouchID: withTouchID)
        mac.flow.open(.changePassword)
        mac.flow.password = "old"
        mac.flow.newPassword = "new password"
        mac.flow.repeatedPassword = "new password"
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.screen == .done(.passwordChanged))
        #expect(mac.flow.hasTurnedOffTouchID == withTouchID)
        mac.flow.stop()
        mac.flow.open(.signOut)
        mac.flow.submit()
        await mac.waitUntilIdle()
        #expect(mac.flow.screen == .done(.signedOut) && !mac.flow.hasTurnedOffTouchID)
    }

    // MARK: The real parts

    @Test func theFileIsPrivateAndNotInBackups() throws {
        let directory = try TemporaryDirectory()
        let file = TouchIDFile(url: directory.url.appending(path: "touch-id.json"))
        #expect(try file.load() == nil)
        try file.delete()
        for text in ["first", "second"] {
            try file.save(Data(text.utf8))
            #expect(try file.load() == Data(text.utf8))
            let permissions = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions]
            #expect(permissions as? Int == 0o600)
            // A new URL, because the old one remembers its values.
            let url = URL(filePath: file.url.path)
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == ["touch-id.json"])
        }
        try file.delete()
        #expect(try file.load() == nil)
        // Nothing is left of one that can't be saved.
        try FileManager.default.createDirectory(at: file.url.appending(path: "in the way"), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try file.save(Data("third".utf8)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == ["touch-id.json"])
    }

    /// Makes a real key, which is kept nowhere. Never opens it, because that shows a prompt.
    @Test(.enabled(if: SecureEnclave.isAvailable && LAContext().biometryType == .touchID))
    func theSecureEnclaveSealsWithoutAPrompt() throws {
        let enclave = SecureEnclaveFingerprints(), secret = Data(repeating: 7, count: 32)
        // Fails on a Mac that has Touch ID but no fingerprints.
        guard enclave.status().fingerprints?.isEmpty == false else { return }
        let sealed: [Data]
        do {
            sealed = try [0, 1].map { _ in try enclave.seal(secret, info: Data()) }
        } catch let error as NSError where error.code == Int(errSecInteractionNotAllowed) {
            // The screen is locked, and macOS makes no such key then.
            return
        }
        #expect(sealed[0] != sealed[1])
        #expect(!String(decoding: sealed[0], as: UTF8.self).contains(secret.base64EncodedString()))
    }

    @Test func whatMacOSSaysAboutThePrompt() {
        func reason(_ code: LAError.Code, isUsable: Bool = true) -> FingerprintError {
            SecureEnclaveFingerprints.reason(for: LAError(code), isUsable: isUsable)
        }
        #expect(reason(.userCancel) == .cancelled)
        #expect(reason(.systemCancel) == .cancelled)
        // The lid is closed.
        #expect(reason(.systemCancel, isUsable: false) == .unavailable)
        #expect(reason(.authenticationFailed) == .notRecognized)
        #expect(reason(.biometryLockout, isUsable: false) == .lockedOut)
        #expect(reason(.biometryNotAvailable) == .unavailable)
        #expect(SecureEnclaveFingerprints.reason(for: CocoaError(.featureUnsupported), isUsable: true) == .unavailable)

        // About the key itself, when a fingerprint was accepted or the key has asked for one.
        func keyReason(_ domain: String, _ code: Int) -> FingerprintError {
            SecureEnclaveFingerprints.keyReason(for: NSError(domain: domain, code: code), isUsable: true)
        }
        #expect(keyReason(LAErrorDomain, LAError.userCancel.rawValue) == .cancelled)
        #expect(keyReason(LAErrorDomain, LAError.biometryLockout.rawValue) == .lockedOut)
        #expect(keyReason(LAErrorDomain, LAError.notInteractive.rawValue) == .unavailable)
        #expect(keyReason(NSOSStatusErrorDomain, Int(errSecInteractionNotAllowed)) == .refused)
        #expect(keyReason("CryptoTokenKit", -3) == .refused)
    }
}
