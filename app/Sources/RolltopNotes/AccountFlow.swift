import Foundation
import Observation
import RolltopCore

/// What the account window shows: one screen at a time, what the user has typed, and
/// what went wrong. It goes through signing up, signing in and the rest step by step.
@MainActor
@Observable
public final class AccountFlow {
    public enum Screen: Hashable, Sendable {
        /// Signing up goes through these in order. The account exists after the last.
        case signUp, recoveryKey, confirmation
        case signIn
        /// "Forgot password".
        case resetPassword
        /// Asks whether the notes here may join an account they weren't in.
        case otherNotes
        case changePassword
        case signOut
        /// The local lock.
        case turnOnLock, turnOffLock, turnOnTouchID
        case done(Outcome)
    }

    public enum Outcome: Sendable {
        case signedUp, signedIn, passwordReset, passwordChanged, signedOut, lockOn, lockOff, touchIDOn
    }

    public enum Field: Hashable, Sendable {
        case name, address
        /// The one the account has now.
        case password
        case newPassword, repeatedPassword
        case recoveryKey
        /// An index in `wordPositions`.
        case word(Int)
    }

    /// What to ask before the user leaves something unfinished.
    public struct Question: Equatable, Sendable {
        public let title: String
        public let message: String
    }

    /// Fewest characters in a new password. The Rust core checks it.
    public static let newPasswordMinimum = Int(newPasswordMinChars())

    public let account: AccountModel
    /// For Settings.
    public let usage: UsageModel
    /// For turning off letters while signing out.
    public weak var letters: LettersModel?
    /// Nil while the window is closed.
    public private(set) var screen: Screen?

    public var name = ""
    public var address = ""
    public var password = ""
    public var newPassword = ""
    public var repeatedPassword = ""
    public var recoveryKey = ""
    /// The words of the recovery key that the user types to confirm that they saved it.
    public var words: [String] = []
    /// Which words those are, counted from 1.
    public private(set) var wordPositions: [Int] = []

    /// Whether signing out also turns off letters on this Mac. That takes the password.
    public var turnsOffLetters = false

    public private(set) var failure: String?
    /// The field that `failure` is about, if it's about one.
    public private(set) var failedField: Field?
    /// Goes up with every failure, also if it's the same one again.
    public private(set) var failureCount = 0
    /// Why it isn't known who is signed in.
    public private(set) var restoreFailure: String?
    /// Whether the Keychain is taking a while to open the notes or to say who is signed in. False
    /// if it answers at once, so that nothing flickers.
    public private(set) var isKeychainSlow = false
    /// How long that is.
    static let slowDelay: Duration = .milliseconds(300)

    private var task: Task<Void, Never>?
    @ObservationIgnored private var isOpeningNotes = false
    /// How many answers from the Keychain `isKeychainSlow` is about.
    @ObservationIgnored private var awaitedAnswers = 0
    @ObservationIgnored private var slowTimer: (any ScheduledAction)?
    @ObservationIgnored private let scheduler: any Scheduler
    /// The server may have created the account without the app hearing of it.
    private var accountMayExist = false
    /// Whether the last thing done has changed the lock, and so turned off Touch ID.
    public private(set) var hasTurnedOffTouchID = false
    /// Where joining the notes leads.
    public private(set) var outcomeOfJoining = Outcome.signedIn

    public init(account: AccountModel, scheduler: any Scheduler = TaskScheduler()) {
        self.account = account
        usage = UsageModel(account: account)
        self.scheduler = scheduler
    }

    public var isWorking: Bool { task != nil }

    /// The words of the new recovery key, while signing up.
    public var recoveryWords: [String] {
        account.recoveryKey?.split(separator: " ").map(String.init) ?? []
    }

    /// Opens the notes and then reads who is signed in. Call it at launch, or again if the notes
    /// couldn't be opened.
    public func openNotes() async {
        guard !isOpeningNotes else { return }
        isOpeningNotes = true
        defer { isOpeningNotes = false }
        await noticingDelay { await account.openNotes() }
        // The session may be sealed with a key that couldn't be read before.
        if account.signedInName == nil { await restore() }
    }

    /// Reads who is signed in. Call it again after `restoreFailure`.
    public func restore() async { await startRestoring().value }

    /// Everything that needs to know who is signed in goes through this. The account waits for
    /// it from now on, so there is no need to.
    @discardableResult
    private func startRestoring() -> Task<Void, Never> {
        let restoring = account.startRestoring()
        return Task {
            switch await noticingDelay({ await restoring.value }) {
            case .done: restoreFailure = nil
            case .failed(let failure): restoreFailure = failure.message
            // What came in between knows better.
            case .superseded: break
            }
        }
    }

    /// Opens locked notes, and starts to read who is signed in. Returns why it didn't work, or nil
    /// as soon as the notes are open.
    public func unlock(password: String) async -> String? {
        do {
            try await account.unlock(password: password)
        } catch {
            return error.message
        }
        startRestoring()
        return nil
    }

