import Foundation
import RolltopCore

/// Why something with the account failed, with a message for the user.
public enum AccountFailure: Error, Equatable {
    case account(AccountError)
    /// The notes on this Mac couldn't be opened or moved to the account's key. They are
    /// all still there.
    case vault(VaultOpenError)
    /// The open note has changes that can't be saved, so the notes couldn't be moved.
    case unsavedNote
    /// The user is signed in, but only until the app quits.
    case sessionNotSaved(String)
    /// The Keychain failed, and nothing changed.
    case keychain(String)
    /// It worked, but the local lock still takes the password from before.
    case lockNotChanged(String)
    /// It worked, and the Keychain has taken the key with this change to the local lock, but the
    /// key couldn't be read back.
    case lockNotChecked(LockChange, String)
    /// The lock couldn't be turned off, so the user is still signed in.
    case lockStillOn(String)
    /// Signing out has turned off the lock, but the user is still signed in.
    case onlyLockTurnedOff(String)
    /// The account's notes have another key than the ones here, so its recovery key couldn't
    /// open a lock.
    case otherKey
    /// Something else with the account is still going on.
    case busy
    /// The notes on this Mac belong to another account than the one that the user is
    /// signing in to. `AccountModel.joinNotes` goes on, and `cancelSignIn` doesn't.
    case otherAccount
    /// The task was cancelled, and nothing changed.
    case cancelled
    /// Letters couldn't be turned off, so the user is still signed in.
    case letters(LettersError)
    /// Touch ID didn't unlock the notes, or couldn't be turned on or off.
    case touchID(TouchIDFailure)

    public enum LockChange: Sendable {
        case on, off, password
    }

    public var message: String {
        switch self {
        case .account(let error): Self.message(for: error)
        case .vault(let error): error.message
        case .unsavedNote: "The open note has changes that couldn’t be saved. Save or discard them, then try again."
        case .sessionNotSaved(let reason):
            "You’re signed in, but this couldn’t be saved in your Keychain, so you’ll have to sign in again the next time you open Rolltop. \(reason)"
        case .keychain(let reason): "Rolltop can’t use the “Rolltop account” item in your Keychain. \(reason)"
        case .lockNotChanged(let reason):
            "This worked, but on this Mac, your notes still unlock with the password from before. To change that, sign in again. \(reason)"
        case .lockNotChecked(.on, let reason):
            "The lock was turned on, but Rolltop couldn’t check that in your Keychain. To be sure, quit Rolltop and see whether it asks for your password when you open it again. \(reason)"
        case .lockNotChecked(.password, let reason):
            "The lock on this Mac now takes your account’s current password, but Rolltop couldn’t check that in your Keychain. If you had another password before, keep it until Rolltop has opened with the current one. \(reason)"
        case .lockNotChecked(.off, let reason):
            "The lock was turned off, but Rolltop couldn’t check that in your Keychain. Keep your password until Rolltop has opened without it. \(reason)"
        case .lockStillOn(let reason):
            "You’re still signed in, and the lock is still on. \(reason)"
        case .onlyLockTurnedOff(let reason):
            "The lock is off now, but you’re still signed in, because Rolltop can’t remove the “Rolltop account” item from your Keychain. Try to sign out again. \(reason)"
        case .otherKey:
            "The notes on this Mac are encrypted with another key than the ones in your account. Sign in again to fix this, then turn on the lock."
        case .busy: "Rolltop is still busy with your account. Try again in a moment."
        case .otherAccount: "The notes on this Mac belong to another account."
        case .cancelled: "This was cancelled."
        case .touchID(let failure): failure.message
        case .letters(.WrongPassword): LettersError.WrongPassword.message
        case .letters(let error): "Letters are still on, and you’re still signed in. \(error.message) You can also sign out without turning them off."
        }
    }

    private static func message(for error: AccountError) -> String {
        switch error {
        case .TooShort(let field, let min, _):
            "The \(name(of: field)) needs at least \(min) characters, not counting spaces."
        case .TooLong(let field, let max, _):
            "The \(name(of: field)) can have at most \(max) characters, not counting spaces."
        case .UnsupportedCharacter(let field, _):
            "The \(name(of: field)) has a character that can’t be used."
        case .PasswordTooShort(let min, _):
            "The new password needs at least \(min) characters."
        case .RecoveryKeyWordCount(let count):
            "A recovery key has 24 words. This has \(count)."
        case .RecoveryKeyUnknownWord(let position):
            "Word \(position) isn’t a recovery key word. Check its spelling."
        case .RecoveryKeyMistyped:
            "These words aren’t a recovery key. Check that each one is right and in its place."
        case .IdentityTaken:
            "That name and address already have an account. If it’s yours, sign in."
        case .TakenMeanwhile:
            "Someone else has just signed up with that name and address, so your account wasn’t created. The recovery key you saved is worthless: throw it away."
        case .SignUpOver:
            "This sign-up is over. Start again."
        case .WrongPassword:
            "The name, address or password is wrong."
        case .WrongRecoveryKey:
            "The name, address or recovery key is wrong."
        case .SessionEnded:
            "You’ve been signed out, perhaps because your password was changed on another Mac. Sign in again."
        case .RateLimited(let seconds):
            "Too many attempts. Try again in \(wait(seconds))."
        case .Connection:
            "Rolltop can’t reach its server. Check your internet connection, then try again."
        case .Unconfirmed:
            "The connection was lost before the server confirmed, so it may or may not have worked. Try again when you’re online."
        case .Unavailable:
            "Accounts aren’t available right now. Try again later. Your notes on this Mac work as always."
        case .ServerFull:
            "Rolltop’s server is full, so it can’t take new accounts right now. Try again another day. Your notes on this Mac work as always."
        case .UnexpectedAnswer, .InvalidServer, .Malformed:
            "Rolltop doesn’t understand its server. Check whether there is a newer version of the app."
        }
    }

    private static func name(of field: AccountField) -> String {
        switch field {
        case .name: "name"
        case .address: "address"
        }
    }

    /// Rounded up, so that trying again then works.
    private static func wait(_ seconds: UInt32) -> String {
        let minutes = (Int(seconds) + 59) / 60
        let hours = (minutes + 59) / 60
        return switch minutes {
        case ...1: "a minute"
        case ..<60: "\(minutes) minutes"
        case 60: "an hour"
        default: "\(hours) hours"
        }
    }
}
