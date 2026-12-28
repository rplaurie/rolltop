import Foundation
import Observation
import RolltopCore

/// The user's account, for the screens to show and change.
///
/// Signing up takes two steps, because nobody can ever show the recovery key again:
/// `startSignUp` makes it, and `finishSignUp` creates the account once the user has saved
/// it. The methods throw what went wrong. Unless that is `.sessionNotSaved` or
/// `.account(.Unconfirmed)`, the account is as it was.
@MainActor
@Observable
public final class AccountModel {
    private var session: AccountSession?
    /// The 24 words to show, while a sign-up waits for the user to save them.
    public private(set) var recoveryKey: String?
    /// Whether one of the methods is running. Others fail with `.busy` until it's done.
    public private(set) var isWorking = false

    @ObservationIgnored private var signUp: PendingSignUp?
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let client: any AccountClientProtocol
    @ObservationIgnored private let store: any AccountStore

    public init(
        app: AppModel,
        client: any AccountClientProtocol = AccountClient(),
        store: any AccountStore = KeychainAccountStore()
    ) {
        self.app = app
        self.client = client
        self.store = store
    }

    /// The name of the signed-in account as the user typed it, or nil.
    public var signedInName: String? { session?.name }

    /// Reads who is signed in. Call it once, at launch.
    public func restore() throws(AccountFailure) {
        do {
            session = try store.load()
        } catch {
            throw .keychain(error.localizedDescription)
        }
    }

    // MARK: Signing up

    /// Checks that the name and address are free, and sets `recoveryKey`. Nothing exists
    /// on the server yet.
    public func startSignUp(name: String, address: String, password: String) async throws(AccountFailure) {
        try await run {
            cancelSignUp()
            let signUp = try await client.prepareSignUp(
                name: name, address: address, password: password, vaultKey: try app.vaultKey()
            )
            recoveryKey = try signUp.recoveryKey()
            self.signUp = signUp
        }
    }

    /// Creates the account and signs in. The notes stay as they are.
    ///
    /// While `recoveryKey` is still set after an error, this can be called again. After
    /// `.account(.Unconfirmed)` the account may exist, and trying again finds out.
    public func finishSignUp() async throws(AccountFailure) {
        try await run {
            guard let signUp else { throw AccountError.SignUpOver }
            do {
                let session = try await signUp.finish()
                cancelSignUp()
                try keep(session)
            } catch AccountError.TakenMeanwhile {
                cancelSignUp()
                throw AccountError.TakenMeanwhile
            }
        }
    }

    /// Forgets the recovery key and the password. Creates nothing.
    public func cancelSignUp() {
        signUp?.cancel()
        signUp = nil
        recoveryKey = nil
    }

    // MARK: Signing in and out

    /// Signs in and moves the notes on this Mac to the account's key.
    public func signIn(name: String, address: String, password: String) async throws(AccountFailure) {
        try await run {
            try await enter(client.signIn(name: name, address: address, password: password))
        }
    }

    /// Sets a new password with the 24 words, and signs in.
    public func resetPassword(
        name: String, address: String, recoveryKey: String, newPassword: String
    ) async throws(AccountFailure) {
        try await run {
            try await enter(client.resetPassword(
                name: name, address: address, recoveryKey: recoveryKey, newPassword: newPassword
            ))
        }
    }

    /// The notes move first and the session is kept last, so whoever is signed in always
    /// has the notes under the account's key.
    private func enter(_ signedIn: SignedIn) async throws {
        // It holds the key that the notes may be about to leave.
        cancelSignUp()
        do {
            try await app.useVaultKey(signedIn.vaultKey)
        } catch {
            try? await client.signOut(session: signedIn.session)
            throw error
        }
        try keep(signedIn.session)
    }

    /// Changes the password. Signs out the user's other Macs.
    public func changePassword(current: String, new: String) async throws(AccountFailure) {
        try await run {
            guard let session else { throw AccountError.SessionEnded }
            do {
                try keep(await client.changePassword(session: session, current: current, new: new))
            } catch AccountError.SessionEnded {
                // It is of no use any more. If the store can't delete it, the next
                // launch gets here again.
                self.session = nil
                try? store.delete()
                throw AccountError.SessionEnded
            }
        }
    }

    /// Signs out on this Mac, also without a connection. The notes and their key stay.
    public func signOut() async throws(AccountFailure) {
        let ended = session
        try await run {
            do {
                try store.delete()
            } catch {
                throw AccountFailure.keychain(error.localizedDescription)
            }
            session = nil
        }
        // Only the token could use the session, and it's gone, so it's fine if this fails.
        if let ended { try? await client.signOut(session: ended) }
    }

    private func keep(_ session: AccountSession) throws(AccountFailure) {
        self.session = session
        do {
            try store.save(session)
        } catch {
            throw .sessionNotSaved(error.localizedDescription)
        }
    }

    private func run(_ work: () async throws -> Void) async throws(AccountFailure) {
        guard !isWorking else { throw .busy }
        isWorking = true
        defer { isWorking = false }
        do {
            try await work()
        } catch let failure as AccountFailure {
            throw failure
        } catch let error as AccountError {
            throw .account(error)
        } catch {
            throw .account(.UnexpectedAnswer)
        }
    }
}
