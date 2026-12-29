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
    /// Called when the vault has opened, also if it was open before.
    @ObservationIgnored var onOpen: () -> Void = {}
    /// What the notes and letters are read from. Tests put made-up letters in between.
    @ObservationIgnored var contents: (Vault) -> any VaultProtocol = { $0 }

    public init(opener: VaultOpener = .standard) {
        self.opener = opener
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
        state = .ready(NotesModel(vault: contents(opened.vault)))
        onOpen()
    }

    private func show(_ error: VaultOpenError) {
        lock = nil
        switch error {
        case .locked(let name), .wrongPassword(let name): state = .locked(name: name)
        default: state = .failed(error)
        }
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
        return uncheckedReason
    }
}
