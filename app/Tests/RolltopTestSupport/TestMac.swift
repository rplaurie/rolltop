import Foundation
import RolltopCore
@testable import RolltopNotes

/// A Mac with an empty vault of its own, and stand-ins for its Keychain and the server.
@MainActor
final class TestMac {
    struct NotesAreLocked: Error {}

    private let directory: TemporaryDirectory
    private let settings: SettingsDomain
    var defaults: UserDefaults { settings.defaults }
    let keys: MemoryKeyStore
    let store: MemoryAccountStore
    let enclave: FakeEnclave
    let touchIDStore: MemoryTouchIDStore
    let client: FakeClient
    let app: AppModel
    let flow: AccountFlow
    /// Set this before `sync`, `letters` or `composer` is used, like the next three.
    var scheduler: any Scheduler = TaskScheduler()
    /// How much longer than usual `sync` and `letters` wait.
    var jitter = 1.0...1.0
    /// The time for `letters`.
    var now: () -> Date = { .now }
    /// Opens a live connection.
    var connect: (AccountSession) -> (any LiveConnectionProtocol)? = { _ in nil }
    let mail = FakeLetters()
    /// Gives the letters of a session. Set this before `letters` is used.
    lazy var makeLetters: (Vault, AccountSession) -> (any LettersProtocol)? = { [mail] _, _ in mail }
    /// What the app connects when it launches. Nothing syncs, and no letters are exchanged,
    /// until a test uses one of them.
    private lazy var models = {
        let letters = LettersModel(
            app: app, account: flow.account, make: makeLetters,
            scheduler: scheduler, defaults: settings.defaults, jitter: jitter, now: now
        )
        let composers = LetterComposers(app: app, letters: letters, scheduler: scheduler)
        let sync = SyncModel(
            app: app, account: flow.account, client: clientInUse, connect: connect, scheduler: scheduler, jitter: jitter
        )
        flow.letters = letters
        AccountEvents.connect(app: app, account: flow.account, sync: sync, letters: letters, composers: composers)
        return (sync: sync, letters: letters, composers: composers)
    }()
    var sync: SyncModel { models.sync }
    var letters: LettersModel { models.letters }
    var composers: LetterComposers { models.composers }
    /// The first window's.
    var composer: LetterComposer { composers.first }
    private let clientInUse: any AccountClientProtocol
    private let wrapper: any PasswordWrapper

    /// Uses `client` for the server, or the stand-in. `wrapper` is for the local lock.
    convenience init(client: (any AccountClientProtocol)? = nil, wrapper: any PasswordWrapper = QuickWrapper(isSalted: true)) throws {
        try self.init(
            directory: TemporaryDirectory(), settings: SettingsDomain(), keys: MemoryKeyStore(),
            store: MemoryAccountStore(), enclave: FakeEnclave(), touchIDStore: MemoryTouchIDStore(), fake: FakeClient(), client: client, wrapper: wrapper
        )
    }

    /// A Mac with a copy of the vault at `path`. `contents` can make up some of what is in it.
    convenience init(copying path: String, key: Data, contents: ((Vault) -> any VaultProtocol)? = nil) throws {
        let directory = try TemporaryDirectory()
        try FileManager.default.copyItem(atPath: path, toPath: directory.url.appending(path: "vault.sqlite").path)
        try self.init(
            directory: directory, settings: SettingsDomain(), keys: MemoryKeyStore(key: key),
            store: MemoryAccountStore(), enclave: FakeEnclave(), touchIDStore: MemoryTouchIDStore(), fake: FakeClient(), client: nil,
            wrapper: QuickWrapper(), contents: contents
        )
    }

    /// The same Mac after the app has quit or crashed, and has been opened again.
    func relaunched() async throws -> TestMac {
        app.vault?.close()
        let store = MemoryAccountStore()
        store.account = self.store.account
        let isFake = clientInUse is FakeClient
        let mac = try TestMac(
            directory: directory, settings: settings, keys: keys.relaunched(), store: store,
            enclave: enclave.relaunched(), touchIDStore: MemoryTouchIDStore(copy: touchIDStore.copy), fake: client,
            client: isFake ? nil : clientInUse, wrapper: wrapper
        )
        await mac.flow.restore()
        return mac
    }

    private init(
        directory: TemporaryDirectory, settings: SettingsDomain, keys: MemoryKeyStore, store: MemoryAccountStore,
        enclave: FakeEnclave, touchIDStore: MemoryTouchIDStore, fake: FakeClient, client: (any AccountClientProtocol)?, wrapper: any PasswordWrapper,
        contents: ((Vault) -> any VaultProtocol)? = nil
    ) throws {
        self.directory = directory
        self.settings = settings
        self.keys = keys
        self.store = store
        self.enclave = enclave
        self.touchIDStore = touchIDStore
        self.client = fake
        self.wrapper = wrapper
        app = AppModel(opener: VaultOpener(
            vaultURL: directory.url.appending(path: "vault.sqlite"), keyStore: keys, wrapper: wrapper
        ), touchID: TouchIDUnlock(enclave: enclave, store: touchIDStore))
        if let contents { app.contents = contents }
        app.open()
        clientInUse = client ?? fake
        flow = AccountFlow(account: AccountModel(
            app: app, client: clientInUse, store: store, defaults: settings.defaults
        ))
    }

    func write(_ text: String) throws {
        guard let notes = app.notes else { throw NotesAreLocked() }
        notes.createNote(in: nil)
        if let note = notes.openNoteID { notes.edit(note, text: text) }
        notes.closeNote()
    }

    /// Unlocks the notes, and waits until it is known who is signed in.
    func unlock(password: String) async -> String? {
        let failure = await flow.unlock(password: password)
        if failure == nil { await flow.restore() }
        return failure
    }

    /// The same with Touch ID.
    func unlockWithTouchID() async -> String? {
        let failure = await flow.unlockWithTouchID()
        if failure == nil { await flow.restore() }
        return failure
    }

    /// Waits for what the last `submit` began.
    func waitUntilIdle() async { try? await wait { !flow.isWorking } }

    func wait(until condition: () -> Bool, file: String = #fileID, line: Int = #line) async throws {
        try await RolltopTestSupport.wait(until: condition, file: file, line: line)
    }
}

/// What ends a session, or the use of its vault.
enum SessionEnd: CaseIterable {
    case signOut, lock, otherAccount

    /// Needs a Mac that is signed in with the lock on.
    @MainActor
    func happen(on mac: TestMac) async throws {
        let account = mac.flow.account
        switch self {
        case .signOut: try await account.signOut()
        case .lock: try account.lockNow()
        case .otherAccount:
            try await account.signOut()
            mac.client.accountID = "other"
            try await account.signIn(name: "Ben", address: "address", password: "password")
        }
    }
}
