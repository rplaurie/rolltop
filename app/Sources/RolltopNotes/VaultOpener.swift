import Foundation
import RolltopCore

/// Why the vault didn't open. The vault file and the stored key are untouched.
public enum VaultOpenError: Error, Equatable {
    /// There is a vault, but no key for it.
    case missingKey
    /// The stored key doesn't open the vault.
    case wrongKey
    /// The key store failed, so it isn't known whether there is a key.
    case keyStore(String)
    /// The vault file or its folder can't be read or created.
    case storage(String)
    /// The local lock is on, and only this user's password opens the vault.
    case locked(name: String)
    /// The password doesn't open the vault. This user's does.
    case wrongPassword(name: String)

    /// Whether another key or password could still open the vault.
    fileprivate var isAboutTheKey: Bool {
        switch self {
        case .missingKey, .wrongKey, .locked, .wrongPassword: true
        case .keyStore, .storage: false
        }
    }

    public var title: String {
        switch self {
        case .missingKey: "The key to your notes is missing"
        case .wrongKey: "The key doesn’t open your notes"
        case .keyStore: "Rolltop can’t read its key from the Keychain"
        case .storage: "Rolltop can’t open your notes"
        case .locked: "Your notes are locked"
        case .wrongPassword: "Wrong password"
        }
    }

    public var message: String {
        switch self {
        case .missingKey:
            "Your notes are still on this Mac, but they are encrypted and their key isn’t in your Keychain. Restore the “Rolltop vault key” Keychain item, then try again."
        case .wrongKey:
            "Your notes are still on this Mac, but the “Rolltop vault key” in your Keychain is not the one they were encrypted with. Restore the original Keychain item, then try again."
        case .keyStore(let reason):
            "\(reason) Allow Rolltop to use the “Rolltop vault key” item, then try again."
        case .storage(let reason):
            "The vault file couldn’t be opened: \(reason)"
        case .locked(let name):
            "The notes on this Mac are locked with the password of “\(name)”. Unlock them first."
        case .wrongPassword:
            "That isn’t the password."
        }
    }
}

/// An open vault and how it was opened.
struct OpenedVault: Sendable {
    let vault: Vault
    let key: Data
    /// The key as it is stored, if the local lock is on.
    let lock: LockedKey?
}

/// Opens the vault file with the key from a key store. On first launch it makes
/// both.
///
/// Signing in can move the vault to the account's key. The key store and the vault
/// can't change in one step, so `changeKey` first saves the new key as the next one, then
/// changes the vault, then the current key, and last deletes the next key. If that is
/// interrupted anywhere, `open` finds a next key and puts things right. The documentation
/// of `change_key` in rolltop-vault goes through every case.
///
/// # The local lock
///
/// With the lock on, the store holds the key under the user's password instead of the plain
/// key. Turning it on, and changing its password, go the same way: the new form is saved as
/// the next one and read back, then it replaces the current one in place. So at every moment
/// one of the two opens the vault, with a password that the user knows:
///
/// | Interrupted | Current | Next | Opens with |
/// |---|---|---|---|
/// | Turning on, before the current key is replaced | plain | locked | no password; the lock is still off |
/// | Changing the password, before that | old password | new password | either password, which then stays |
/// | Moving to another key, before the vault has changed | old key and password | new key and password | the old password |
/// | Moving, after that | old key and password | new key and password | the new password |
/// | After the current key is replaced | new | new | the new password |
///
/// Turning it off replaces the current key in place, in one step, and takes no password: the
/// notes are open then, so the app has the plain key.
///
/// The store can take a new current key and then not let it be read back. The change has
/// happened then. So `setLock` and `removeLock` don't throw, but return why it couldn't be
/// checked. A next key stays until the current one has been read.
public struct VaultOpener: Sendable {
    public let vaultURL: URL
    private let keyStore: any VaultKeyStore
    private let wrapper: any PasswordWrapper

    public init(vaultURL: URL, keyStore: any VaultKeyStore, wrapper: any PasswordWrapper = Argon2Wrapper()) {
        self.vaultURL = vaultURL
        self.keyStore = keyStore
        self.wrapper = wrapper
    }

    func forLaunch() -> VaultOpener {
        VaultOpener(vaultURL: vaultURL, keyStore: LaunchKeys(keyStore), wrapper: wrapper)
    }

    func forgetKeys() { (keyStore as? LaunchKeys)?.forget() }

    /// The vault in Application Support, with its key in the Keychain.
    public static var standard: VaultOpener {
        VaultOpener(
            vaultURL: URL.applicationSupportDirectory.appending(path: "Rolltop/vault.sqlite"),
            keyStore: KeychainKeyStore()
        )
    }

