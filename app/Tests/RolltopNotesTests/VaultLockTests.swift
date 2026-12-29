import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

private let oldKey = Data(repeating: 1, count: 32)
private let newKey = Data(repeating: 2, count: 32)
private let otherKey = Data(repeating: 3, count: 32)

/// The local lock in the key store, with a real vault. `AccountLockTests` has the rest.
@Suite struct VaultLockTests {
    private let directory: TemporaryDirectory
    private let url: URL

    init() throws {
        directory = try TemporaryDirectory()
        url = directory.url.appending(path: "Rolltop/vault.sqlite")
    }

    private func opener(_ keys: MemoryKeyStore) -> VaultOpener {
        VaultOpener(vaultURL: url, keyStore: keys, wrapper: QuickWrapper())
    }

    private func lock(_ key: Data, _ password: String, name: String = "Ada") throws -> LockedKey {
        try opener(MemoryKeyStore()).makeLock(for: key, password: password, name: name)
    }

    /// Replaces the vault with one that holds a note, under `key`.
    private func makeVault(key: Data) throws {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        let vault = try opener(MemoryKeyStore(key: key)).open()
        _ = try vault.createNote(parentId: nil, title: "Kept", body: "Text")
        vault.close()
    }

    /// Opens the vault and checks its note. Returns whether the password was right.
    @discardableResult
    private func opens(_ keys: MemoryKeyStore, password: String?) throws -> Bool {
        let opened: OpenedVault
        do throws(VaultOpenError) {
            opened = try opener(keys).openVault(password: password)
        } catch {
            switch error {
            case .wrongPassword, .locked: return false
            default: throw error
            }
        }
        defer { opened.vault.close() }
        #expect(opened.vault.search(query: "text").map(\.title) == ["Kept"])
        #expect(opened.vault.unreadableRecords().isEmpty)
        #expect(keys.nextKey == nil || keys.hasCrashed)
        return true
    }

    @Test func aLockedVaultTakesThePassword() throws {
        try makeVault(key: oldKey)
        let keys = MemoryKeyStore(key: oldKey)
        let lock = try lock(oldKey, "old")
        #expect(try opener(keys).setLock(lock, replacing: nil) == nil)
        #expect(keys.key == lock.stored)
        #expect(keys.key?.range(of: oldKey) == nil)
        #expect(keys.nextKey == nil)

        #expect(throws: VaultOpenError.locked(name: "Ada")) { try opener(keys).open() }
        #expect(throws: VaultOpenError.wrongPassword(name: "Ada")) { try opener(keys).openVault(password: "wrong") }
        #expect(try opens(keys, password: "old"))
        #expect(keys.key == lock.stored)
        // Another way to know the key, without the password.
        #expect(try opener(keys).openVault(known: [lock]).lock == lock)

        #expect(try opener(keys).removeLock(lock) == nil)
        #expect(keys.key == oldKey)
        #expect(try opens(keys, password: nil))
    }