    /// Opens locked notes with Touch ID, as `unlock` does. Returns why it didn't work, or nil
    /// if there is nothing to say.
    public func unlockWithTouchID() async -> String? {
        do {
            try await account.unlockWithTouchID()
        } catch .touchID(.superseded) {
            return nil
        } catch {
            return error.message
        }
        startRestoring()
        return nil
    }

    /// Sets `isKeychainSlow` if `answer` takes longer than a moment.
    private func noticingDelay<T: Sendable>(_ answer: () async -> T) async -> T {
        awaitedAnswers += 1
        if awaitedAnswers == 1 {
            slowTimer = scheduler.schedule(after: Self.slowDelay) { [weak self] in self?.isKeychainSlow = true }
        }
        defer {
            awaitedAnswers -= 1
            if awaitedAnswers == 0 {
                slowTimer?.cancel()
                slowTimer = nil
                if isKeychainSlow { isKeychainSlow = false }
            }
        }
        return await answer()
    }

    // MARK: Moving between screens

    /// Starts something from Settings or the menu. An unfinished sign-up stays.
    public func open(_ screen: Screen) {
        guard !isWorking, account.recoveryKey == nil, self.screen != .otherNotes, self.screen != screen else { return }
        // Everything else needs the notes or the session.
        guard account.lockedName == nil || screen == .signIn || screen == .resetPassword else { return }
        clear()
        // Signing in again, after another Mac has ended the session, or instead of unlocking.
        if screen == .signIn || screen == .resetPassword { name = account.signedInName ?? account.lockedName ?? "" }
        self.screen = screen
    }

    /// Goes to a related screen, such as "Forgot password", with the same name and address.
    public func change(to screen: Screen) {
        guard !isWorking else { return }
        clearFailure()
        clearPasswords()
        self.screen = screen
    }

    /// Shows the recovery key again before the user confirms that they saved it.
    public func showRecoveryKeyAgain() {
        guard !isWorking, screen == .confirmation else { return }
        clearFailure()
        screen = .recoveryKey
    }

    /// Whether the window can close now. Not while something is changing.
    public var canStop: Bool { !isWorking || account.canCancel }

    /// What to ask before closing the window or quitting. Nil if nothing would be lost.
    public var stopQuestion: Question? {
        guard screen == .recoveryKey || screen == .confirmation else { return nil }
        if accountMayExist || isWorking {
            return Question(
                title: "Your account may or may not exist",
                message: "The server hasn’t confirmed it yet. Keep your recovery key. To find out, sign in later with the same name, address and password."
            )
        }
        return Question(
            title: "Stop signing up?",
            message: "Your account hasn’t been created. If you stop now, the recovery key you’ve just seen is of no use, so throw it away."
        )
    }

    /// Forgets everything that was typed, and the recovery key. Call it when the window
    /// closes, if `canStop`.
    public func stop() {
        guard canStop else { return }
        task?.cancel()
        task = nil
        account.cancelSignUp()
        account.cancelSignIn()
        clear()
        screen = nil
    }

    // MARK: Going on

    /// Does what the screen's main button says.
    public func submit() {
        guard !isWorking, let screen else { return }
        clearFailure()
        switch screen {
        case .signUp:
            guard isNewPasswordRepeated() else { return }
            run(then: .recoveryKey) { [self] () async throws(AccountFailure) in
                try await account.startSignUp(name: name, address: address, password: newPassword)
                clearPasswords()
                wordPositions = Array((1...max(recoveryWords.count, 1)).shuffled().prefix(3)).sorted()
                words = wordPositions.map { _ in "" }
            }
        case .recoveryKey:
            self.screen = .confirmation
        case .confirmation:
            guard areWordsRight() else { return }
            run(then: .done(.signedUp)) { [self] () async throws(AccountFailure) in try await account.finishSignUp() }
        case .signIn:
            guard isPasswordTyped() else { return }
            outcomeOfJoining = .signedIn
            run(then: .done(.signedIn)) { [self] () async throws(AccountFailure) in
                try await account.signIn(name: name, address: address, password: password)
            }
        case .resetPassword:
            guard isNewPasswordRepeated() else { return }
            outcomeOfJoining = .passwordReset
            // The numbers and dots may have come along from a numbered list.
            let words = String(recoveryKey.map { $0.isLetter ? $0 : " " })
            run(then: .done(.passwordReset)) { [self] () async throws(AccountFailure) in
                try await account.resetPassword(name: name, address: address, recoveryKey: words, newPassword: newPassword)
            }
        case .otherNotes:
            run(then: .done(outcomeOfJoining)) { [self] () async throws(AccountFailure) in try await account.joinNotes() }
        case .changePassword:
            guard isPasswordTyped(), isNewPasswordRepeated() else { return }
            run(then: .done(.passwordChanged)) { [self] () async throws(AccountFailure) in
                try await account.changePassword(current: password, new: newPassword)
            }
        case .signOut:
            guard !turnsOffLetters || isPasswordTyped() else { return }
            run(then: .done(.signedOut)) { [self] () async throws(AccountFailure) in
                if turnsOffLetters { try await turnOffLetters() }
                try await account.signOut()
            }
        case .turnOnLock:
            guard isPasswordTyped() else { return }
            run(then: .done(.lockOn)) { [self] () async throws(AccountFailure) in try await account.turnOnLock(password: password) }
        case .turnOffLock:
            guard isPasswordTyped() else { return }
            run(then: .done(.lockOff)) { [self] () async throws(AccountFailure) in try await account.turnOffLock(password: password) }
        case .turnOnTouchID:
            guard isPasswordTyped() else { return }
            run(then: .done(.touchIDOn)) { [self] () async throws(AccountFailure) in try await account.turnOnTouchID(password: password) }
        case .done:
            break
        }
    }

