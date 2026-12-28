import Foundation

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
