import Foundation
import Observation
import RolltopCore

/// Opens the vault and holds the notes, or the reason there are none to show.
@MainActor
@Observable
public final class AppModel {
    public enum State {
        case opening
        case ready(NotesModel)
        case failed(VaultOpenError)
        /// The local lock is on, and takes the password of this user.
        case locked(name: String)
    }

    public private(set) var state: State = .opening
    public let opener: VaultOpener
    private var isChangingKey = false
    /// The vault that `notes` shows, for syncing.
    @ObservationIgnored private(set) var vault: Vault?
    /// Set while the vault is open and the local lock is on.
    private(set) var lock: LockedKey?
    /// Goes up each time the user locks the notes. Windows that show something then close.
    public private(set) var lockCount = 0
    /// The `NotesModel.leaveLetter` of the notes, also of those that open after a move to
    /// another key: the letter stays meanwhile.
    @ObservationIgnored var leaveLetter: (() -> Bool)? {
        didSet { notes?.leaveLetter = leaveLetter }
    }
    /// The same for `NotesModel.takeInDraft`.
    @ObservationIgnored var takeInDraft: () -> Void = {} {
        didSet { notes?.takeInDraft = takeInDraft }
    }
    /// Called when the user has locked the notes.
    @ObservationIgnored var onLock: () -> Void = {}
    /// Called when the vault has opened, also if it was open before.
    @ObservationIgnored var onOpen: () -> Void = {}
    /// What the notes and letters are read from. Tests put made-up letters in between.
    @ObservationIgnored var contents: (Vault) -> any VaultProtocol = { $0 }

    @ObservationIgnored private let touchID: TouchIDUnlock?
    /// Whether Touch ID opens the local lock. It may not be usable right now.
    public private(set) var isTouchIDOn = false
    /// Whether this Mac has Touch ID and it can be used right now.
    public private(set) var isTouchIDUsable = false
    /// Why Touch ID has turned itself off, until it is on again.
    public private(set) var touchIDNotice: TouchIDFailure?
    /// How often in a row a fingerprint was accepted but didn't open the notes.
    @ObservationIgnored private var touchIDFailures = 0
    /// Goes up when an answer to an open Touch ID prompt no longer counts.
    @ObservationIgnored private var touchIDAttempt = 0
    /// The lock that Touch ID is on for, as it is stored.
    @ObservationIgnored private var touchIDLock: Data?
    /// The locked key as it is stored, while the notes are locked. Nil until it has been read.
    /// Keeping it saves the user another question from the Keychain.
    @ObservationIgnored private var lockedKey: Data?
    /// What `inTouchIDOrder` began last.
    @ObservationIgnored private var touchIDWork: Task<Void, Never>?

    /// Without `touchID`, nothing offers it.
    public init(opener: VaultOpener, touchID: TouchIDUnlock? = nil) {
        self.opener = opener
        self.touchID = touchID
    }

    /// The user's own vault.
    public convenience init() {
        let opener = VaultOpener.standard
        self.init(opener: opener, touchID: .beside(opener.vaultURL))
    }

    /// The notes, once the vault is open.
    public var notes: NotesModel? {
        if case .ready(let notes) = state { return notes }
        return nil
    }

    /// Whose password opens the notes. Nil unless they are locked now.
    public var lockedName: String? {
        if case .locked(let name) = state { return name }
        return nil
    }

    /// Whether the local lock is turned on, open or not.
    public var isLockOn: Bool { lock != nil || lockedName != nil }

    /// Opens the vault, or shows that it is locked. Call it again to retry after a failure.
    public func open() {
        guard notes == nil, !isChangingKey else { return }
        do {
            try show(opener.openVault())
        } catch {
            show(error)
        }
    }

    /// Does the same as `open` without holding up the app, which a big vault or a question
    /// from the Keychain would.
    public func openInBackground() async {
        guard notes == nil, !isChangingKey else { return }
        // Shows the failure, too.
        _ = await openDetached { opener throws(VaultOpenError) in try opener.openVault() }
    }

