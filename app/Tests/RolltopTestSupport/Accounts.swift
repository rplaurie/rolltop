import CryptoKit
import Foundation
import RolltopCore
import RolltopNotes
import Synchronization

/// The vault key of the account that `FakeClient` signs in to.
let accountKey = Data(repeating: 2, count: 32)

func session(_ token: String, accountID: String = "id") -> AccountSession {
    AccountSession(name: "Ada", accountId: accountID, identity: "identity", token: token, address: "12 St James’s Square")
}

/// Of somebody who signed in with a version of Rolltop that didn't keep the address. The identity
/// is that of "Ada Lovelace" at "12 Shady Lane, London", as the core makes it.
func sessionWithoutAddress(_ token: String) -> AccountSession {
    let identity = Data(SHA256.hash(data: Data("adalovelace\u{0}12shadylane,london".utf8))).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return AccountSession(name: "Ada Lovelace", accountId: "id", identity: identity, token: token)
}

func report(
    waiting: UInt32 = 0, tooLarge: [UUID] = [], unreadable: UInt32 = 0, isStorageFull: Bool = false, limit: UInt64? = nil,
    limitGrowsIn seconds: UInt32? = nil, serverIsFull: Bool = false
) -> SyncReport {
    SyncReport(
        status: SyncStatus(waiting: waiting, tooLarge: tooLarge, unreadable: unreadable),
        isStorageFull: isStorageFull,
        storage: limit.map { AccountStorage(used: $0, limit: $0, limitGrowsInSeconds: seconds, serverIsFull: serverIsFull) }
    )
}

func usage(
    stored: UInt64 = 3_400_000, of limit: UInt64 = 14_000_000, serverIsFull: Bool = false,
    letterBytes: UInt64 = 1_200_000, letters: UInt64 = 0
) -> AccountUsage {
    let isGrowing = limit < 100_000_000
    return AccountUsage(
        storage: AccountStorage(used: stored, limit: limit, limitGrowsInSeconds: isGrowing ? 3600 : nil, serverIsFull: serverIsFull),
        storageGrowth: isGrowing ? AccountStorageGrowth(perDay: 1_000_000, upTo: 100_000_000) : nil,
        letterBytes: AccountAllowance(used: letterBytes, limit: limit + 10_000_000),
        letters: AccountAllowance(used: letters, limit: 120)
    )
}

/// Holds up whoever waits, until it opens.
final class Gate: Sendable {
    private let state = Mutex((isOpen: false, waiting: [CheckedContinuation<Void, Never>]()))

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

/// Answers as a test tells it to.
final class FakeClient: AccountClientProtocol, @unchecked Sendable {
    /// Thrown by every method while it is set.
    var error: AccountError?
    var signUp = FakeSignUp()
    private(set) var signUpKey: Data?
    private(set) var ended: [String] = []
    /// Runs in the middle of signing in.
    var duringSignIn: @MainActor () async -> Void = {}
    /// Runs in the middle of preparing a sign-up.
    var duringPrepare: @MainActor () async -> Void = {}
    /// The account that signing in and resetting the password lead to.
    var accountID = "id"
    /// What was typed, in the order of the method's parameters.
    private(set) var typed: [String] = []

    /// The app doesn't wait for the server when a session ends.
    @MainActor
    func waitForEnd() async { try? await wait { !ended.isEmpty } }

    /// Does the work of a sync: it may change the vault, tell the observer, and throw.
    var onSync: @Sendable (Vault, AccountSession, SyncObserver) async throws -> SyncReport = { _, _, _ in report() }
    /// How many syncs have begun.
    let syncs = Mutex(0)

    func sync(vault: Vault, session: AccountSession, observer: SyncObserver) async throws -> SyncReport {
        syncs.withLock { $0 += 1 }
        return try await onSync(vault, session, observer)
    }

    func prepareSignUp(name: String, address: String, password: String, vaultKey: Data) async throws -> PendingSignUp {
        typed = [name, address, password]
        await duringPrepare()
        if let error { throw error }
        signUpKey = vaultKey
        return signUp
    }

    func signIn(name: String, address: String, password: String) async throws -> SignedIn {
        typed = [name, address, password]
        await duringSignIn()
        if let error { throw error }
        return SignedIn(session: session("signed in", accountID: accountID), vaultKey: accountKey)
    }

    func signOut(session: AccountSession) async throws {
        ended.append(session.token)
        if let error { throw error }
    }

    func changePassword(session: AccountSession, current: String, new: String) async throws -> AccountSession {
        typed = [current, new]
        if let error { throw error }
        return RolltopTestSupport.session("changed")
    }

    /// What the account has used. Nil fails with `.UnexpectedAnswer`, as an older server does.
    var usage: AccountUsage? = RolltopTestSupport.usage()
    /// Runs in the middle of asking for it.
    var duringUsage: @MainActor () async -> Void = {}
    /// Whose usage was asked for, by token.
    private(set) var usageAsked: [String] = []

    func usage(session: AccountSession) async throws -> AccountUsage {
        usageAsked.append(session.token)
        let usage = usage
        await duringUsage()
        if let error { throw error }
        guard let usage else { throw AccountError.UnexpectedAnswer }
        return usage
    }

    /// The account's vault key, for turning on the local lock.
    var vaultKey = accountKey
    private(set) var hasForgottenMasterKey = false

    func checkPassword(session: AccountSession, password: String) async throws -> Data {
        typed = [password]
        if let error { throw error }
        return vaultKey
    }

    func forgetMasterKey() { hasForgottenMasterKey = true }

    func resetPassword(name: String, address: String, recoveryKey: String, newPassword: String) async throws -> SignedIn {
        typed = [name, address, recoveryKey, newPassword]
        if let error { throw error }
        return SignedIn(session: session("reset", accountID: accountID), vaultKey: accountKey)
    }
}

/// A sign-up that is ready to finish.
final class FakeSignUp: PendingSignUp, @unchecked Sendable {
    var error: AccountError?
    var words = "twenty four words"
    private(set) var isCancelled = false

    init() { super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { super.init(unsafeFromHandle: handle) }

    override func recoveryKey() throws -> String { words }
    override func cancel() { isCancelled = true }
    /// Runs in the middle of creating the account.
    var duringFinish: @MainActor () async -> Void = {}
    override func finish() async throws -> AccountSession {
        await duringFinish()
        if let error { throw error }
        return session("signed up")
    }
}

/// A live connection on which a test says what happens.
final class FakeLive: LiveConnectionProtocol, Sendable {
    private let updates = AsyncStream.makeStream(of: LiveUpdate.self)
    let checks = Mutex(0)
    let isClosed = Mutex(false)
    private let onClose: @Sendable () -> Void

    init(onClose: @escaping @Sendable () -> Void = {}) { self.onClose = onClose }

    func send(_ update: LiveUpdate) { updates.continuation.yield(update) }
    func next() async -> LiveUpdate? { await updates.stream.first { _ in true } }
    func checkNow() { checks.withLock { $0 += 1 } }
    func close() {
        isClosed.withLock { $0 = true }
        onClose()
        updates.continuation.finish()
    }
}
