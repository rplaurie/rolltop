import Foundation
import Observation
import RolltopCore

/// The user's account, for the screens to show and change.
///
/// Signing up takes two steps, because nobody can ever show the recovery key again:
/// `startSignUp` makes it, and `finishSignUp` creates the account once the user has saved
/// it. Signing in can also take two, if the notes on this Mac belong to another account:
/// it then fails with `.otherAccount`, and `joinNotes` goes on.
///
/// The methods throw what went wrong. Unless that is `.sessionNotSaved`, `.lockNotChanged`,
/// `.lockNotChecked` or `.account(.Unconfirmed)`, the account is as it was.
///
/// The Keychain is used only in `AppModel.keychain`, off the main thread. Writes that belong
/// together are one piece of work there. While one of them is on its way, `isWorking` is true.
@MainActor
@Observable
public final class AccountModel {
    /// The signed-in account. The notes on this Mac have its key.
    private(set) var session: AccountSession? {
        didSet {
            sessionChanges += 1
            onChange()
        }
    }
    @ObservationIgnored private var sessionChanges = 0
    /// Called when `session` may have changed, and when `isWorking` has. `AccountEvents` sets this.
    @ObservationIgnored var onChange: () -> Void = {}
    /// The 24 words to show, while a sign-up waits for the user to save them.
    public private(set) var recoveryKey: String?
    /// Whether one of the methods is running. Others fail with `.busy` until it's done.
    public private(set) var isWorking = false
    /// Whether cancelling the task of the running method still stops it.
    public private(set) var canCancel = false

    /// The account that the notes on this Mac were last used with, also after signing
    /// out. The id says nothing about the user.
    private static let lastAccountKey = "lastAccountID"
    /// Signed in, but the user hasn't agreed to move the notes yet.
    private var waiting: (signedIn: SignedIn, lock: LockedKey?)?
    @ObservationIgnored private var signUp: PendingSignUp?
    /// The local lock with the password of the sign-up, if the lock is on.
    @ObservationIgnored private var signUpLock: LockedKey?
    /// The last `startRestoring`, until it is done or the notes are locked.
    @ObservationIgnored private var restoration: Restoration?
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let client: any AccountClientProtocol
    @ObservationIgnored private let store: any AccountStore
    @ObservationIgnored private let defaults: UserDefaults

    public init(
        app: AppModel,
        client: any AccountClientProtocol = AccountClient(),
        store: any AccountStore = KeychainAccountStore(),
        defaults: UserDefaults = .standard
    ) {
        self.app = app
        self.client = client
        self.store = store
        self.defaults = defaults
    }

    /// The name of the signed-in account as the user typed it, or nil.
    public var signedInName: String? { session?.name }

    /// The name of the account that `.otherAccount` was about.
    public var waitingName: String? { waiting?.signedIn.session.name }

    /// Whether there are notes here that would leave the account they were last used
    /// with if the user signed up for a new one.
    public var hasNotesOfAnotherAccount: Bool {
        session == nil && defaults.string(forKey: Self.lastAccountKey) != nil && hasNotes
    }

    private var hasNotes: Bool { app.notes?.hasNotes == true }

    /// Whose password the notes on this Mac wait for. Nil unless they are locked now. Until
    /// then it isn't known who is signed in.
    public var lockedName: String? { app.lockedName }

    /// Whether Rolltop asks for the password when it opens.
    public var isLockOn: Bool { app.isLockOn }

    /// Whether Rolltop opens without a password. If the notes couldn't be opened, that may not
    /// be known, and both this and `isLockOn` are false.
    public var isLockOff: Bool { app.notes != nil && !app.isLockOn }

    /// Whether Touch ID opens the lock too. It may not be usable right now.
    public var isTouchIDOn: Bool { app.isTouchIDOn }

    /// Whether the lock screen can offer Touch ID now.
    public var canUnlockWithTouchID: Bool { app.lockedName != nil && app.isTouchIDOn && app.isTouchIDUsable }

    /// Whether Settings can offer it: only for a lock that is on and open.
    public var canTurnOnTouchID: Bool { app.lock != nil && !app.isTouchIDOn && app.isTouchIDUsable }

    /// Why Touch ID has turned itself off.
    public var touchIDNotice: String? { app.touchIDNotice?.message }

    /// Finds out whether Touch ID can be used now. Call it when that may have changed.
    public func refreshTouchID() { app.refreshTouchID() }

