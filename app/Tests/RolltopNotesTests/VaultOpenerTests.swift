import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@Suite struct VaultOpenerTests {
    private let directory: TemporaryDirectory
    private let url: URL

    init() throws {
        directory = try TemporaryDirectory()
        url = directory.url.appending(path: "Rolltop/vault.sqlite")
    }

    private func opener(_ keys: MemoryKeyStore) -> VaultOpener { VaultOpener(vaultURL: url, keyStore: keys) }

    /// Makes a vault holding one note, then closes it.
    private func makeVault(_ keys: MemoryKeyStore) throws {
        _ = try opener(keys).open().createNote(parentId: nil, title: "Kept", body: "Kept")
    }

    @Test func firstLaunchMakesAKeyAndAVault() throws {
        let keys = MemoryKeyStore()
        try makeVault(keys)
        #expect(keys.key?.count == 32)
        #expect(keys.saves == 1)

        // The next launch uses the same key.
        #expect(try opener(keys).open().children(parentId: nil).map(\.title) == ["Kept"])
        #expect(keys.saves == 1)

        let other = MemoryKeyStore()
        _ = try VaultOpener(vaultURL: directory.url.appending(path: "other.sqlite"), keyStore: other).open()
        #expect(other.key != keys.key)
    }

    @Test func missingKeyLeavesTheVaultAlone() throws {
        let keys = MemoryKeyStore()
        try makeVault(keys)
        let before = try Data(contentsOf: url)

        let empty = MemoryKeyStore()
        #expect(throws: VaultOpenError.missingKey) { try opener(empty).open() }
        #expect(empty.key == nil)
        #expect(try Data(contentsOf: url) == before)
        #expect(try opener(keys).open().children(parentId: nil).count == 1)
    }

    @Test(arguments: [32, 16])
    func wrongKeyLeavesTheVaultAndKeyAlone(length: Int) throws {
        let keys = MemoryKeyStore()
        try makeVault(keys)

        let wrong = MemoryKeyStore(key: Data(repeating: 7, count: length))
        #expect(throws: VaultOpenError.wrongKey) { try opener(wrong).open() }
        #expect(wrong.key == Data(repeating: 7, count: length))
        #expect(wrong.saves == 0)
        #expect(try opener(keys).open().children(parentId: nil).count == 1)
    }

    @Test func anUnreadableKeyStoreMakesNothing() {
        let keys = MemoryKeyStore()
        keys.isDenied = true
        #expect(throws: VaultOpenError.keyStore("Access denied.")) { try opener(keys).open() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aFileThatIsNotAVaultIsKept() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data(repeating: 65, count: 5000)
        try contents.write(to: url)
        #expect {
            try opener(MemoryKeyStore(key: Data(repeating: 1, count: 32))).open()
        } throws: { error in
            if case VaultOpenError.storage = error { true } else { false }
        }
        #expect(try Data(contentsOf: url) == contents)
    }

    @MainActor
    @Test func theAppCanRetry() throws {
        let keys = MemoryKeyStore()
        keys.isDenied = true
        let app = AppModel(opener: opener(keys))
        app.open()
        #expect(app.notes == nil)
        guard case .failed(.keyStore) = app.state else { return #expect(Bool(false), "expected a failure") }

        keys.isDenied = false
        app.open()
        let notes = try #require(app.notes)
        app.open()
        #expect(app.notes === notes)
    }

    @MainActor
    @Test func theAppOpensInTheBackground() async throws {
        let keys = MemoryKeyStore()
        keys.isDenied = true
        let app = AppModel(opener: opener(keys))
        await app.openInBackground()
        guard case .failed(.keyStore) = app.state else { return #expect(Bool(false), "expected a failure") }

        keys.isDenied = false
        // A second one while the first still runs doesn't open the vault again.
        async let first: Void = app.openInBackground()
        async let second: Void = app.openInBackground()
        _ = await (first, second)
        let notes = try #require(app.notes)
        await app.openInBackground()
        #expect(app.notes === notes)
    }
}