    @Test func aLockIsTriedBeforeItIsUsed() {
        struct Broken: PasswordWrapper {
            func wrap(_ key: Data, password: String) throws -> Data { Data(key.reversed()) }
            func unwrap(_ wrapped: Data, password: String) -> Data? { wrapped }
        }
        let opener = VaultOpener(vaultURL: url, keyStore: MemoryKeyStore(), wrapper: Broken())
        #expect(throws: VaultOpenError.self) {
            try opener.makeLock(for: Data(0..<32), password: "old", name: "Ada")
        }
    }

    /// Something that changes the key store, and which passwords may open the vault if it is
    /// interrupted. Nil stands for none.
    enum Step: CaseIterable {
        case turnOn, changePassword, move, turnOff, bringBack

        var passwords: [String?] {
            switch self {
            case .turnOn: [nil, "old"]
            case .changePassword, .move: ["old", "new"]
            case .turnOff: ["old", nil]
            case .bringBack: ["forgotten", "new"]
            }
        }
    }

    private func start(_ step: Step) throws -> MemoryKeyStore {
        try makeVault(key: oldKey)
        return switch step {
        case .turnOn: MemoryKeyStore(key: oldKey)
        case .changePassword, .move, .turnOff: MemoryKeyStore(key: try lock(oldKey, "old").stored)
        case .bringBack: MemoryKeyStore(key: try lock(oldKey, "forgotten").stored)
        }
    }

    private func take(_ step: Step, _ keys: MemoryKeyStore) throws {
        // As the app does, which has the vault open before most steps.
        func current() throws -> LockedKey { try lock(oldKey, "old") }
        switch step {
        case .turnOn: _ = try opener(keys).setLock(lock(oldKey, "old"), replacing: nil)
        case .changePassword: _ = try opener(keys).setLock(lock(oldKey, "new"), replacing: current())
        case .move: try opener(keys).changeKey(to: newKey, known: current(), lock: lock(newKey, "new", name: "Grace"))
        case .turnOff: _ = try opener(keys).removeLock(current())
        case .bringBack: try opener(keys).changeKey(to: oldKey, lock: lock(oldKey, "new"))
        }
    }

    /// Crashes after every possible number of Keychain calls, first in the step and then
    /// again when the next launch puts things right.
    @Test(arguments: Step.allCases)
    func aCrashAtAnyPointLosesNothing(step: Step) throws {
        var crashes = 0
        for first in 0... {
            for second in 0... {
                let keys = try start(step)
                keys.callsUntilCrash = first
                try? take(step, keys)
                guard keys.hasCrashed else {
                    #expect(try opens(keys.relaunched(), password: step.passwords.last!))
                    #expect(crashes >= 3)
                    return
                }
                crashes += 1

                // The next launch, with either password.
                let finder = keys.relaunched()
                let right = try step.passwords.filter { try opens(finder.relaunched(), password: $0) }
                #expect(!right.isEmpty, "\(step) \(first)")
                let relaunched = keys.relaunched()
                relaunched.callsUntilCrash = second
                _ = try? opener(relaunched).openVault(password: right.first ?? nil).vault.close()

                let last = relaunched.relaunched()
                #expect(try opens(last, password: right.first ?? nil), "\(step) \(first) \(second)")
                #expect(last.nextKey == nil)
                if !relaunched.hasCrashed { break }
            }
        }
    }

    /// The new account's key must not be anywhere in plain form while the lock is on.
    @Test func aMoveNeverStoresAPlainKey() throws {
        for calls in 0... {
            let keys = try start(.move)
            keys.callsUntilCrash = calls
            try? take(.move, keys)
            for stored in [keys.key, keys.nextKey].compactMap({ $0 }) {
                guard case .locked = StoredKey(stored) else { return #expect(Bool(false), "after \(calls)") }
            }
            if !keys.hasCrashed { break }
        }
        let keys = try start(.move)
        #expect(throws: VaultOpenError.locked(name: "Ada")) {
            try opener(keys).changeKey(to: newKey, known: lock(oldKey, "old"))
        }
        #expect(try opens(keys, password: "old"))
    }

    /// After a move that was interrupted, the lock screen asks for the right user's password.
    @Test func theNameIsTheOneWhosePasswordOpensTheVault() throws {
        let old = try lock(oldKey, "old").stored, new = try lock(newKey, "new", name: "Grace").stored
        try makeVault(key: newKey)
        let keys = MemoryKeyStore(key: old, nextKey: new)
        #expect(throws: VaultOpenError.locked(name: "Ada")) { try opener(keys).open() }
        #expect(throws: VaultOpenError.wrongPassword(name: "Ada")) { try opener(keys).openVault(password: "?") }
        #expect(throws: VaultOpenError.wrongPassword(name: "Grace")) { try opener(keys).openVault(password: "old") }
        #expect(keys.key == old && keys.nextKey == new)
        #expect(try opens(keys, password: "new"))
        #expect(keys.key == new)

        try makeVault(key: oldKey)
        let before = MemoryKeyStore(key: old, nextKey: new)
        #expect(throws: VaultOpenError.wrongPassword(name: "Ada")) { try opener(before).openVault(password: "new") }
        #expect(try opens(before, password: "old"))
        #expect(before.key == old && before.nextKey == nil)
    }

    @Test func aLeftoverIsNoObstacle() throws {
        try makeVault(key: oldKey)
        let keys = MemoryKeyStore(key: try lock(oldKey, "old").stored, nextKey: try lock(oldKey, "older").stored)
        #expect(try opener(keys).setLock(lock(oldKey, "new"), replacing: lock(oldKey, "old")) == nil)
        #expect(try opens(keys, password: "new"))
    }

    /// Turning the lock on or off, or changing its password, has either happened, checked or
    /// not, or it hasn't. It never throws after it has happened.
    @Test(arguments: [Step.turnOn, .changePassword, .turnOff], [true, false])
    func aFailureTellsWhatTheStoreHolds(step: Step, onlyOneCallFails: Bool) throws {
        var unchecked = 0
        for call in 0... {
            let keys = try start(step), before = keys.key
            keys.failingCalls = call..<(onlyOneCallFails ? call + 1 : .max)
            let old = try lock(oldKey, "old"), new = try lock(oldKey, "new")
            let after = switch step {
            case .turnOn: old.stored
            case .changePassword: new.stored
            default: oldKey
            }
            do {
                let reason = switch step {
                case .turnOn: try opener(keys).setLock(old, replacing: nil)
                case .changePassword: try opener(keys).setLock(new, replacing: old)
                default: try opener(keys).removeLock(old)
                }
                #expect(keys.key == after, "\(call)")
                if reason != nil {
                    unchecked += 1
                    // The next key was read back, so it stays until the current one is.
                    #expect(keys.nextKey == (step == .turnOff ? nil : after), "\(call)")
                }
            } catch {
                #expect(keys.key == before, "\(call)")
            }
            if !keys.hasFailed { break }
        }
        #expect(unchecked == 1)
    }

    /// The next key may be the only one that opens the vault, if the last change wasn't checked.
    @Test func theNextKeyStaysUntilTheCurrentOneIsRight() throws {
        try makeVault(key: oldKey)
        let old = try lock(oldKey, "old"), damaged = Data("damaged".utf8)
        let keys = MemoryKeyStore(key: damaged, nextKey: old.stored)
        #expect(throws: VaultOpenError.self) { try opener(keys).setLock(lock(oldKey, "new"), replacing: old) }
        #expect(keys.key == damaged && keys.nextKey == old.stored)
        #expect(try opens(keys, password: "old"))
        #expect(keys.key == old.stored)
    }

    /// Only the key of these notes gets past a forgotten password.
    @Test func anotherKeyDoesntUnlock() throws {
        let keys = try start(.bringBack)
        let before = keys.key
        #expect(throws: VaultOpenError.locked(name: "Ada")) {
            try opener(keys).changeKey(to: otherKey, lock: lock(otherKey, "new"))
        }
        #expect(keys.key == before && keys.nextKey == nil)
    }

    /// With Argon2id, through the Rust core.
    @Test func theRealWrapper() throws {
        let wrapper = Argon2Wrapper()
        let wrapped = try wrapper.wrap(oldKey, password: "a password")
        #expect(wrapper.unwrap(wrapped, password: "a password") == oldKey)
        #expect(wrapper.unwrap(wrapped, password: "A password") == nil)
        #expect(wrapper.unwrap(Data("damaged".utf8), password: "a password") == nil)
    }
}