    // MARK: Who is signed in

    /// What became of reading who is signed in.
    enum Restored: Equatable, Sendable {
        case done
        case failed(AccountFailure)
        /// The account, the lock or the vault has changed meanwhile, so the answer didn't count.
        case superseded
    }

    /// What an answer from the Keychain is about. It counts only while this is the same.
    private struct Basis: Equatable {
        let sessionChanges: Int
        let vaultChanges: Int
    }

    private struct Restoration {
        let basis: Basis
        /// The key of the lock, if it is on. The user can lock the notes before it is needed.
        let lockKey: WaitingSecret
        let task: Task<Restored, Never>
    }

    private var basis: Basis { Basis(sessionChanges: sessionChanges, vaultChanges: app.changeCount) }

    /// Opens the notes, or shows why they can't be opened. `startRestoring` comes after it.
    func openNotes() async { await app.openInBackground() }

    /// Reads who is signed in, without holding up the app. Call it at launch, and after the notes
    /// have been unlocked. What changes the account from then on waits for this, except locking
    /// the notes, after which the answer no longer counts.
    @discardableResult
    func startRestoring() -> Task<Restored, Never> {
        // Nothing may use the account now, and most likely nothing can read it either.
        guard app.lockedName == nil else { return Task { .superseded } }
        let basis = basis
        if let restoration, restoration.basis == basis { return restoration.task }
        let store = store, opener = app.opener, keychain = app.keychain, hasNotes = app.notes != nil
        let isLockOn = app.lock != nil, lockKey = WaitingSecret(app.lock?.key)
        let task = Task {
            guard self.basis == basis else { return Restored.superseded }
            let result = await keychain.read {
                Self.load(from: store, in: keychain, isLockOn: isLockOn) {
                    // Without open notes, the stored key may be a wrong one.
                    isLockOn ? lockKey.value : hasNotes ? try? opener.currentKey() : nil
                }
            }
            if restoration?.basis == basis { restoration = nil }
            guard self.basis == basis else { return .superseded }
            switch result {
            case .success(let saved):
                session = saved
                return .done
            case .failure(let failure):
                return .failed(failure)
            }
        }
        restoration = Restoration(basis: basis, lockKey: lockKey, task: task)
        return task
    }

    /// Does what `startRestoring` does, and waits for it.
    func restore() async throws(AccountFailure) {
        if case .failed(let failure) = await startRestoring().value { throw failure }
    }

    /// Runs in the Keychain queue. Also finishes a change of the lock that was interrupted. If
    /// that fails, the next launch tries again.
    private nonisolated static func load(
        from store: any AccountStore, in keychain: KeychainQueue, isLockOn: Bool, vaultKey: () -> Data?
    ) -> Result<AccountSession?, AccountFailure> {
        do {
            switch try store.load() {
            case nil:
                return .success(nil)
            case .open(let saved)?:
                if isLockOn, let key = vaultKey() {
                    try? keychain.write { try store.save(form(of: saved, lockKey: key)) }
                }
                return .success(saved)
            case .sealed(let sealed)?:
                // If this isn't the key, the user has to sign in again.
                let saved = vaultKey().flatMap { SavedAccount.open(sealed, vaultKey: $0) }
                if !isLockOn, let saved { try? keychain.write { try store.save(.open(saved)) } }
                return .success(saved)
            }
        } catch {
            return .failure(.keychain(error.localizedDescription))
        }
    }

    /// Waits until it is known who is signed in, if that is being read.
    private func waitForRestoring() async {
        if let restoration { _ = await restoration.task.value }
    }

    // MARK: Signing up

    /// Checks that the name and address are free, and sets `recoveryKey`. Nothing exists
    /// on the server yet.
    public func startSignUp(name: String, address: String, password: String) async throws(AccountFailure) {
        try await run {
            cancelSignUp()
            let vaultKey = try await cancellable { try await app.vaultKey() } undo: { _ in }
            let signUp = try await cancellable {
                try await client.prepareSignUp(name: name, address: address, password: password, vaultKey: vaultKey)
            } undo: {
                $0.cancel()
            }
            do {
                recoveryKey = try signUp.recoveryKey()
                // Now, because the password is known only here.
                signUpLock = try await lock(for: vaultKey, password: password, name: name)
            } catch {
                signUp.cancel()
                recoveryKey = nil
                throw error
            }
            self.signUp = signUp
        }
    }

