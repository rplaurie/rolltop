import Foundation
import Synchronization

/// Where the vault key is kept. While the vault moves to another key, the store holds
/// both: the current one and the next one. `VaultOpener` says why. With the local lock on,
/// they are encrypted with the user's password (`StoredKey`).
///
/// Every method throws if the store can't do it, for example because the user denied
/// access.
public protocol VaultKeyStore: Sendable {
    /// The current key, or nil if there is none.
    func loadKey() throws -> Data?
    /// Stores the first key. Throws if there is one already.
    func saveKey(_ key: Data) throws
    /// Changes the current key in place. Throws if there is none.
    func replaceKey(with key: Data) throws

    /// The key that the vault is moving to, or nil if it isn't moving.
    func loadNextKey() throws -> Data?
    /// Throws if there is a next key already: it may be the only one that opens the vault.
    func saveNextKey(_ key: Data) throws
    func deleteNextKey() throws
}

/// Keeps the vault key in the user's login keychain, on this Mac only.
public struct KeychainKeyStore: VaultKeyStore {
    private let current = KeychainItem(account: "vault-key", label: "Rolltop vault key")
    private let next = KeychainItem(account: "next-vault-key", label: "Rolltop next vault key")

    public init() {}

    public func loadKey() throws -> Data? { try current.load() }
    public func saveKey(_ key: Data) throws { try current.add(key) }
    public func replaceKey(with key: Data) throws { try current.update(key) }

    public func loadNextKey() throws -> Data? { try next.load() }
    public func saveNextKey(_ key: Data) throws { try next.add(key) }
    public func deleteNextKey() throws { try next.delete() }
}

/// One app launch, serialized by KeychainQueue. Remember only the stored form (never
/// the password or unwrapped key of a locked vault). A successful write invalidates
/// that entry, so verification still reads the actual Keychain. A failed open drops
/// everything so Retry can pick up a key the user has restored.
final class LaunchKeys: VaultKeyStore {
    private let store: any VaultKeyStore
    private let current = Mutex<Data?>(nil)
    private let noNext = Mutex(false)

    init(_ store: any VaultKeyStore) { self.store = store }

    func forget() {
        current.withLock { $0 = nil }
        noNext.withLock { $0 = false }
    }

    func loadKey() throws -> Data? {
        if let key = current.withLock({ $0 }) { return key }
        let key = try store.loadKey()
        current.withLock { $0 = key }
        return key
    }

    func saveKey(_ key: Data) throws {
        try store.saveKey(key)
        current.withLock { $0 = nil }
    }

    func replaceKey(with key: Data) throws {
        try store.replaceKey(with: key)
        current.withLock { $0 = nil }
    }

    func loadNextKey() throws -> Data? {
        if noNext.withLock({ $0 }) { return nil }
        let next = try store.loadNextKey()
        noNext.withLock { $0 = next == nil }
        return next
    }

    func saveNextKey(_ key: Data) throws {
        noNext.withLock { $0 = false }
        try store.saveNextKey(key)
    }

    func deleteNextKey() throws {
        if noNext.withLock({ $0 }) { return }
        try store.deleteNextKey()
        noNext.withLock { $0 = true }
    }
}
