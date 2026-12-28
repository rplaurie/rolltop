import Foundation
import Security

/// One password item in the user's login keychain, on this Mac only.
struct KeychainItem {
    struct Failure: LocalizedError, Equatable {
        var status: OSStatus

        var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String?
            return message ?? "Keychain error \(status)."
        }
    }

    var service = "com.rolltop.app"
    let account: String
    /// The name that Keychain Access shows.
    let label: String

    private var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            // Never in iCloud Keychain.
            kSecAttrSynchronizable: false,
        ]
    }

    /// The contents, or nil if there is no such item.
    func load() throws -> Data? {
        var query = query
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return data
    }

    /// Fails with errSecDuplicateItem if the item exists.
    func add(_ data: Data) throws {
        var attributes = query
        attributes[kSecValueData] = data
        attributes[kSecAttrLabel] = label
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    /// Changes the contents in place. Fails with errSecItemNotFound if there is no item.
    func update(_ data: Data) throws {
        try check(SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary))
    }

    /// Does nothing if there is no item.
    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