    /// Creates the account and signs in. The notes stay as they are.
    ///
    /// While `recoveryKey` is still set after an error, this can be called again. After
    /// `.account(.Unconfirmed)` the account may exist, and trying again finds out.
    public func finishSignUp() async throws(AccountFailure) {
        try await run {
            guard let signUp else { throw AccountError.SignUpOver }
            do {
                let session = try await signUp.finish()
                let lock = signUpLock
                cancelSignUp()
                try await keep(session, lock: lock)
            } catch AccountError.TakenMeanwhile {
                cancelSignUp()
                throw AccountError.TakenMeanwhile
            }
        }
    }

    /// Forgets the recovery key and the password. Creates nothing.
    public func cancelSignUp() {
        signUp?.cancel()
        signUp = nil
        signUpLock = nil
        recoveryKey = nil
    }

    // MARK: Signing in and out

    /// Signs in and moves the notes on this Mac to the account's key.
    public func signIn(name: String, address: String, password: String) async throws(AccountFailure) {
        try await run {
            let signedIn = try await cancellable {
                try await client.signIn(name: name, address: address, password: password)
            } undo: {
                end($0.session)
            }
            try await askOrEnter(signedIn, password: password)
        }
    }

    /// Sets a new password with the 24 words, and signs in.
    public func resetPassword(
        name: String, address: String, recoveryKey: String, newPassword: String
    ) async throws(AccountFailure) {
        try await run {
            let signedIn = try await client.resetPassword(
                name: name, address: address, recoveryKey: recoveryKey, newPassword: newPassword
            )
            try await askOrEnter(signedIn, password: newPassword)
        }
    }

    /// Goes on signing in after `.otherAccount`, and moves the notes to that account.
    public func joinNotes() async throws(AccountFailure) {
        try await run {
            guard let (signedIn, lock) = waiting else { throw AccountError.SessionEnded }
            waiting = nil
            try await enter(signedIn, lock: lock)
        }
    }

    /// Stops signing in after `.otherAccount`. The notes stay as they are.
    public func cancelSignIn() {
        if let waiting { end(waiting.signedIn.session) }
        waiting = nil
    }

    private func askOrEnter(_ signedIn: SignedIn, password: String) async throws {
        cancelSignIn()
        // It may have started only now, and the session that is there has to go first.
        await waitForRestoring()
        let lock: LockedKey?
        do {
            lock = try await self.lock(for: signedIn.vaultKey, password: password, name: signedIn.session.name)
        } catch {
            end(signedIn.session)
            throw error
        }
        if let last = defaults.string(forKey: Self.lastAccountKey), last != signedIn.session.accountId, hasNotes {
            waiting = (signedIn, lock)
            throw AccountFailure.otherAccount
        }
        try await enter(signedIn, lock: lock)
    }

    /// The notes move first and the session is kept last, so whoever is signed in always
    /// has the notes under the account's key.
    private func enter(_ signedIn: SignedIn, lock: LockedKey?) async throws {
        // It holds the key that the notes may be about to leave.
        cancelSignUp()
        if let session, session.accountId != signedIn.session.accountId {
            // The notes are about to get another key than this account's, so they must not
            // sync with it any more, also not after a crash.
            do {
                // The notes can't move with this, so don't sign out for nothing.
                if app.notes?.save() == false { throw AccountFailure.unsavedNote }
                try await deleteSaved()
            } catch {
                end(signedIn.session)
                throw error
            }
            end(session)
            self.session = nil
        }
        let uncheckedReason: String?
        do {
            uncheckedReason = try await app.useVaultKey(signedIn.vaultKey, lock: lock)
        } catch {
            end(signedIn.session)
            throw error
        }
        try await keep(signedIn.session)
        if let uncheckedReason { throw AccountFailure.lockNotChecked(.password, uncheckedReason) }
    }

    /// Changes the password. Signs out the user's other Macs.
    public func changePassword(current: String, new: String) async throws(AccountFailure) {
        try await run {
            guard let session else { throw AccountError.SessionEnded }
            do {
                // Made first, so that little can go wrong once the password has changed.
                let lock = try await lock(for: app.lock?.key, password: new, name: session.name)
                try await keep(client.changePassword(session: session, current: current, new: new), lock: lock)
            } catch AccountError.SessionEnded {
                // It is of no use any more. If the store can't delete it, the next
                // launch gets here again.
                self.session = nil
                try? await deleteSaved()
                throw AccountError.SessionEnded
            }
        }
    }