    /// Opens the vault, after finishing or undoing a change of key that was interrupted.
    /// Nothing else may have it open then. Throws `.locked` if that takes a password.
    public func open() throws(VaultOpenError) -> Vault { try openVault().vault }

    /// Opens the vault as `open` does, also if it is locked. A locked key opens with the
    /// `password`, which takes a moment, or if it is one of the `known` ones. `TouchIDUnlock`
    /// is another way to know a key.
    func openVault(password: String? = nil, known: [LockedKey] = []) throws(VaultOpenError) -> OpenedVault {
        let nextKey = try useStore { try keyStore.loadNextKey() }
        let failure: VaultOpenError
        do {
            let opened = try openWithCurrentKey(password: password, known: known)
            // The vault never changed, or everything did. If deleting fails, the next
            // launch tries again.
            if nextKey != nil { try? keyStore.deleteNextKey() }
            return opened
        } catch {
            // Other errors say nothing about which key is right.
            guard error.isAboutTheKey else { throw error }
            failure = error
        }
        guard let nextKey else { throw failure }
        do {
            let opened = try open(with: nextKey, password: password, known: known)
            try makeCurrent(nextKey)
            return opened
        } catch {
            switch (failure, error) {
            // The current key can still turn out to be right.
            case (.locked, _) where error.isAboutTheKey, (.wrongPassword, _) where error.isAboutTheKey: throw failure
            case (_, .wrongKey): throw failure
            // Only the next key's password can help.
            default: throw error
            }
        }
    }

    /// The key as it is stored: the plain one, unless the lock is on.
    func currentKey() throws(VaultOpenError) -> Data? {
        try useStore { try keyStore.loadKey() }
    }

    /// Moves the vault to `newKey`. Takes time with many notes. Nothing may have the
    /// vault open, and afterwards nothing does.
    ///
    /// With the lock on, `lock` has to hold `newKey` under the new account's password. It is
    /// then never stored any other way. `known` is what the vault was open with.
    ///
    /// If this fails or the app quits meanwhile, `open` still opens the vault with all
    /// its notes. Call `open` before anything else then.
    ///
    /// Also helps if the key store has lost the vault's key, or if the user has forgotten the
    /// password that locks it, and `newKey` is that key.
    func changeKey(
        to newKey: Data, known: LockedKey? = nil, lock: LockedKey? = nil
    ) throws(VaultOpenError) {
        let opened: OpenedVault
        do {
            opened = try openVault(known: known.map { [$0] } ?? [])
        } catch {
            let contents: Data
            switch error {
            case .missingKey:
                contents = newKey
            case .locked:
                guard let lock, lock.key == newKey else { throw error }
                contents = lock.stored
            default:
                throw error
            }
            let reason = error
            do {
                try openFile(key: newKey).close()
            } catch {
                throw error == .wrongKey ? reason : error
            }
            return try makeCurrent(contents)
        }
        defer { opened.vault.close() }
        guard opened.key != newKey else { return }

        let contents: Data
        if let oldLock = opened.lock {
            guard let lock, lock.key == newKey else { throw .locked(name: oldLock.name) }
            contents = lock.stored
        } else {
            contents = newKey
        }
        try saveNext(contents)
        do {
            try opened.vault.changeKey(newKey: newKey)
        } catch {
            throw Self.openError(error)
        }
        try makeCurrent(contents)
    }

    // MARK: The lock

    /// Locks `key` with a password, and tries whether that opens it. Stores nothing yet.
    /// Takes about a second.
    func makeLock(for key: Data, password: String, name: String) throws(VaultOpenError) -> LockedKey {
        do {
            let contents = StoredKey.LockedContents(name: name, wrappedKey: try wrapper.wrap(key, password: password))
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let stored = try encoder.encode(contents)
            guard unwrap(stored, password: password) == key else { throw VaultOpenError.wrongKey }
            return LockedKey(name: name, key: key, stored: stored)
        } catch {
            throw .keyStore("The key couldn’t be locked with the password.")
        }
    }

    /// Whether the password opens `lock`. Takes about half a second.
    func opens(_ lock: LockedKey, password: String) -> Bool { unwrap(lock.stored, password: password) == lock.key }

    /// Turns the lock on, or changes its password if `oldLock` is on. The vault must have opened
    /// with `lock.key`, and can stay open.
    ///
    /// If this throws, the lock is as it was. If the store takes the locked key but then doesn't
    /// let it be read back, the lock has changed, and this returns the reason.
    func setLock(_ lock: LockedKey, replacing oldLock: LockedKey?) throws(VaultOpenError) -> String? {
        if try useStore({ try keyStore.loadNextKey() }) != nil {
            // It is only a leftover if the current key opens the vault. The last change may not
            // have been checked.
            guard try currentKey() == oldLock?.stored ?? lock.key else {
                throw .keyStore("The key couldn’t be read back.")
            }
            try useStore { try keyStore.deleteNextKey() }
        }
        // What is read back is, byte for byte, what the password has opened.
        try saveNext(lock.stored)
        return try replaceCurrent(with: lock.stored)
    }

