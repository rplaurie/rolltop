import Foundation
import RolltopCore
@testable import RolltopNotes
import Testing

private let accountKey = Data(repeating: 2, count: 32)

private func session(_ token: String) -> AccountSession {
    AccountSession(name: "Ada", accountId: "id", identity: "identity", token: token)
}

/// Answers as a test tells it to.
private final class FakeClient: AccountClientProtocol, @unchecked Sendable {
    /// Thrown by every method while it is set.
    var error: AccountError?
    var signUp = FakeSignUp()
    private(set) var signUpKey: Data?
    private(set) var ended: [String] = []
    /// Runs in the middle of signing in.
    var duringSignIn: @MainActor () async -> Void = {}

    func prepareSignUp(name: String, address: String, password: String, vaultKey: Data) async throws -> PendingSignUp {
        if let error { throw error }
        signUpKey = vaultKey
        return signUp
    }

    func signIn(name: String, address: String, password: String) async throws -> SignedIn {
        await duringSignIn()
        if let error { throw error }
        return SignedIn(session: session("signed in"), vaultKey: accountKey)
    }

    func signOut(session: AccountSession) async throws {
        ended.append(session.token)
        if let error { throw error }
    }

    func changePassword(session: AccountSession, current: String, new: String) async throws -> AccountSession {
        if let error { throw error }
        return RolltopNotesTests.session("changed")
    }

    func resetPassword(name: String, address: String, recoveryKey: String, newPassword: String) async throws -> SignedIn {
        if let error { throw error }
        return SignedIn(session: session("reset"), vaultKey: accountKey)
    }
}

private final class FakeSignUp: PendingSignUp, @unchecked Sendable {
    var error: AccountError?
    private(set) var isCancelled = false

    init() { super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { super.init(unsafeFromHandle: handle) }

    override func recoveryKey() throws -> String { "twenty four words" }
    override func cancel() { isCancelled = true }
    override func finish() async throws -> AccountSession {
        if let error { throw error }
        return session("signed up")
    }
}

@MainActor
@Suite struct AccountModelTests {
    private let directory: TemporaryDirectory
    private let keys = MemoryKeyStore()
    private let store = MemoryAccountStore()
    private let client = FakeClient()
    private let app: AppModel
    private let account: AccountModel
    private let localKey: Data

    /// A Mac with one note of its own.
    init() throws {
        directory = try TemporaryDirectory()
        app = AppModel(opener: VaultOpener(vaultURL: directory.url.appending(path: "vault.sqlite"), keyStore: keys))
        app.open()
        account = AccountModel(app: app, client: client, store: store)
        localKey = try #require(keys.key)
        try write("Local note")
    }

    private func write(_ text: String) throws {
        let notes = try #require(app.notes)
        notes.createNote(in: nil)
        notes.edit(try #require(notes.openNoteID), text: text)
        notes.closeNote()
    }

    private func signIn() async throws(AccountFailure) {
        try await account.signIn(name: "Ada", address: "address", password: "password")
    }

    private func startSignUp() async throws(AccountFailure) {
        try await account.startSignUp(name: "Ada", address: "address", password: "password")
    }

    private var titles: [String]? { app.notes?.notes.map(\.title) }

    @Test func signingUpKeepsTheNotesAsTheyAre() async throws {
        let notes = app.notes
        try await startSignUp()
        #expect(account.recoveryKey == "twenty four words")
        #expect(account.signedInName == nil)
        #expect(client.signUpKey == localKey)
        #expect(store.session == nil)

        // The answer gets lost, and the user tries again.
        client.signUp.error = .Unconfirmed
        await #expect(throws: AccountFailure.account(.Unconfirmed)) { try await account.finishSignUp() }
        #expect(account.recoveryKey != nil)
        client.signUp.error = nil
        try await account.finishSignUp()
        #expect(account.signedInName == "Ada")
        #expect(account.recoveryKey == nil)
        #expect(client.signUp.isCancelled)
        #expect(store.session == session("signed up"))
        #expect(app.notes === notes)
        #expect(keys.key == localKey)

        // The next launch remembers it.
        let relaunched = AccountModel(app: app, client: client, store: store)
        #expect(relaunched.signedInName == nil)
        try relaunched.restore()
        #expect(relaunched.signedInName == "Ada")
    }

    @Test func aSignUpThatLostTheNameIsOver() async throws {
        try await startSignUp()
        client.signUp.error = .TakenMeanwhile
        await #expect(throws: AccountFailure.account(.TakenMeanwhile)) { try await account.finishSignUp() }
        #expect(account.recoveryKey == nil)
        #expect(client.signUp.isCancelled)
        await #expect(throws: AccountFailure.account(.SignUpOver)) { try await account.finishSignUp() }
        #expect(account.signedInName == nil)
    }

    @Test func signingInMovesTheNotes() async throws {
        let notes = try #require(app.notes)
        // An open note with text that isn't saved yet.
        notes.createNote(in: nil)
        let open = try #require(notes.openNoteID)
        notes.edit(open, text: "Unsaved text")

        try await signIn()
        #expect(account.signedInName == "Ada")
        #expect(store.session == session("signed in"))
        #expect(keys.key == accountKey)
        #expect(keys.nextKey == nil)
        #expect(app.notes !== notes)
        #expect(app.notes?.openNoteID == open)
        #expect(app.notes?.text == "Unsaved text")
        app.notes?.closeNote()
        #expect(titles.map(Set.init) == ["Local note", "Unsaved text"])

        // The old model can't write to the moved vault.
        notes.edit(open, text: "Too late")
        #expect(!notes.save())

        // Signing in again moves nothing.
        let moved = app.notes
        try await account.signOut()
        try await signIn()
        #expect(app.notes === moved)
    }

    @Test(arguments: [AccountError.WrongPassword, .Connection(message: "offline")])
    func aFailedSignInChangesNothing(error: AccountError) async throws {
        let notes = app.notes
        client.error = error
        await #expect(throws: AccountFailure.account(error)) { try await signIn() }
        #expect(account.signedInName == nil)
        #expect(app.notes === notes)
        #expect(keys.key == localKey)
        #expect(!account.isWorking)
    }

    @Test func aFailedMoveSignsOutAndKeepsTheNotes() async throws {
        // Fails after the vault has changed, when the current key should.
        keys.callsUntilCrash = 6
        await #expect {
            try await signIn()
        } throws: { error in
            if case AccountFailure.vault(.keyStore) = error { true } else { false }
        }
        #expect(keys.hasCrashed)
        #expect(account.signedInName == nil)
        #expect(store.session == nil)
        #expect(client.ended == ["signed in"])

        let relaunched = AppModel(opener: VaultOpener(vaultURL: app.opener.vaultURL, keyStore: keys.relaunched()))
        relaunched.open()
        #expect(relaunched.notes?.notes.map(\.title) == ["Local note"])
        #expect(try relaunched.opener.currentKey() == accountKey)
    }