    private func deleteSaved() async throws(AccountFailure) {
        let store = store
        try await app.keychain.change {
            Result { try store.delete() }.mapError { AccountFailure.keychain($0.localizedDescription) }
        }.get()
    }

    /// Signs out on this Mac, also without a connection, and turns off the local lock. The
    /// notes and their key stay. Only for the user: the lock stays on when the server ends a
    /// session.
    ///
    /// The lock goes before the session. If the app quits in between, the notes open without
    /// a password, the user is still signed in, and signing out again finishes it. The other
    /// way round, only the password could finish it, on a Mac that no longer has the account.
    /// Turning off letters comes before both, in `AccountFlow`: it needs the session, and may
    /// fail without a connection.
    public func signOut() async throws(AccountFailure) {
        try await run {
            // That takes open notes.
            if let name = app.lockedName { throw AccountFailure.lockStillOn(VaultOpenError.locked(name: name).message) }
            let store = store
            let uncheckedReason = try await app.changeLock { opener, lock -> (lock: LockedKey?, result: Result<String?, AccountFailure>) in
                var uncheckedReason: String?
                if let lock {
                    do throws(VaultOpenError) {
                        uncheckedReason = try opener.removeLock(lock)
                    } catch {
                        return (lock, .failure(.lockStillOn(error.message)))
                    }
                }
                do {
                    try store.delete()
                } catch {
                    // If the app quits now, `startRestoring` still opens the sealed session.
                    let reason = error.localizedDescription
                    return (nil, .failure(lock == nil ? .keychain(reason) : .onlyLockTurnedOff(reason)))
                }
                return (nil, .success(uncheckedReason))
            }.get()
            if let session { end(session) }
            session = nil
            if let uncheckedReason { throw AccountFailure.lockNotChecked(.off, uncheckedReason) }
        }
    }

    /// Tells the server that a session is over, without waiting for it. Only the token
    /// could use the session, and it's gone, so it's fine if this fails.
    private func end(_ session: AccountSession) {
        Task { [client] in try? await client.signOut(session: session) }
    }

    /// `lock` is the local lock with the account's new password, if that has just been set.
    private func keep(_ session: AccountSession, lock newLock: LockedKey? = nil) async throws(AccountFailure) {
        self.session = session
        defaults.set(session.accountId, forKey: Self.lastAccountKey)
        let store = store
        let failure = await app.changeLock { opener, oldLock -> (lock: LockedKey?, result: AccountFailure?) in
            var lock = oldLock
            var failure: AccountFailure?
            // The lock goes first. After a crash in between, the user signs in again with the new
            // password, which is better than to have to unlock with the old one.
            if let newLock, oldLock != nil {
                do throws(VaultOpenError) {
                    let uncheckedReason = try opener.setLock(newLock, replacing: oldLock)
                    lock = newLock
                    if let uncheckedReason { failure = .lockNotChecked(.password, uncheckedReason) }
                } catch {
                    failure = .lockNotChanged(error.message)
                }
            }
            do {
                try store.save(Self.form(of: session, lockKey: lock?.key))
            } catch {
                failure = .sessionNotSaved(error.localizedDescription)
            }
            return (lock, failure)
        }
        if let failure { throw failure }
    }

    /// How to store the session: sealed while the local lock is on.
    private nonisolated static func form(of session: AccountSession, lockKey: Data?) throws -> StoredAccount {
        guard let lockKey else { return .open(session) }
        return try SavedAccount.seal(session, vaultKey: lockKey)
    }

    // MARK: The local lock

    /// Makes Rolltop ask for the account's password when it opens. Asks the server whether
    /// the password is right, and whether the recovery key could replace it later: both have
    /// to lead to the key that the notes here have.
    public func turnOnLock(password: String) async throws(AccountFailure) {
        try await run {
            guard let session else { throw AccountError.SessionEnded }
            let key = try await app.vaultKey()
            guard try await client.checkPassword(session: session, password: password) == key else {
                throw AccountFailure.otherKey
            }
            let lock = try await app.makeLock(for: key, password: password, name: session.name)
            let store = store
            let uncheckedReason = try await app.changeLock { opener, oldLock -> (lock: LockedKey?, result: Result<String?, AccountFailure>) in
                // First, so that the token is never readable while the lock is on. If the app
                // quits after this, `startRestoring` still opens it.
                do {
                    try store.save(SavedAccount.seal(session, vaultKey: key))
                } catch {
                    return (oldLock, .failure(.keychain(error.localizedDescription)))
                }
                do throws(VaultOpenError) {
                    return (lock, .success(try opener.setLock(lock, replacing: oldLock)))
                } catch {
                    // The lock is still off.
                    try? store.save(.open(session))
                    return (oldLock, .failure(.vault(error)))
                }
            }.get()
            if let uncheckedReason { throw AccountFailure.lockNotChecked(.on, uncheckedReason) }
        }
    }

