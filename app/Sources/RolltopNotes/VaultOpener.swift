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

    public var title: String {
        switch self {
        case .missingKey: "The key to your notes is missing"
        case .wrongKey: "The key doesn’t open your notes"
        case .keyStore: "Rolltop can’t read its key from the Keychain"
        case .storage: "Rolltop can’t open your notes"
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
        }
    }
}

/// Opens the vault file with the key from a key store. On first launch it makes
/// both.
///
/// Signing in can move the vault to the account's key. The key store and the vault
/// can't change in one step, so `changeKey` first saves the new key as the next one, then
/// changes the vault, then the current key, and last deletes the next key. If that is
/// interrupted anywhere, `open` finds a next key and puts things right. The documentation
/// of `change_key` in rolltop-vault goes through every case.
public struct VaultOpener: Sendable {
    public let vaultURL: URL
    private let keyStore: any VaultKeyStore

    public init(vaultURL: URL, keyStore: any VaultKeyStore) {
        self.vaultURL = vaultURL
        self.keyStore = keyStore
    }

    /// The vault in Application Support, with its key in the Keychain.
    public static var standard: VaultOpener {
        VaultOpener(
            vaultURL: URL.applicationSupportDirectory.appending(path: "Rolltop/vault.sqlite"),
            keyStore: KeychainKeyStore()
        )
    }

    /// Opens the vault, after finishing or undoing a change of key that was interrupted.
    /// Nothing else may have it open then.
    public func open() throws(VaultOpenError) -> Vault {
        guard let nextKey = try useStore({ try keyStore.loadNextKey() }) else {
            return try openWithCurrentKey()
        }
        let failure: VaultOpenError
        do {
            let vault = try openWithCurrentKey()
            // The vault never changed, or everything did. If deleting fails, the next
            // launch tries again.
            try? keyStore.deleteNextKey()
            return vault
        } catch {
            // Other errors say nothing about which key is right.
            guard error == .wrongKey || error == .missingKey else { throw error }
            failure = error
        }
        do {
            let vault = try openFile(key: nextKey)
            try makeCurrent(nextKey)
            return vault
        } catch {
            throw error == .wrongKey ? failure : error
        }
    }

    /// The key that opens the vault, once `open` has succeeded.
    func currentKey() throws(VaultOpenError) -> Data? {
        try useStore { try keyStore.loadKey() }
    }

    /// Moves the vault to `newKey`. Takes time with many notes. Nothing may have the
    /// vault open, and afterwards nothing does.
    ///
    /// If this fails or the app quits meanwhile, `open` still opens the vault with all
    /// its notes. Call `open` before anything else then.
    ///
    /// Also helps if the key store has lost the vault's key and `newKey` is that key.
    func changeKey(to newKey: Data) throws(VaultOpenError) {
        let vault: Vault
        do {
            vault = try open()
        } catch {
            guard error == .missingKey else { throw error }
            do {
                try openFile(key: newKey).close()
            } catch {
                throw error == .wrongKey ? .missingKey : error
            }
            return try makeCurrent(newKey)
        }
        defer { vault.close() }
        guard try currentKey() != newKey else { return }

        let savedKey = try useStore {
            try keyStore.saveNextKey(newKey)
            return try keyStore.loadNextKey()
        }
        // Encrypt nothing with a key that can't be read back.
        guard savedKey == newKey else { throw .keyStore("The new key couldn’t be read back.") }
        do {
            try vault.changeKey(newKey: newKey)
        } catch {
            throw Self.openError(error)
        }
        try makeCurrent(newKey)
    }

    /// Stores the key that opens the vault as the current one. If this fails, the next
    /// key is still there.
    private func makeCurrent(_ key: Data) throws(VaultOpenError) {
        let savedKey = try useStore {
            if try keyStore.loadKey() == nil {
                try keyStore.saveKey(key)
            } else {
                try keyStore.replaceKey(with: key)
            }
            return try keyStore.loadKey()
        }
        guard savedKey == key else { throw .keyStore("The new key couldn’t be read back.") }
        // If this fails, the next launch tries again.
        try? keyStore.deleteNextKey()
    }

    /// A new key is made only when there is neither a key nor a vault file.
    private func openWithCurrentKey() throws(VaultOpenError) -> Vault {
        if let stored = try currentKey() { return try openFile(key: stored) }
        guard !FileManager.default.fileExists(atPath: vaultURL.path) else { throw .missingKey }
        return try openFile(key: createKey())
    }

    private func openFile(key: Data) throws(VaultOpenError) -> Vault {
        do {
            try FileManager.default.createDirectory(
                at: vaultURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return try Vault.open(path: vaultURL.path, key: key)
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
