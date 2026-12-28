import Foundation
import Observation
import RolltopCore

/// The user's account, for the screens to show and change.
///
/// Signing up takes two steps, because nobody can ever show the recovery key again:
/// `startSignUp` makes it, and `finishSignUp` creates the account once the user has saved
/// it. Signing in can also take two, if the notes on this Mac belong to another account:
/// it then fails with `.otherAccount`, and `joinNotes` goes on.
///
/// The methods throw what went wrong. Unless that is `.sessionNotSaved` or
/// `.account(.Unconfirmed)`, the account is as it was.
@MainActor
@Observable
public final class AccountModel {
    /// The signed-in account. The notes on this Mac have its key.
    private(set) var session: AccountSession? {
        didSet { onChange() }
    }
    /// Called when `session` may have changed, and when `isWorking` has.
    @ObservationIgnored var onChange: () -> Void = {}
    /// The 24 words to show, while a sign-up waits for the user to save them.
    public private(set) var recoveryKey: String?
    /// Whether one of the methods is running. Others fail with `.busy` until it's done.
    public private(set) var isWorking = false
    /// Whether cancelling the task of the running method still stops it.
    public private(set) var canCancel = false

    /// The account that the notes on this Mac were last used with, also after signing
    /// out. The id says nothing about the user.
    private static let lastAccountKey = "lastAccountID"
    /// Signed in, but the user hasn't agreed to move the notes yet.
    private var waiting: SignedIn?
    @ObservationIgnored private var signUp: PendingSignUp?
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let client: any AccountClientProtocol
    @ObservationIgnored private let store: any AccountStore
    @ObservationIgnored private let defaults: UserDefaults

    public init(
        app: AppModel,
        client: any AccountClientProtocol = AccountClient(),
        store: any AccountStore = KeychainAccountStore(),
        defaults: UserDefaults = .standard
    ) {
        self.app = app
        self.client = client
        self.store = store
        self.defaults = defaults
    }

    /// The name of the signed-in account as the user typed it, or nil.
    public var signedInName: String? { session?.name }

    /// The name of the account that `.otherAccount` was about.
    public var waitingName: String? { waiting?.session.name }

    /// Whether there are notes here that would leave the account they were last used
    /// with if the user signed up for a new one.
    public var hasNotesOfAnotherAccount: Bool {
        session == nil && defaults.string(forKey: Self.lastAccountKey) != nil && hasNotes
    }

    private var hasNotes: Bool { app.notes?.hasNotes == true }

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
            let vaultKey = try app.vaultKey()
            let signUp = try await cancellable {
                try await client.prepareSignUp(name: name, address: address, password: password, vaultKey: vaultKey)
            } undo: {
                $0.cancel()
            }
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
            try await askOrEnter(cancellable {
                try await client.signIn(name: name, address: address, password: password)
            } undo: {
                end($0.session)
            })
        }
    }

    /// Sets a new password with the 24 words, and signs in.
    public func resetPassword(
        name: String, address: String, recoveryKey: String, newPassword: String
    ) async throws(AccountFailure) {
        try await run {
            try await askOrEnter(client.resetPassword(
                name: name, address: address, recoveryKey: recoveryKey, newPassword: newPassword
            ))
        }
    }

    /// Goes on signing in after `.otherAccount`, and moves the notes to that account.
    public func joinNotes() async throws(AccountFailure) {
        try await run {
            guard let signedIn = waiting else { throw AccountError.SessionEnded }
            waiting = nil
            try await enter(signedIn)
        }
    }

    /// Stops signing in after `.otherAccount`. The notes stay as they are.
    public func cancelSignIn() {
        if let waiting { end(waiting.session) }
        waiting = nil
    }

    private func askOrEnter(_ signedIn: SignedIn) async throws {
        cancelSignIn()
        if let last = defaults.string(forKey: Self.lastAccountKey), last != signedIn.session.accountId, hasNotes {
            waiting = signedIn
            throw AccountFailure.otherAccount
        }
        try await enter(signedIn)
    }

    /// The notes move first and the session is kept last, so whoever is signed in always
    /// has the notes under the account's key.
    private func enter(_ signedIn: SignedIn) async throws {
        // It holds the key that the notes may be about to leave.
        cancelSignUp()
        if let session, session.accountId != signedIn.session.accountId {
            // The notes are about to get another key than this account's, so they must not
            // sync with it any more, also not after a crash.
            do {
                // The notes can't move with this, so don't sign out for nothing.
                if app.notes?.save() == false { throw AccountFailure.unsavedNote }
                try store.delete()
            } catch let failure as AccountFailure {
                end(signedIn.session)
                throw failure
            } catch {
                end(signedIn.session)
                throw AccountFailure.keychain(error.localizedDescription)
            }
            end(session)
            self.session = nil
        }
        do {
            try await app.useVaultKey(signedIn.vaultKey)
        } catch {
            end(signedIn.session)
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
        try await run {
            do {
                try store.delete()
            } catch {
                throw AccountFailure.keychain(error.localizedDescription)
            }
            if let session { end(session) }
            session = nil
        }
    }

    /// Tells the server that a session is over, without waiting for it. Only the token
    /// could use the session, and it's gone, so it's fine if this fails.
    private func end(_ session: AccountSession) {
        Task { [client] in try? await client.signOut(session: session) }
    }

    private func keep(_ session: AccountSession) throws(AccountFailure) {
        self.session = session
        defaults.set(session.accountId, forKey: Self.lastAccountKey)
        do {
            try store.save(session)
        } catch {
            throw .sessionNotSaved(error.localizedDescription)
        }
    }

    /// Runs `work`, which creates or changes nothing that `undo` can't take back if the
    /// task has been cancelled meanwhile.
    private func cancellable<T>(_ work: () async throws -> T, undo: (T) -> Void) async throws -> T {
        canCancel = true
        defer { canCancel = false }
        let result = try await work()
        guard !Task.isCancelled else {
            undo(result)
            throw AccountFailure.cancelled
        }
        return result
    }

    private func run(_ work: () async throws -> Void) async throws(AccountFailure) {
        guard !isWorking else { throw .busy }
        isWorking = true
        onChange()
        defer {
            isWorking = false
            onChange()
        }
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
