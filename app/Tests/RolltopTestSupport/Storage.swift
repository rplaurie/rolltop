import Foundation
import RolltopCore
@testable import RolltopNotes
import Synchronization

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

/// Makes a stand-in for the Keychain take its time, as if macOS asked the user.
final class SlowAnswer: Sendable {
    private let state = NSCondition()
    private let calls = Mutex((waiting: 0, isAnswered: false))

    /// Whether a call waits for `answer`.
    var isAwaited: Bool { calls.withLock { $0.waiting > 0 } }

    /// Holds up this thread. Not the main one: a test then counts the call and goes on.
    func wait() {
        if Thread.isMainThread { return }
        state.lock()
        defer { state.unlock() }
        calls.withLock { $0.waiting += 1 }
        while !calls.withLock({ $0.isAnswered }) { state.wait() }
        calls.withLock { $0.waiting -= 1 }
    }

    /// From now on, nothing waits any more.
    func answer() {
        state.lock()
        defer { state.unlock() }
        calls.withLock { $0.isAnswered = true }
        state.broadcast()
    }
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
    /// These calls fail and change nothing, counted from when this is set. The others work.
    var failingCalls = 0..<0 {
        didSet { (calls, hasFailed) = (0, false) }
    }
    private var calls = 0
    private(set) var hasFailed = false
    private(set) var saves = 0
    private(set) var mainThreadCalls = 0
    /// If set, every call waits for it, before it does anything.
    var slowAnswer: SlowAnswer?
    /// Runs before the first step of moving the vault to another key, off the main thread. If it
    /// throws, the vault stays with its key.
    var beforeMove: @Sendable () throws -> Void = {}

    init(key: Data? = nil, nextKey: Data? = nil) {
        self.key = key
        self.nextKey = nextKey
    }

    /// What the next launch finds.
    func relaunched() -> MemoryKeyStore { MemoryKeyStore(key: key, nextKey: nextKey) }

    private(set) var operations: [String] = []

    private func call<T>(_ operation: String = #function, _ body: () throws -> T) throws -> T {
        operations.append(operation)
        if Thread.isMainThread { mainThreadCalls += 1 }
        slowAnswer?.wait()
        if isDenied || hasCrashed { throw Denied() }
        calls += 1
        if failingCalls.contains(calls - 1) {
            hasFailed = true
            throw Denied()
        }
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
        try beforeMove()
        try call {
            try require(nextKey == nil)
            nextKey = key
        }
    }

    func deleteNextKey() throws { try call { nextKey = nil } }
}

final class MemoryAccountStore: AccountStore, @unchecked Sendable {
    var account: StoredAccount?
    var isDenied = false
    /// The next one to be saved is lost, as if the app had crashed before.
    var losesNextSave = false
    private(set) var mainThreadCalls = 0
    /// If set, every call waits for it, before it does anything.
    var slowAnswer: SlowAnswer?

    private func begin() {
        if Thread.isMainThread { mainThreadCalls += 1 }
        slowAnswer?.wait()
    }

    /// The account, unless it is sealed.
    var session: AccountSession? {
        get { if case .open(let session) = account { session } else { nil } }
        set { account = newValue.map(StoredAccount.open) }
    }

    func load(in queue: KeychainQueue, vaultKey: () -> Data?) throws -> AccountSession? {
        begin()
        if isDenied { throw MemoryKeyStore.Denied() }
        guard let key = vaultKey() else { return nil }
        switch account {
        case .open(let session):
            try save(session, vaultKey: key)
            return session
        case .sealed(let sealed): return SavedAccount.open(sealed, vaultKey: key)
        case nil: return nil
        }
    }

    func opened(with key: Data) -> AccountSession? {
        guard case .sealed(let sealed) = account else { return nil }
        return SavedAccount.open(sealed, vaultKey: key)
    }

    func save(_ session: AccountSession, vaultKey: Data) throws {
        begin()
        if isDenied || losesNextSave {
            losesNextSave = false
            throw MemoryKeyStore.Denied()
        }
        self.account = try SavedAccount.seal(session, vaultKey: vaultKey)
    }

    func delete() throws {
        begin()
        if isDenied { throw MemoryKeyStore.Denied() }
        account = nil
    }
}

/// Stands in for Argon2id, which is slow on purpose. With a salt, it never gives
/// the same twice, like the real one.
struct QuickWrapper: PasswordWrapper {
    var isSalted = false
    private static let saltLength = 36

    func wrap(_ key: Data, password: String) throws -> Data {
        Data("\(isSalted ? UUID().uuidString : "")\(password)|".utf8) + key.reversed()
    }

    func unwrap(_ wrapped: Data, password: String) -> Data? {
        let prefix = Data("\(password)|".utf8), locked = wrapped.dropFirst(isSalted ? Self.saltLength : 0)
        return locked.starts(with: prefix) ? Data(locked.dropFirst(prefix.count).reversed()) : nil
    }
}
