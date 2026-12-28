import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

private let oldKey = Data(repeating: 1, count: 32)
private let newKey = Data(repeating: 2, count: 32)
private let otherKey = Data(repeating: 3, count: 32)

@Suite struct VaultKeyChangeTests {
    private let directory: TemporaryDirectory
    private let url: URL

    init() throws {
        directory = try TemporaryDirectory()
        url = directory.url.appending(path: "Rolltop/vault.sqlite")
    }

    private func opener(_ keys: MemoryKeyStore) -> VaultOpener { VaultOpener(vaultURL: url, keyStore: keys) }

    /// Replaces the vault with one that holds a note, under `key`.
    private func makeVault(key: Data) throws {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        let vault = try opener(MemoryKeyStore(key: key)).open()
        _ = try vault.createNote(parentId: nil, title: "Kept", body: "Text")
        vault.close()
    }

    /// Opens the vault as the app does at launch, checks its note, and closes it.
    private func expectNoteOpens(_ keys: MemoryKeyStore, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let vault = try opener(keys).open()
        defer { vault.close() }
        #expect(vault.search(query: "text").map(\.title) == ["Kept"], sourceLocation: sourceLocation)
        #expect(vault.unreadableRecords().isEmpty, sourceLocation: sourceLocation)
    }

    @Test func movesTheVault() throws {
        try makeVault(key: oldKey)
        let keys = MemoryKeyStore(key: oldKey)
        for _ in 0..<2 {
            try opener(keys).changeKey(to: newKey)
            #expect(keys.key == newKey)
            #expect(keys.nextKey == nil)
            try expectNoteOpens(keys)
        }
        #expect(throws: VaultOpenError.wrongKey) { try opener(MemoryKeyStore(key: oldKey)).open() }
    }

    /// Each row of the table in the documentation of `change_key`, and what the next
    /// launch must make of it.
    @Test(arguments: [
        // Before the change, and after saving the next key.
        (oldKey, nil, oldKey, oldKey),
        (oldKey, newKey, oldKey, oldKey),
        // After changing the vault, updating the current key and deleting the next one.
        (oldKey, newKey, newKey, newKey),
        (newKey, newKey, newKey, newKey),
        (newKey, nil, newKey, newKey),
        // The current key got lost as well.
        (nil, newKey, newKey, newKey),
    ] as [(Data?, Data?, Data, Data)])
    func launchAfterAnInterruption(current: Data?, next: Data?, vaultKey: Data, expected: Data) throws {
        try makeVault(key: vaultKey)
        let keys = MemoryKeyStore(key: current, nextKey: next)
        try expectNoteOpens(keys)
        #expect(keys.key == expected)
        #expect(keys.nextKey == nil)
    }

    /// Crashes after every possible number of Keychain calls, first while moving the
    /// vault and then again while the next launch puts things right.
    @Test func aCrashAtAnyPointLosesNothing() throws {
        var crashes = 0
        for first in 0... {
            for second in 0... {
                try makeVault(key: oldKey)
                let keys = MemoryKeyStore(key: oldKey)
                keys.callsUntilCrash = first
                try? opener(keys).changeKey(to: newKey)
                guard keys.hasCrashed else {
                    #expect(keys.key == newKey)
                    // Loading and saving keys takes this many calls, or this tests less
                    // than it seems to.
                    #expect(crashes >= 30)
                    return
                }
                crashes += 1

                let relaunched = keys.relaunched()
                relaunched.callsUntilCrash = second
                try? opener(relaunched).open().close()

                let last = relaunched.relaunched()
                try expectNoteOpens(last)
                #expect(last.nextKey == nil)
                // Signing in again finishes the job.
                try opener(last).changeKey(to: newKey)
                #expect(last.key == newKey)
                try expectNoteOpens(last)
                if !relaunched.hasCrashed { break }
            }
        }
    }

    @Test func aFailedChangeIsUndone() throws {
        try makeVault(key: oldKey)
        let keys = MemoryKeyStore(key: oldKey)
        // The vault refuses this key, after it was saved as the next one.
        #expect(throws: VaultOpenError.wrongKey) { try opener(keys).changeKey(to: Data(repeating: 2, count: 16)) }
        #expect(keys.nextKey != nil)
        try expectNoteOpens(keys)
        #expect(keys.key == oldKey)
        #expect(keys.nextKey == nil)
    }

    @Test func anUnfinishedChangeComesFirst() throws {
        try makeVault(key: newKey)
        let keys = MemoryKeyStore(key: oldKey, nextKey: newKey)
        try opener(keys).changeKey(to: otherKey)
        #expect(keys.key == otherKey)
        try expectNoteOpens(keys)
    }

    @Test func keysThatDontOpenTheVaultAreKept() throws {
        try makeVault(key: otherKey)
        let keys = MemoryKeyStore(key: oldKey, nextKey: newKey)
        #expect(throws: VaultOpenError.wrongKey) { try opener(keys).open() }
        #expect(throws: VaultOpenError.wrongKey) { try opener(keys).changeKey(to: otherKey) }
        #expect(keys.key == oldKey)
        #expect(keys.nextKey == newKey)
    }

    @Test func signingInBringsBackALostKey() throws {
        try makeVault(key: newKey)
        let keys = MemoryKeyStore()
        #expect(throws: VaultOpenError.missingKey) { try opener(keys).changeKey(to: otherKey) }
        #expect(keys.key == nil)
        try opener(keys).changeKey(to: newKey)
        #expect(keys.key == newKey)
        try expectNoteOpens(keys)
    }
}