    /// Opens the vault on another thread and shows the result. Returns why it didn't open.
    private func openDetached(
        _ open: @escaping @Sendable (VaultOpener) throws(VaultOpenError) -> OpenedVault
    ) async -> VaultOpenError? {
        isChangingKey = true
        let opener = opener
        let result = await Task.detached { () -> Result<OpenedVault, VaultOpenError> in
            do throws(VaultOpenError) {
                return .success(try open(opener))
            } catch {
                return .failure(error)
            }
        }.value
        isChangingKey = false
        switch result {
        case .success(let opened):
            show(opened)
            return nil
        case .failure(let error):
            show(error)
            return error
        }
    }

    private func show(_ opened: OpenedVault) {
        vault = opened.vault
        lock = opened.lock
        let notes = NotesModel(vault: contents(opened.vault))
        notes.leaveLetter = leaveLetter
        notes.takeInDraft = takeInDraft
        state = .ready(notes)
        lockedKey = nil
        lockMayHaveChanged()
        onOpen()
    }

    private func show(_ error: VaultOpenError) {
        lock = nil
        switch error {
        case .locked(let name), .wrongPassword(let name): state = .locked(name: name)
        default: state = .failed(error)
        }
        // A wrong password changes nothing.
        if case .wrongPassword = error { return }
        lockedKey = nil
        lockMayHaveChanged()
    }

    /// The key of the notes on this Mac, for a new account.
    func vaultKey() throws(AccountFailure) -> Data {
        do {
            // Without open notes, the stored key may be a wrong one.
            if case .failed(let error) = state { throw error }
            if let lockedName { throw VaultOpenError.locked(name: lockedName) }
            if let lock { return lock.key }
            guard notes != nil, let key = try opener.currentKey() else { throw VaultOpenError.missingKey }
            return key
        } catch let error as VaultOpenError {
            throw .vault(error)
        } catch {
            throw .vault(.storage(error.localizedDescription))
        }
    }

    /// Moves the notes on this Mac to an account's vault key. The notes close while that
    /// happens and then open again, also if it fails.
    ///
    /// With the local lock on, `newLock` holds the key under the account's password. That
    /// password opens the notes from then on, also if the key is the same as before. If the
    /// notes are locked now, this opens them if the key is theirs. Returns what `setLock` does.
    ///
    /// A sync that is still running can't get in the way: it only has the `Vault` that is
    /// closed here, and stops when it next needs it.
    func useVaultKey(_ key: Data, lock newLock: LockedKey? = nil) async throws(AccountFailure) -> String? {
        guard !isChangingKey else { throw .busy }
        cancelTouchID()
        if let notes {
            if (try? vaultKey()) == key {
                do {
                    if lock != nil, let newLock { return try setLock(newLock) }
                    return nil
                } catch {
                    throw .vault(error)
                }
            }
            guard notes.closeVault() else { throw .unsavedNote }
        }
        let openNote = notes?.openNoteID
        let oldLock = lock
        // The lock screen stays until the notes open.
        if lockedName == nil { state = .opening }
        vault = nil
        isChangingKey = true
        let opener = opener
        var failure = await Task.detached { () -> VaultOpenError? in
            do throws(VaultOpenError) {
                try opener.changeKey(to: key, known: oldLock, lock: newLock)
                return nil
            } catch {
                return error
            }
        }.value
        isChangingKey = false
        do {
            let opened = try opener.openVault(known: [oldLock, newLock].compactMap { $0 })
            // The notes may have moved although the last steps failed. This has finished them.
            if opened.key == key, opened.lock == newLock { failure = nil }
            show(opened)
        } catch {
            show(error)
        }
        if let openNote { notes?.openNote(openNote) }
        if let failure { throw .vault(failure) }
        if case .failed(let error) = state { throw .vault(error) }
        return nil
    }

    // MARK: The local lock

    /// Opens locked notes. Needs no connection.
    func unlock(password: String) async throws(VaultOpenError) {
        guard lockedName != nil, !isChangingKey else { return }
        let failure = await openDetached { opener throws(VaultOpenError) in try opener.openVault(password: password) }
        if let failure { throw failure }
    }

    /// Saves the open note, closes the vault and forgets its key. Returns false, with the
    /// notes still open, if the note can't be saved.
    func closeAndLock() -> Bool {
        guard let lock, let notes, !isChangingKey, notes.closeVault() else { return false }
        vault = nil
        self.lock = nil
        state = .locked(name: lock.name)
        lockCount += 1
        lockedKey = lock.stored
        cancelTouchID()
        lockMayHaveChanged()
        onLock()
        return true
    }