    private func turnOffLetters() async throws(AccountFailure) {
        do {
            try await letters?.turnOffHere(password: password)
        } catch {
            throw .letters(error)
        }
    }

    private func run(then next: Screen, _ work: @escaping () async throws(AccountFailure) -> Void) {
        let hadTouchID = account.isTouchIDOn
        task = Task {
            var failure: AccountFailure?
            do throws(AccountFailure) {
                try await work()
            } catch {
                failure = error
            }
            // The window has closed, and may be open again with something else.
            guard !Task.isCancelled else { return }
            task = nil
            // Without a lock there is nothing to open with it.
            hasTurnedOffTouchID = hadTouchID && !account.isTouchIDOn && account.isLockOn
            switch failure {
            case nil:
                finish(at: next)
            case .sessionNotSaved, .lockNotChanged, .lockNotChecked:
                // It worked, apart from this.
                finish(at: next)
                fail(failure?.message ?? "")
            case let failure?:
                show(failure)
            }
        }
    }

    private func finish(at next: Screen) {
        if case .done = next { clear() }
        screen = next
    }

    // MARK: Checking what was typed

    private func isPasswordTyped() -> Bool {
        if password.isEmpty { fail("Type your password.", in: .password) }
        return !password.isEmpty
    }

    private func isNewPasswordRepeated() -> Bool {
        if newPassword != repeatedPassword { fail("The two passwords are different. Type the same one twice.", in: .repeatedPassword) }
        return newPassword == repeatedPassword
    }

    private func areWordsRight() -> Bool {
        for (index, position) in wordPositions.enumerated() {
            let typed = words[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if typed != recoveryWords[position - 1] {
                fail("Word \(position) is different. Check it against what you saved.", in: .word(index))
                return false
            }
        }
        return true
    }

    // MARK: Failures

    private func show(_ failure: AccountFailure) {
        switch (screen, failure) {
        case (_, .cancelled):
            break
        case (_, .otherAccount):
            screen = .otherNotes
        case (_, .account(.TakenMeanwhile)):
            accountMayExist = false
            screen = .signUp
            fail(failure.message, in: .name)
        case (.confirmation, .account(.Unconfirmed)):
            accountMayExist = true
            fail("The connection was lost, so your account may or may not have been created. Keep your recovery key, and try again when you’re online.")
        case (.confirmation, _):
            accountMayExist = false
            fail("Your account wasn’t created. \(failure.message) You can try again with the same recovery key. If you stop now, those words are of no use.")
        case (.signOut, .letters(.WrongPassword)):
            fail(failure.message, in: .password)
        case (.changePassword, .account(.WrongPassword)):
            fail("The current password is wrong.", in: .password)
        case (.turnOnLock, .account(.WrongPassword)), (.turnOffLock, .vault(.wrongPassword)),
             (.turnOnTouchID, .vault(.wrongPassword)):
            fail(VaultOpenError.wrongPassword(name: "").message, in: .password)
        case (.changePassword, .account(.SessionEnded)):
            clearPasswords()
            screen = .signIn
            fail(failure.message)
        case (.resetPassword, .vault), (.resetPassword, .unsavedNote):
            clearPasswords()
            screen = .signIn
            fail("Your new password is set, but you aren’t signed in. \(failure.message)")
        case (.otherNotes, _):
            clearPasswords()
            screen = .signIn
            fail(failure.message)
        default:
            fail(failure.message, in: field(of: failure))
        }
    }

    private func field(of failure: AccountFailure) -> Field? {
        guard case .account(let error) = failure else { return nil }
        switch error {
        case .TooShort(let field, _), .TooLong(let field, _), .UnsupportedCharacter(let field):
            return field == .name ? .name : .address
        case .PasswordTooShort: return .newPassword
        case .RecoveryKeyWordCount, .RecoveryKeyUnknownWord, .RecoveryKeyMistyped, .WrongRecoveryKey: return .recoveryKey
        case .IdentityTaken: return .name
        case .WrongPassword: return .password
        default: return nil
        }
    }

    private func fail(_ message: String, in field: Field? = nil) {
        failure = message
        failedField = field
        failureCount += 1
    }

    // MARK: Forgetting

    private func clear() {
        clearFailure()
        clearPasswords()
        name = ""
        address = ""
        words = []
        wordPositions = []
        accountMayExist = false
        turnsOffLetters = false
    }

    private func clearPasswords() {
        password = ""
        newPassword = ""
        repeatedPassword = ""
        recoveryKey = ""
    }

    private func clearFailure() {
        failure = nil
        failedField = nil
    }
}
