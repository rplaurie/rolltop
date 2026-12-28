import Foundation
import RolltopCore
@testable import RolltopNotes

/// A scheduler whose time moves only when a test says so.
@MainActor
final class ManualScheduler: Scheduler {
    private final class Scheduled: ScheduledAction {
        let due: Duration
        var action: (@MainActor () -> Void)?

        init(due: Duration, action: @escaping @MainActor () -> Void) {
            self.due = due
            self.action = action
        }

        func cancel() { action = nil }
    }

    private var now: Duration = .zero
    private var scheduled: [Scheduled] = []

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction {
        let item = Scheduled(due: now + delay, action: action)
        scheduled.append(item)
        return item
    }

    func advance(by duration: Duration) {
        now += duration
        let due = scheduled.filter { $0.due <= now }.sorted { $0.due < $1.due }
        scheduled.removeAll { $0.due <= now }
        for item in due { item.action?() }
    }
}

/// A real vault that counts note updates and can be told to fail.
final class TestVault: VaultProtocol, @unchecked Sendable {
    let vault: Vault
    var updateError: VaultError?
    var deleteError: VaultError?
    var moveError: VaultError?
    private(set) var updates = 0
    /// Edited dates to report instead of the vault's, until the note's next edit.
    var editedAt: [UUID: Date] = [:]

    init(_ vault: Vault) { self.vault = vault }

    func updateNote(id: UUID, title: String, body: String) throws -> Note {
        if let updateError { throw updateError }
        updates += 1
        editedAt[id] = nil
        return try vault.updateNote(id: id, title: title, body: body)
    }

    func delete(id: UUID) throws {
        if let deleteError { throw deleteError }
        try vault.delete(id: id)
    }

    func children(parentId: UUID?) throws -> [Entry] { try vault.children(parentId: parentId).map(dated) }
    func createFolder(parentId: UUID?, title: String) throws -> Entry { try vault.createFolder(parentId: parentId, title: title) }
    func createNote(parentId: UUID?, title: String, body: String) throws -> Note { try vault.createNote(parentId: parentId, title: title, body: body) }
    func entry(id: UUID) throws -> Entry { try vault.entry(id: id) }
    func maxNoteBytes() -> UInt64 { vault.maxNoteBytes() }
    func moveEntry(id: UUID, parentId: UUID?) throws -> Entry {
        if let moveError { throw moveError }
        return try vault.moveEntry(id: id, parentId: parentId)
    }
    func note(id: UUID) throws -> Note { try vault.note(id: id) }
    func recentNotes(limit: UInt32) -> [Entry] {
        if editedAt.isEmpty { return vault.recentNotes(limit: limit) }
        let notes = vault.recentNotes(limit: .max).map(dated)
        return Array(notes.sorted { $0.editedAt ?? .distantPast > $1.editedAt ?? .distantPast }.prefix(Int(limit)))
    }
    func renameFolder(id: UUID, title: String) throws -> Entry { try vault.renameFolder(id: id, title: title) }
    func search(query: String) -> [Entry] { vault.search(query: query) }
    func unreadableRecords() -> [UUID] { vault.unreadableRecords() }
    func changeKey(newKey: Data) throws { try vault.changeKey(newKey: newKey) }
    func close() { vault.close() }

    private func dated(_ entry: Entry) -> Entry {
        var entry = entry
        if let date = editedAt[entry.id] { entry.editedAt = date }
        return entry
    }

    /// Adds a note the way the app does, with its title from the first line.
    func add(_ body: String, in folder: UUID? = nil) throws -> UUID {
        try vault.createNote(parentId: folder, title: NoteTitle.title(of: body), body: body).id
    }

    func addFolder(_ title: String, in parent: UUID? = nil) throws -> UUID {
        try vault.createFolder(parentId: parent, title: title).id
    }

    func body(_ id: UUID) throws -> String { try vault.note(id: id).body }
}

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