    /// Locks the key with a password, for `setLock` or `useVaultKey`. Changes nothing yet.
    func makeLock(for key: Data, password: String, name: String) async throws(VaultOpenError) -> LockedKey {
        let opener = opener
        let result = await Task.detached { () -> Result<LockedKey, VaultOpenError> in
            do throws(VaultOpenError) {
                return .success(try opener.makeLock(for: key, password: password, name: name))
            } catch {
                return .failure(error)
            }
        }.value
        return try result.get()
    }

    /// Turns the lock on, or changes its password. The notes stay open. Returns what
    /// `VaultOpener.setLock` does.
    func setLock(_ lock: LockedKey) throws(VaultOpenError) -> String? {
        let uncheckedReason = try opener.setLock(lock, replacing: self.lock)
        self.lock = lock
        lockMayHaveChanged()
        return uncheckedReason
    }

    /// Turns the lock off, if the password is right. The notes stay open. Returns what
    /// `VaultOpener.removeLock` does.
    func removeLock(password: String) async throws(VaultOpenError) -> String? {
        guard let lock else { return nil }
        let opener = opener
        guard await Task.detached(operation: { opener.opens(lock, password: password) }).value else {
            throw .wrongPassword(name: lock.name)
        }
        return try removeLock()
    }

    /// Turns the lock off without asking for the password. That takes open notes.
    func removeLock() throws(VaultOpenError) -> String? {
        if let lockedName { throw .locked(name: lockedName) }
        guard let lock else { return nil }
        let uncheckedReason = try opener.removeLock(lock)
        self.lock = nil
        lockMayHaveChanged()
        return uncheckedReason
    }

    // MARK: Touch ID

    /// Call this whenever the lock may be another one. Touch ID is then off at once, unless it
    /// is still the lock that it was on for.
    private func lockMayHaveChanged() {
        if isTouchIDOn, currentLock == nil || currentLock != touchIDLock { isTouchIDOn = false }
        refreshTouchID()
    }

    /// The locked key as it is stored. Nil without a lock, or if it isn't known yet.
    private var currentLock: Data? { lock?.stored ?? lockedKey }

    /// Finds out in the background whether Touch ID is on and can be used now. Shows no prompt.
    public func refreshTouchID() { _ = startTouchIDCheck() }

    /// Does what `refreshTouchID` does, and waits for it.
    @discardableResult
    func checkTouchID() async -> TouchIDCheck { await startTouchIDCheck().value }

    private func startTouchIDCheck() -> Task<TouchIDCheck, Never> {
        inTouchIDOrder { [self] in
            guard let touchID else { return TouchIDCheck() }
            guard isLockOn else {
                show(TouchIDCheck())
                // Unless the vault couldn't be opened: then it isn't known.
                if notes != nil {
                    if touchIDNotice != nil { touchIDNotice = nil }
                    await Task.detached { try? touchID.store.delete() }.value
                }
                return TouchIDCheck()
            }
            let known = currentLock, opener = opener
            let check = await Task.detached { touchID.check { known ?? (try? opener.currentKey()) } }.value
            // Otherwise the lock has changed meanwhile, and the next check is already waiting.
            guard isLockOn, currentLock == known else { return TouchIDCheck() }
            if lock == nil { lockedKey = check.lock }
            show(check)
            return check
        }
    }

    private func show(_ check: TouchIDCheck) {
        // Setting them to the same would redraw what reads them.
        touchIDLock = check.copy == nil ? nil : check.lock
        if isTouchIDOn != (check.copy != nil) { isTouchIDOn = check.copy != nil }
        if isTouchIDUsable != check.isUsable { isTouchIDUsable = check.isUsable }
        if check.haveFingerprintsChanged { touchIDNotice = .fingerprintsChanged }
    }

    /// Everything that uses the file goes through this, one after the other. A slow check can
    /// then never delete a newer file. Unlocking with the password doesn't wait for it.
    private func inTouchIDOrder<T: Sendable>(_ work: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let last = touchIDWork
        let task = Task {
            await last?.value
            return await work()
        }
        touchIDWork = Task { _ = await task.value }
        return task
    }

