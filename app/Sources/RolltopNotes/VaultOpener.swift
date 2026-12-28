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
public struct VaultOpener {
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

    /// A new key is made only when there is neither a key nor a vault file.
    public func open() throws(VaultOpenError) -> Vault {
        let key: Data
        if let stored = try loadKey() {
            key = stored
        } else if FileManager.default.fileExists(atPath: vaultURL.path) {
            throw .missingKey
        } else {
            key = try createKey()
        }

        do {
            try FileManager.default.createDirectory(
                at: vaultURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return try Vault.open(path: vaultURL.path, key: key)
        } catch VaultError.WrongKey, VaultError.InvalidKey {
            throw .wrongKey
        } catch VaultError.Storage(let message) {
            throw .storage(message)
        } catch {
            throw .storage(error.localizedDescription)
        }
    }

    private func loadKey() throws(VaultOpenError) -> Data? {
        do {
            return try keyStore.loadKey()
        } catch {
            throw .keyStore(error.localizedDescription)
        }
    }

    private func createKey() throws(VaultOpenError) -> Data {
        // SystemRandomNumberGenerator is cryptographically secure on macOS.
        var random = SystemRandomNumberGenerator()
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        do {
            try keyStore.saveKey(key)
        } catch {
            throw .keyStore(error.localizedDescription)
        }
        // Encrypt nothing with a key that can't be read back.
        guard try loadKey() == key else { throw .keyStore("The new key couldn’t be read back.") }
        return key
    }
}