    /// Turns the lock off. The vault must have opened with `lock`, and can stay open.
    ///
    /// If this throws, the lock is still on. If the store takes the plain key but then doesn't
    /// let it be read back, the lock is off, and this returns the reason.
    func removeLock(_ lock: LockedKey) throws(VaultOpenError) -> String? {
        try replaceCurrent(with: lock.key)
    }

    private func unwrap(_ stored: Data, password: String) -> Data? {
        guard case .locked(let contents) = StoredKey(stored) else { return nil }
        return wrapper.unwrap(contents.wrappedKey, password: password)
    }

    // MARK: Steps

    private func saveNext(_ contents: Data) throws(VaultOpenError) {
        let saved = try useStore {
            try keyStore.saveNextKey(contents)
            return try keyStore.loadNextKey()
        }
        // Encrypt nothing with a key that can't be read back.
        guard saved == contents else { throw .keyStore("The new key couldn’t be read back.") }
    }

    /// Stores what opens the vault as the current key. If this fails, the next key is still
    /// there.
    private func makeCurrent(_ contents: Data) throws(VaultOpenError) {
        let isMissing = try currentKey() == nil
        if let uncheckedReason = try replaceCurrent(with: contents, isMissing: isMissing) {
            throw .keyStore(uncheckedReason)
        }
    }

    /// Changes the current key in place, and then deletes the next one. If this throws, the
    /// current key is as it was. If the store takes the new one but then doesn't let it be read
    /// back, this returns the reason, and the next key is still there.
    private func replaceCurrent(with contents: Data, isMissing: Bool = false) throws(VaultOpenError) -> String? {
        try useStore { try isMissing ? keyStore.saveKey(contents) : keyStore.replaceKey(with: contents) }
        let saved: Data?
        do {
            saved = try keyStore.loadKey()
        } catch {
            return error.localizedDescription
        }
        guard saved == contents else { throw .keyStore("The new key couldn’t be read back.") }
        // If this fails, the next launch tries again.
        try? keyStore.deleteNextKey()
        return nil
    }

    /// A new key is made only when there is neither a key nor a vault file.
    private func openWithCurrentKey(password: String?, known: [LockedKey]) throws(VaultOpenError) -> OpenedVault {
        if let stored = try currentKey() { return try open(with: stored, password: password, known: known) }
        guard !FileManager.default.fileExists(atPath: vaultURL.path) else { throw .missingKey }
        let key = try createKey()
        return OpenedVault(vault: try openFile(key: key), key: key, lock: nil)
    }

    private func open(with stored: Data, password: String?, known: [LockedKey]) throws(VaultOpenError) -> OpenedVault {
        guard case .locked(let contents) = StoredKey(stored) else {
            return OpenedVault(vault: try openFile(key: stored), key: stored, lock: nil)
        }
        if let lock = known.first(where: { $0.stored == stored }) {
            return OpenedVault(vault: try openFile(key: lock.key), key: lock.key, lock: lock)
        }
        guard let password else { throw .locked(name: contents.name) }
        guard let key = unwrap(stored, password: password) else { throw .wrongPassword(name: contents.name) }
        let lock = LockedKey(name: contents.name, key: key, stored: stored)
        return OpenedVault(vault: try openFile(key: key), key: key, lock: lock)
    }

    private func openFile(key: Data) throws(VaultOpenError) -> Vault {
        do {
            try FileManager.default.createDirectory(
                at: vaultURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return try Vault.open(path: vaultURL.path, key: key, titles: NoteTitleReader())
        } catch {
            throw Self.openError(error)
        }
    }

    private static func openError(_ error: any Error) -> VaultOpenError {
        switch error {
        case VaultError.WrongKey, VaultError.InvalidKey: .wrongKey
        case VaultError.Storage(let message): .storage(message)
        default: .storage(error.localizedDescription)
        }
    }

    private func useStore<T>(_ body: () throws -> T) throws(VaultOpenError) -> T {
        do {
            return try body()
        } catch {
            throw .keyStore(error.localizedDescription)
        }
    }

    private func createKey() throws(VaultOpenError) -> Data {
        // SystemRandomNumberGenerator is cryptographically secure on macOS.
        var random = SystemRandomNumberGenerator()
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        try useStore { try keyStore.saveKey(key) }
        // Encrypt nothing with a key that can't be read back.
        guard try currentKey() == key else { throw .keyStore("The new key couldn’t be read back.") }
        return key
    }
}