    /// Lets Touch ID open the lock too, if the password is right. Shows no prompt.
    func turnOnTouchID(password: String) async throws(AccountFailure) {
        guard let touchID, let lock else { throw .touchID(.unavailable) }
        let opener = opener
        guard await Task.detached(operation: { opener.opens(lock, password: password) }).value else {
            throw .vault(.wrongPassword(name: lock.name))
        }
        guard self.lock == lock else { throw .busy }
        let failure = await inTouchIDOrder { await Task.detached { touchID.turnOn(for: lock) }.value }.value
        let check = await checkTouchID()
        if let failure { throw .touchID(failure) }
        guard check.copy != nil else { throw .touchID(.notTurnedOn("Its file couldn’t be read back.")) }
        touchIDFailures = 0
        touchIDNotice = nil
    }

    /// Needs no password: this only takes away a way to open the lock.
    func turnOffTouchID() async throws(TouchIDFailure) {
        guard let touchID else { return }
        cancelTouchID()
        let failure = await inTouchIDOrder { await Task.detached { touchID.turnOff() }.value }.value
        await checkTouchID()
        if let failure { throw failure }
    }

    /// Shows the Touch ID prompt, and returns the key for `unlock(with:)`. The user can still
    /// type the password meanwhile. Then this throws `.superseded`.
    func askForTouchID() async throws(TouchIDFailure) -> LockedKey {
        cancelTouchID()
        let attempt = touchIDAttempt
        func isCurrent() -> Bool { attempt == touchIDAttempt && lockedName != nil && !isChangingKey }

        let check = await checkTouchID()
        guard isCurrent(), let lockedName, let touchID else { throw .superseded }
        guard let copy = check.copy, let stored = check.lock else { throw touchIDNotice ?? .unavailable }
        guard check.isUsable else { throw .unavailable }
        let result: Result<Data, FingerprintError>
        do {
            result = .success(try await touchID.open(copy))
        } catch {
            result = .failure(error)
        }
        guard isCurrent() else { throw .superseded }
        let error: FingerprintError
        switch result {
        case .success(let key): return LockedKey(name: lockedName, key: key, stored: stored)
        case .failure(let reason): error = reason
        }
        let haveChanged = await checkTouchID().haveFingerprintsChanged
        guard isCurrent() else { throw .superseded }
        if haveChanged { throw .fingerprintsChanged }
        switch error {
        case .cancelled: throw .cancelled
        case .notRecognized: throw .notRecognized
        case .lockedOut: throw .lockedOut
        case .unavailable: throw .unavailable
        // It may work the next time, so this never turns Touch ID off.
        case .refused: throw .didNotOpen
        case .damaged: throw await touchIDDidNotOpen()
        }
    }

    /// Opens locked notes with the key from Touch ID. If it is a wrong one, the password can
    /// still be right, so the lock screen stays.
    func unlock(with key: LockedKey) async throws(AccountFailure) {
        guard lockedName != nil, !isChangingKey else { return }
        isChangingKey = true
        let opener = opener
        let result = await Task.detached { () -> Result<OpenedVault, VaultOpenError> in
            do throws(VaultOpenError) {
                return .success(try opener.openVault(known: [key]))
            } catch {
                return .failure(error)
            }
        }.value
        isChangingKey = false
        switch result {
        case .success(let opened):
            touchIDFailures = 0
            show(opened)
        case .failure(.wrongKey), .failure(.locked), .failure(.wrongPassword):
            throw .touchID(await touchIDDidNotOpen())
        case .failure(let error):
            show(error)
            throw .vault(error)
        }
    }

    /// A fingerprint was accepted, but what came out is of no use. After the second time in a
    /// row, Touch ID is turned off.
    private func touchIDDidNotOpen() async -> TouchIDFailure {
        touchIDFailures += 1
        guard touchIDFailures > 1 else { return .didNotOpen }
        do {
            try await turnOffTouchID()
        } catch {
            return .didNotOpen
        }
        touchIDFailures = 0
        touchIDNotice = .turnedOff
        return .turnedOff
    }

    /// Closes an open Touch ID prompt. If its answer is already on the way, it opens nothing.
    /// Call it before the app quits, too.
    public func cancelTouchID() {
        touchIDAttempt += 1
        touchID?.enclave.cancel()
    }
}