    /// Needs no connection.
    public func turnOffLock(password: String) async throws(AccountFailure) {
        try await run {
            try await app.checkLock(password: password)
            if let name = app.lockedName { throw VaultOpenError.locked(name: name) }
            let store = store, session = session
            let uncheckedReason = try await app.changeLock { opener, lock -> (lock: LockedKey?, result: Result<String?, VaultOpenError>) in
                var uncheckedReason: String?
                if let lock {
                    do throws(VaultOpenError) {
                        uncheckedReason = try opener.removeLock(lock)
                    } catch {
                        return (lock, .failure(error))
                    }
                }
                // If this fails, `startRestoring` tries again.
                if let session { try? store.save(.open(session)) }
                return (nil, .success(uncheckedReason))
            }.get()
            if let uncheckedReason { throw AccountFailure.lockNotChecked(.off, uncheckedReason) }
        }
    }

    /// Opens locked notes. `startRestoring` comes after it. Needs no connection.
    func unlock(password: String) async throws(AccountFailure) {
        try await run {
            // The user has gone on without it.
            app.cancelTouchID()
            try await app.unlock(password: password)
        }
    }

    /// Shows the Touch ID prompt and then does what `unlock` does. While the prompt is open,
    /// everything else still works, and makes this throw `.touchID(.superseded)`.
    func unlockWithTouchID() async throws(AccountFailure) {
        guard !isWorking else { throw .busy }
        let key: LockedKey
        do {
            key = try await app.askForTouchID()
        } catch {
            throw .touchID(error)
        }
        try await run { try await app.unlock(with: key) }
    }

    /// Lets Touch ID open the lock too. Takes the lock's password, but no connection.
    public func turnOnTouchID(password: String) async throws(AccountFailure) {
        try await run { try await app.turnOnTouchID(password: password) }
    }

    public func turnOffTouchID() async throws(TouchIDFailure) { try await app.turnOffTouchID() }

    /// Saves the open note and locks the notes now. Nothing syncs until they are unlocked,
    /// because that takes the session. Never waits for the Keychain: if it is still being asked
    /// who is signed in, the answer no longer counts.
    public func lockNow() throws(AccountFailure) {
        guard !isWorking else { throw .busy }
        guard app.closeAndLock() else { throw .unsavedNote }
        restoration?.lockKey.forget()
        restoration = nil
        cancelSignUp()
        cancelSignIn()
        client.forgetMasterKey()
        session = nil
    }

    /// The local lock with another password, or nil if the lock is off.
    private func lock(for key: Data?, password: String, name: String) async throws(VaultOpenError) -> LockedKey? {
        guard app.isLockOn, let key else { return nil }
        return try await app.makeLock(for: key, password: password, name: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Runs `work`, which creates or changes nothing that `undo` can't take back if the
    /// task has been cancelled meanwhile.
    private func cancellable<T>(_ work: () async throws -> T, undo: (T) -> Void) async throws -> T {
        canCancel = true
        defer { canCancel = false }
        let result = try await work()
        guard !Task.isCancelled else {
            undo(result)
            throw AccountFailure.cancelled
        }
        return result
    }

    private func run(_ work: () async throws -> Void) async throws(AccountFailure) {
        guard !isWorking else { throw .busy }
        if restoration != nil {
            // Until then nothing has begun, so the user can still lock the notes.
            let lockCount = app.lockCount
            canCancel = true
            await waitForRestoring()
            canCancel = false
            guard !Task.isCancelled, app.lockCount == lockCount else { throw .cancelled }
            guard !isWorking else { throw .busy }
        }
        isWorking = true
        onChange()
        defer {
            isWorking = false
            onChange()
        }
        do {
            try await work()
        } catch let failure as AccountFailure {
            throw failure
        } catch let error as VaultOpenError {
            throw .vault(error)
        } catch let error as AccountError {
            throw .account(error)
        } catch {
            throw .account(.UnexpectedAnswer)
        }
    }
}