    @Test func aNoteThatCantBeSavedStopsTheMove() async throws {
        let notes = try #require(app.notes)
        notes.createNote(in: nil)
        let text = String(repeating: "a", count: 2 << 20)
        notes.edit(try #require(notes.openNoteID), text: text)
        await #expect(throws: AccountFailure.unsavedNote) { try await signIn() }
        #expect(app.notes === notes)
        #expect(notes.text == text)
        #expect(keys.key == localKey)
        #expect(client.ended == ["signed in"])
        // The vault is still open.
        notes.edit(try #require(notes.openNoteID), text: "Short")
        #expect(notes.save())
    }

    @Test func signingOutKeepsTheNotesAndTheirKey() async throws {
        try await signIn()
        let notes = app.notes
        client.error = .Connection(message: "offline")
        try await account.signOut()
        #expect(account.signedInName == nil)
        #expect(store.session == nil)
        #expect(client.ended == ["signed in"])
        #expect(app.notes === notes)
        #expect(titles == ["Local note"])
        #expect(keys.key == accountKey)
    }

    @Test func changingThePassword() async throws {
        try await signIn()
        client.error = .WrongPassword
        await #expect(throws: AccountFailure.account(.WrongPassword)) {
            try await account.changePassword(current: "a", new: "b")
        }
        #expect(store.session == session("signed in"))
        client.error = nil
        try await account.changePassword(current: "a", new: "b")
        #expect(store.session == session("changed"))

        // Another Mac changed it.
        client.error = .SessionEnded
        await #expect(throws: AccountFailure.account(.SessionEnded)) {
            try await account.changePassword(current: "a", new: "b")
        }
        #expect(account.signedInName == nil)
        #expect(store.session == nil)
        #expect(titles == ["Local note"])
    }

    @Test func resettingThePasswordSignsIn() async throws {
        try await account.resetPassword(name: "Ada", address: "address", recoveryKey: "words", newPassword: "b")
        #expect(store.session == session("reset"))
        #expect(keys.key == accountKey)
        #expect(titles == ["Local note"])
    }

    @Test func aKeychainThatFails() async throws {
        store.isDenied = true
        await #expect(throws: AccountFailure.sessionNotSaved("Access denied.")) { try await signIn() }
        #expect(account.signedInName == "Ada")
        await #expect(throws: AccountFailure.keychain("Access denied.")) { try await account.signOut() }
        #expect(account.signedInName == "Ada")
        #expect(client.ended.isEmpty)
        #expect(throws: AccountFailure.keychain("Access denied.")) { try account.restore() }
    }

    @Test func oneThingAtATime() async throws {
        var second: AccountFailure?
        client.duringSignIn = { [account] in
            do throws(AccountFailure) {
                try await account.signOut()
            } catch {
                second = error
            }
        }
        try await signIn()
        #expect(second == .busy)
        #expect(account.signedInName == "Ada")
    }

    @Test func withoutNotesThereIsNoSignUp() async throws {
        let empty = MemoryKeyStore()
        let app = AppModel(opener: VaultOpener(vaultURL: app.opener.vaultURL, keyStore: empty))
        app.open()
        let account = AccountModel(app: app, client: client, store: store)
        await #expect(throws: AccountFailure.vault(.missingKey)) {
            try await account.startSignUp(name: "Ada", address: "address", password: "password")
        }
        #expect(client.signUpKey == nil)
    }

    @Test func aSavedAccountReadsBack() throws {
        let saved = session("token")
        #expect(SavedAccount.session(try SavedAccount.data(saved)) == saved)
        #expect(SavedAccount.session(Data("nonsense".utf8)) == nil)
    }

    /// The real client, through the Rust core, with nothing at the other end.
    @Test func theRealClientReportsAMissingServer() async throws {
        let client = try AccountClient.withServer(url: "http://127.0.0.1:1")
        let account = AccountModel(app: app, client: client, store: store)
        do throws(AccountFailure) {
            try await account.startSignUp(name: "Ada Lovelace", address: "12 St James’s Square", password: "p")
            Issue.record("There is no server.")
        } catch {
            guard case .account(.Connection) = error else { throw error }
        }
    }
}
