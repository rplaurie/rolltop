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
    /// Everything that uses the Keychain goes through this, also the account.
    public let keychain = KeychainQueue()
    private var isChangingKey = false
    @ObservationIgnored private var isChangingLock = false
    /// The notes of the other windows, by the window. Like `notes`, they belong to the open vault.
    public private(set) var otherWindows: [UUID: NotesModel] = [:]
    /// The vault that `notes` shows, for syncing.
    @ObservationIgnored private(set) var vault: Vault? {
        didSet { changeCount += 1 }
    }
    /// Only the key that actually opened the notes. Cleared whenever they close.
    @ObservationIgnored private(set) var openKey: Data?
    /// Set while the vault is open and the local lock is on.
    private(set) var lock: LockedKey? {
        didSet { changeCount += 1 }
    }
    /// Goes up whenever there may be another vault or lock. What was asked for before that no
    /// longer counts.
    @ObservationIgnored private(set) var changeCount = 0
    /// Goes up each time the user locks the notes. Windows that show something then close.
    public private(set) var lockCount = 0
    /// The letters that are being written, by window, with nil for the first one. They stay while the
    /// notes move to another key.
    @ObservationIgnored private var letters: [NotesModel.ID?: LetterLink] = [:]
    /// Called when the user has locked the notes. `AccountEvents` sets this and the next two.
    @ObservationIgnored var onLock: () -> Void = {}
    /// Called when a window has closed, while its notes are still there.
    @ObservationIgnored var onWindowClose: (NotesModel) -> Void = { _ in }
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
        self.opener = opener.forLaunch()
        self.touchID = touchID
    }

    /// The user's own vault.
    public convenience init() {
        let opener = VaultOpener.standard
        self.init(opener: opener, touchID: .beside(opener.vaultURL))
    }

    /// The notes in the first window, once the vault is open.
    public var notes: NotesModel? {
        if case .ready(let notes) = state { return notes }
        return nil
    }

    // MARK: Windows

    /// The notes in the window that the user is in, or was in before Settings for example. Menu
    /// commands are about these.
    public var frontNotes: NotesModel? {
        guard let notes else { return nil }
        return notes.store.front.flatMap { otherWindows[$0] } ?? notes
    }

    /// The notes of another window than the first. Nil while the vault is closed.
    public func notes(inWindow id: UUID) -> NotesModel? { notes == nil ? nil : otherWindows[id] }

    /// Makes the notes for another window, with `note` open. Returns the window's id. Nil if a window
    /// shows the note already, which comes to the front, or if it can't be read, which `window` then says.
    public func addWindow(showing note: UUID, from window: NotesModel) -> UUID? {
        guard notes?.store === window.store, let new = NotesModel(showing: note, beside: window) else { return nil }
        otherWindows[new.id] = new
        return new.id
    }

    /// The same for a letter of the Inbox or Sent.
    public func addWindow(showingLetter letter: UUID, from window: NotesModel) -> UUID? {
        guard notes?.store === window.store, let box = window.mailbox.shown,
              let new = NotesModel(showingLetter: letter, in: box, beside: window)
        else { return nil }
        otherWindows[new.id] = new
        return new.id
    }

    /// Makes the notes for a window in which the user writes a letter, and which closes with it.
    func addWindow(forLetterFrom window: NotesModel) -> NotesModel? {
        guard notes?.store === window.store else { return nil }
        let new = NotesModel(forLetterBeside: window)
        otherWindows[new.id] = new
        return new
    }

    /// Tells a window that the user is writing a letter in it, or with nil that they no longer are.
    func setLetter(_ letter: LetterLink?, inWindow id: NotesModel.ID?) {
        letters[id] = letter
        if let window = id == nil ? notes : id.flatMap(notes(inWindow:)) { window.setLetter(letter) }
    }

    /// Call this when a window has closed. The first one keeps its notes.
    public func windowDidClose(_ window: NotesModel) {
        onWindowClose(window)
        window.windowDidClose()
        if otherWindows[window.id] != nil { otherWindows[window.id] = nil }
    }

    /// The notes of all windows, the first window's first.
    public var allWindows: [NotesModel] { notes?.store.windows ?? [] }

    /// Saves the open notes of all windows. Returns the window whose note can't be saved.
    @discardableResult
    public func save() -> NotesModel? {
        // All of them, also after one that failed.
        allWindows.filter { !$0.save() }.first
    }

    /// What a window shows, to open it again.
    private struct OpenWindow {
        let id: NotesModel.ID
        let note: UUID?
        let letter: (id: UUID, box: MailboxModel.Box)?
        let closesWithLetter: Bool

        @MainActor
        init(_ window: NotesModel) {
            (id, note, closesWithLetter) = (window.id, window.openNoteID, window.closesWithLetter)
            letter = window.mailbox.openLetter.flatMap { open in window.mailbox.shown.map { (open.row.id, $0) } }
        }
    }

    /// Opens the notes of the other windows again, after the vault has. A window whose note or letter is
    /// gone closes, unless the user is writing a letter in it.
    private func reopen(_ windows: [OpenWindow]) {
        otherWindows = [:]
        guard let notes else { return }
        for window in windows {
            var new: NotesModel?
            if let note = window.note, notes.title(of: note) != nil {
                new = NotesModel(showing: note, beside: notes, id: window.id)
            } else if let letter = window.letter {
                new = NotesModel(showingLetter: letter.id, in: letter.box, beside: notes, id: window.id)
            }
            if new == nil, letters[window.id] != nil {
                new = NotesModel(forLetterBeside: notes, id: window.id, closesWithLetter: window.closesWithLetter)
            }
            new?.setLetter(letters[window.id])
            otherWindows[window.id] = new
        }
    }

    /// Whose password opens the notes. Nil unless they are locked now.
    public var lockedName: String? {
        if case .locked(let name) = state { return name }
        return nil
    }

    /// Whether the local lock is turned on, open or not.
    public var isLockOn: Bool { lock != nil || lockedName != nil }

    /// Opens the vault, or shows that it is locked. Holds up this thread, so it is only for
    /// tests. The app uses `openInBackground`.
    func open() {
        guard notes == nil, !isChangingKey else { return }
        do {
            try show(opener.openVault())
        } catch {
            show(error)
        }
    }

    /// Opens the vault, or shows that it is locked. Call it again to retry after a failure.
    /// Doesn't hold up the app, which a big vault or a question from the Keychain would.
    public func openInBackground() async {
        guard notes == nil, !isChangingKey else { return }
        // Shows the failure, too.
        _ = await openInQueue { opener throws(VaultOpenError) in try opener.openVault() }
    }

    /// Opens the vault in the Keychain queue and shows the result. Returns why it didn't open.
    private func openInQueue(
        _ open: @escaping @Sendable (VaultOpener) throws(VaultOpenError) -> OpenedVault
    ) async -> VaultOpenError? {
        isChangingKey = true
        let opener = opener
        let result = await keychain.read { Result { () throws(VaultOpenError) in try open(opener) } }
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
        openKey = opened.key
        vault = opened.vault
        lock = opened.lock
        let notes = NotesModel(vault: contents(opened.vault))
        notes.setLetter(letters[nil])
        state = .ready(notes)
        lockedKey = nil
        lockMayHaveChanged()
        onOpen()
    }

    private func show(_ error: VaultOpenError) {
        lock = nil
        switch error {
        case .locked(let name), .wrongPassword(let name): state = .locked(name: name)
        default:
            opener.forgetKeys()
            state = .failed(error)
        }
        // A wrong password changes nothing.
        if case .wrongPassword = error { return }
        lockedKey = nil
        lockMayHaveChanged()
    }

    /// The key of the notes on this Mac, for a new account.
    func vaultKey() throws(AccountFailure) -> Data {
        if case .failed(let error) = state { throw .vault(error) }
        if let lockedName { throw .vault(.locked(name: lockedName)) }
        guard let openKey else { throw .vault(.missingKey) }
        return openKey
    }

    /// Moves the notes on this Mac to an account's vault key. The notes close while that
    /// happens and then open again, also if it fails.
    ///
    /// With the local lock on, `newLock` holds the key under the account's password. That
    /// password opens the notes from then on, also if the key is the same as before. If the
    /// notes are locked now, this opens them if the key is theirs. Returns what
    /// `VaultOpener.setLock` does.
    ///
    /// A sync that is still running can't get in the way: it only has the `Vault` that is
    /// closed here, and stops when it next needs it.
    func useVaultKey(_ key: Data, lock newLock: LockedKey? = nil) async throws(AccountFailure) -> String? {
        guard !isChangingKey else { throw .busy }
        cancelTouchID()
        isChangingKey = true
        defer { isChangingKey = false }
        if let notes {
            if openKey == key {
                guard lock != nil, let newLock else { return nil }
                do {
                    return try await setLock(newLock)
                } catch {
                    throw .vault(error)
                }
            }
            guard notes.closeVault() else { throw .unsavedNote }
        }
        let openNote = notes?.openNoteID
        let windows = allWindows.filter { !$0.isFirst }.map(OpenWindow.init)
        let oldLock = lock
        // The lock screen stays until the notes open.
        if lockedName == nil { state = .opening }
        openKey = nil
        vault = nil
        let opener = opener
        let (change, opening) = await keychain.change {
            (
                Result { () throws(VaultOpenError) in try opener.changeKey(to: key, known: oldLock, lock: newLock) },
                Result { () throws(VaultOpenError) in try opener.openVault(known: [oldLock, newLock].compactMap { $0 }) }
            )
        }
        var failure: VaultOpenError?
        if case .failure(let error) = change { failure = error }
        switch opening {
        case .success(let opened):
            // The notes may have moved although the last steps failed. This has finished them.
            if opened.key == key, opened.lock == newLock { failure = nil }
            show(opened)
        case .failure(let error):
            show(error)
        }
        if let openNote { notes?.openNote(openNote) }
        reopen(windows)
        if let failure { throw .vault(failure) }
        if case .failed(let error) = state { throw .vault(error) }
        return nil
    }

    // MARK: The local lock

    /// Opens locked notes. Needs no connection.
    func unlock(password: String) async throws(VaultOpenError) {
        guard lockedName != nil, !isChangingKey else { return }
        let failure = await openInQueue { opener throws(VaultOpenError) in try opener.openVault(password: password) }
        if let failure { throw failure }
    }

    /// Saves the open note, closes the vault and forgets its key. Returns false, with the
    /// notes still open, if the note can't be saved.
    func closeAndLock() -> Bool {
        guard let lock, let notes, !isChangingKey, !isChangingLock, notes.closeVault() else { return false }
        openKey = nil
        vault = nil
        self.lock = nil
        otherWindows = [:]
        state = .locked(name: lock.name)
        lockCount += 1
        lockedKey = lock.stored
        cancelTouchID()
        lockMayHaveChanged()
        onLock()
        return true
    }

    /// Locks the key with a password, for `changeLock` or `useVaultKey`. Changes nothing yet.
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

    /// Changes the lock in the Keychain queue. `change` gets the lock that is on, and returns
    /// the one that is on afterwards. It can also save the session, before or after that, so that
    /// nothing comes in between. The notes stay open.
    func changeLock<T: Sendable>(
        _ change: @escaping @Sendable (VaultOpener, LockedKey?) -> (lock: LockedKey?, result: T)
    ) async -> T {
        let opener = opener, old = lock
        isChangingLock = true
        let (new, result) = await keychain.change { change(opener, old) }
        isChangingLock = false
        if new != old {
            lock = new
            lockMayHaveChanged()
        }
        return result
    }

    /// Changes the password of the lock. Returns what `VaultOpener.setLock` does.
    func setLock(_ lock: LockedKey) async throws(VaultOpenError) -> String? {
        try await changeLock { opener, old -> (lock: LockedKey?, result: Result<String?, VaultOpenError>) in
            let result = Result { () throws(VaultOpenError) in try opener.setLock(lock, replacing: old) }
            if case .failure = result { return (old, result) }
            return (lock, result)
        }.get()
    }

    /// Throws if the lock is on and this isn't its password.
    func checkLock(password: String) async throws(VaultOpenError) {
        guard let lock else { return }
        let opener = opener
        guard await Task.detached(operation: { opener.opens(lock, password: password) }).value else {
            throw .wrongPassword(name: lock.name)
        }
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
            let known = currentLock, opener = opener, keychain = keychain
            let check = await Task.detached {
                await touchID.check { if let known { known } else { await keychain.read { try? opener.currentKey() } } }
            }.value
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
        do {
            try await checkLock(password: password)
        } catch {
            throw .vault(error)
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
        let result = await keychain.read { Result { () throws(VaultOpenError) in try opener.openVault(known: [key]) } }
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
