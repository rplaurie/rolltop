import Foundation
import Security

/// Where the vault key is kept.
public protocol VaultKeyStore {
    /// The stored key, or nil if there is none. Throws if the store can't tell,
    /// for example because the user denied access.
    func loadKey() throws -> Data?
    /// Stores a new key. Throws if a key is already stored: it is never replaced.
    func saveKey(_ key: Data) throws
}

/// Keeps the vault key in the user's login keychain, on this Mac only.
public struct KeychainKeyStore: VaultKeyStore {
    public struct Failure: LocalizedError, Equatable {
        public var status: OSStatus

        public var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String?
            return message ?? "Keychain error \(status)."
        }
    }

    private let service: String
    private let account: String

    public init(service: String = "com.rolltop.app", account: String = "vault-key") {
        self.service = service
        self.account = account
    }

    private var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            // Never in iCloud Keychain.
            kSecAttrSynchronizable: false,
        ]
    }

    public func loadKey() throws -> Data? {
        var query = item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let key = result as? Data else { throw Failure(status: status) }
        return key
    }

    public func saveKey(_ key: Data) throws {
        var attributes = item
        attributes[kSecValueData] = key
        attributes[kSecAttrLabel] = "Rolltop vault key"
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        // Adding fails with errSecDuplicateItem if there is already a key.
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
