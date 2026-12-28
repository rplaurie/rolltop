import Foundation
import RolltopCore
import RolltopNotes

/// A new directory that is deleted with this object.
final class TemporaryDirectory {
    let url = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Saved settings in a file of their own. A named domain would leave a file in
/// the user's Preferences folder, even after its removal.
final class SettingsDomain {
    private let directory = try! TemporaryDirectory()
    /// The settings as a newly launched app reads them.
    var defaults: UserDefaults { UserDefaults(suiteName: directory.url.appending(path: "settings").path)! }
}

/// Stands in for the Keychain. It can deny access, or fail as if the app had crashed.
final class MemoryKeyStore: VaultKeyStore, @unchecked Sendable {
    struct Denied: LocalizedError {
        var errorDescription: String? { "Access denied." }
    }

    var key: Data?
    var nextKey: Data?
    var isDenied = false
    /// If set, the app is gone after this many more calls. The last one takes effect.
    var callsUntilCrash: Int?
    private(set) var hasCrashed = false
    private(set) var saves = 0

    init(key: Data? = nil, nextKey: Data? = nil) {
        self.key = key
        self.nextKey = nextKey
    }

    /// What the next launch finds.
    func relaunched() -> MemoryKeyStore { MemoryKeyStore(key: key, nextKey: nextKey) }

    private func call<T>(_ body: () throws -> T) throws -> T {
        if isDenied || hasCrashed { throw Denied() }
        if callsUntilCrash == 0 {
            hasCrashed = true
            throw Denied()
        }
        let result = try body()
        callsUntilCrash? -= 1
        return result
    }

    private func require(_ condition: Bool) throws {
        if !condition { throw Denied() }
    }

    func loadKey() throws -> Data? { try call { key } }
    func loadNextKey() throws -> Data? { try call { nextKey } }

    func saveKey(_ key: Data) throws {
        try call {
            try require(self.key == nil)
            saves += 1
            self.key = key
        }
    }

    func replaceKey(with key: Data) throws {
        try call {
            try require(self.key != nil)
            self.key = key
        }
    }

    func saveNextKey(_ key: Data) throws {
        try call {
            try require(nextKey == nil)
            nextKey = key
        }
    }

    func deleteNextKey() throws { try call { nextKey = nil } }
}

final class MemoryAccountStore: AccountStore, @unchecked Sendable {
    var session: AccountSession?
    var isDenied = false

    func load() throws -> AccountSession? {
        if isDenied { throw MemoryKeyStore.Denied() }
        return session
    }

    func save(_ session: AccountSession) throws {
        if isDenied { throw MemoryKeyStore.Denied() }
        self.session = session
    }

    func delete() throws {
        if isDenied { throw MemoryKeyStore.Denied() }
        session = nil
    }
}
