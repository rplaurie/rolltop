import Foundation
import RolltopCore
import RolltopNotes

/// The vault key of the account that `FakeClient` signs in to.
let accountKey = Data(repeating: 2, count: 32)

func session(_ token: String, accountID: String = "id") -> AccountSession {
    AccountSession(name: "Ada", accountId: accountID, identity: "identity", token: token)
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
    func waitForEnd() async {
        for _ in 0..<200 where ended.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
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
