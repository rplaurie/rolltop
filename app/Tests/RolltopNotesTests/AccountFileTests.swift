import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

private final class OldAccount: LegacyAccount {
    let reads = Mutex(0)
    let contents: Data?
    let denied: Bool

    init(_ contents: Data? = nil, denied: Bool = false) {
        self.contents = contents
        self.denied = denied
    }

    func take() throws -> Data? {
        reads.withLock { $0 += 1 }
        if denied { throw MemoryKeyStore.Denied() }
        return contents
    }
}

@Suite struct AccountFileTests {
    private let folder: TemporaryDirectory
    init() throws { folder = try TemporaryDirectory() }
    private var vault: URL { folder.url.appending(path: "vault.sqlite") }
    private var file: URL { folder.url.appending(path: "account") }

    @Test(arguments: [true, false])
    func anUpgradeTakesTheOldAccountOnce(locked: Bool) throws {
        let saved = session("secret token")
        let old = OldAccount(try SavedAccount.data(locked ? SavedAccount.seal(saved, vaultKey: accountKey) : .open(saved)))
        let store = AccountFile(beside: vault, legacy: old)
        let queue = KeychainQueue()
        #expect(try store.load(in: queue) { nil } == nil)
        #expect(old.reads.withLock { $0 } == 0)
        #expect(try store.load(in: queue) { accountKey } == saved)
        let encrypted = try Data(contentsOf: file)
        for text in [saved.name, saved.identity, saved.token, saved.address] {
            #expect(encrypted.range(of: Data(text.utf8)) == nil)
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try store.load(in: queue) { Data(repeating: 1, count: 32) } == nil)
        let next = AccountFile(beside: vault, legacy: old)
        #expect(try next.load(in: queue) { accountKey } == saved)
        try next.delete()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try encrypted.write(to: file)
        #expect(try next.load(in: queue) { accountKey } == nil)
        try next.save(session("second"), vaultKey: accountKey)
        #expect(try next.load(in: queue) { accountKey } == session("second"))
        try encrypted.write(to: file)
        #expect(try next.load(in: queue) { accountKey } == nil)
        try SavedAccount.data(saved).write(to: file)
        #expect(try next.load(in: queue) { accountKey } == nil)
        #expect(old.reads.withLock { $0 } == 1)
    }

    /// From before Rolltop kept the address. Every letter needs it, so the user signs in again.
    @MainActor @Test(arguments: [false, true])
    func anAccountWithoutAnAddressIsSignedOut(isLocked: Bool) async throws {
        let store = AccountFile(beside: vault, legacy: OldAccount())
        let settings = SettingsDomain()
        func launch(_ keys: MemoryKeyStore) async -> (AppModel, AccountModel) {
            let app = AppModel(opener: VaultOpener(vaultURL: vault, keyStore: keys, wrapper: QuickWrapper()))
            let account = AccountModel(app: app, client: FakeClient(), store: store, defaults: settings.defaults)
            await AccountFlow(account: account).openNotes()
            return (app, account)
        }
        let keys = MemoryKeyStore()
        let (before, signedIn) = await launch(keys)
        try await signedIn.signIn(name: "Ada", address: "address", password: "p")
        if isLocked { try await signedIn.turnOnLock(password: "p") }
        let key = try #require(before.openKey)
        before.vault?.close()
        let id = try Data(contentsOf: folder.url.appending(path: "account-state"))
        let old = Data(#"{"name":"Ada","accountId":"id","identity":"identity","token":"token"}"#.utf8)
        try sealSession(vaultKey: key, session: id + old).write(to: file)

        let (app, account) = await launch(keys.relaunched())
        if isLocked { try await account.unlock(password: "p") }
        try await account.restore()
        #expect(account.session == nil && app.notes != nil && account.isLockOn == isLocked)
        // The notes still belong to the same account, so nothing asks about them.
        try await account.signIn(name: "Ada", address: "address", password: "p")
        #expect(account.session == session("signed in") && account.isLockOn == isLocked)
        #expect(try store.load(in: KeychainQueue()) { key } == session("signed in"))
    }

    @MainActor @Test func aDeniedMigrationLeavesTheNotesAlone() async throws {
        let old = OldAccount(denied: true)
        let keys = MemoryKeyStore(key: accountKey)
        let app = AppModel(opener: VaultOpener(vaultURL: vault, keyStore: keys))
        await app.openInBackground()
        let account = AccountModel(app: app, client: FakeClient(), store: AccountFile(beside: vault, legacy: old))
        try await account.restore()
        try await account.restore()
        #expect(account.session == nil && app.notes != nil)
        #expect(keys.key == accountKey && old.reads.withLock { $0 } == 1)
        #expect(keys.operations == ["loadNextKey()", "loadKey()"])
    }

    @MainActor @Test func requestsAtLaunchAndWhileSignedIn() async throws {
        let old = OldAccount()
        let store = AccountFile(beside: vault, legacy: old)
        let client = FakeClient()
        let settings = SettingsDomain()
        func launch(_ keys: MemoryKeyStore) async -> (AppModel, AccountModel) {
            let app = AppModel(opener: VaultOpener(vaultURL: vault, keyStore: keys, wrapper: QuickWrapper()))
            let account = AccountModel(app: app, client: client, store: store, defaults: settings.defaults)
            await AccountFlow(account: account).openNotes()
            return (app, account)
        }
        let first = MemoryKeyStore()
        let (app, account) = await launch(first)
        let launchCalls = ["loadNextKey()", "loadKey()"]
        let change = ["saveNextKey(_:)", "loadNextKey()", "replaceKey(with:)", "loadKey()", "deleteNextKey()"]
        #expect(first.operations == launchCalls + ["saveKey(_:)", "loadKey()"])
        try await account.signIn(name: "Ada", address: "address", password: "p")
        #expect(first.operations == launchCalls + ["saveKey(_:)", "loadKey()"] + change)
        app.vault?.close()

        let updated = first.relaunched()
        let (second, signedIn) = await launch(updated)
        #expect(signedIn.session == session("signed in"))
        try await signedIn.signOut()
        try await signedIn.signIn(name: "Ada", address: "address", password: "p")
        #expect(updated.operations == launchCalls)
        let saved = try Data(contentsOf: file)
        try await signedIn.turnOnLock(password: "p")
        #expect(updated.operations == launchCalls + change)
        #expect(try Data(contentsOf: file) == saved)
        second.vault?.close()

        let locked = updated.relaunched()
        let (third, restored) = await launch(locked)
        #expect(third.lockedName == "Ada" && restored.session == nil)
        try? await restored.unlock(password: "wrong")
        try await restored.unlock(password: "p")
        try await restored.restore()
        #expect(restored.session == session("signed in"))
        try restored.lockNow()
        try await restored.unlock(password: "p")
        try await restored.restore()
        #expect(locked.operations == launchCalls)
        try await restored.turnOffLock(password: "p")
        #expect(try Data(contentsOf: file) == saved)
        try await restored.signOut()
        #expect(locked.operations == launchCalls + ["replaceKey(with:)", "loadKey()"])
        #expect(old.reads.withLock { $0 } == 1)
    }
}
