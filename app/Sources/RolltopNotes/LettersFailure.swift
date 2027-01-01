import Foundation
import RolltopCore

extension LettersError {
    /// For the user.
    public var message: String {
        switch self {
        case .NeedsPassword: "Letters are off on this Mac. Turn them on in the Inbox."
        case .WrongPassword: "The password is wrong."
        case .TooManyMacs: "Your account has letters on as many Macs as it can. Remove one of them on a Mac that has letters turned on, with Rolltop > Account > Macs with Letters."
        case .Offline: AccountFailure.account(.Connection(message: "")).message
        case .SignedOut: "You’ve been signed out. Sign in again to send and get letters."
        case .RateLimited(let seconds): AccountFailure.account(.RateLimited(retryAfterSeconds: seconds)).message
        case .Unavailable: "Letters aren’t available right now. Try again later."
        case .UnexpectedAnswer: AccountFailure.account(.UnexpectedAnswer).message
        case .Stopped: "Rolltop is still busy with your account. Try again in a moment."
        case .Vault(let reason): "The vault file couldn’t be read or written: \(reason)."
        case .NeedsAddress: "Rolltop doesn’t know your address. Sign in again to send letters."
        case .Recipient(let problem): AccountFailure.account(problem).message
        case .ToYourself: "This is your own name and address. A letter has to go to someone else."
        case .TooLarge: "This letter is too long to send. Shorten it, or send it in parts."
        case .NotFound: "It isn’t there any more."
        case .MayBeSent: "This letter may have been sent already, so it can’t be taken back. Rolltop finds out when it reaches its server."
        }
    }
}

/// Something about letters that the user should know, above the lists of the Mailbox.
public enum LettersNotice: Hashable, Sendable {
    /// Nobody is signed in, but there are letters from before.
    case noAccount
    /// The session has ended.
    case signedOut
    /// Letters aren't turned on on this Mac.
    case needsPassword
    case tooManyMacs
    /// Nothing is sent to these people or shown from them until the user accepts their key.
    /// The name can be empty, and `index` is the place in `LettersModel.keyChanges`.
    case keyChanged(name: String, index: Int)
    /// Macs that get the account's letters from now on. If the user doesn't know them, someone
    /// else reads along.
    case addedMacs([Int])
    /// Letters that wait on the server because their sender can't be verified.
    case unverified(Int)
    case unreadable(Int)
    case tooNew(Int)
    /// Letters from a version of Rolltop that didn't put the sender into the letter.
    case tooOld(Int)
    /// Letters that arrived damaged, and are gone.
    case malformed(Int)

    /// Whether the user has to do or check something.
    public var isWarning: Bool {
        switch self {
        case .keyChanged, .addedMacs, .tooManyMacs, .signedOut: true
        default: false
        }
    }

    public var message: String {
        switch self {
        case .noAccount: return "You’re signed out. Sign in to send and get letters."
        case .signedOut: return "This Mac was signed out. Sign in again to send and get letters."
        case .needsPassword: return "Letters are off on this Mac. To send and get them here, turn them on with your password."
        case .tooManyMacs: return LettersError.TooManyMacs.message
        case .keyChanged(let name, _):
            return "The key of \(Self.person(name)) has changed. Nothing is sent to them or shown from them until you’ve checked it."
        case .addedMacs(let numbers):
            let macs = numbers.map { "Mac \($0)" }.formatted(.list(type: .and))
            return "\(macs) now \(numbers.count == 1 ? "gets" : "get") your letters too. If that isn’t your Mac, someone else can read them: remove it, then change your password."
        case .unverified(let count):
            return "\(Self.letters(count)) can’t be shown, because Rolltop can’t verify who sent \(Self.them(count)). \(count == 1 ? "It" : "They") may be forged."
        case .unreadable(let count):
            return "\(Self.letters(count)) can’t be read on this Mac. \(count == 1 ? "It" : "They") may still arrive from another of your Macs."
        case .tooNew(let count):
            return "\(Self.letters(count)) \(count == 1 ? "needs" : "need") a newer version of Rolltop. Update Rolltop to read \(Self.them(count))."
        case .tooOld(let count):
            return "\(Self.letters(count)) can’t be shown, because \(count == 1 ? "it was" : "they were") sent with an older version of Rolltop and Rolltop can’t verify who sent \(Self.them(count)). Ask your contacts to update Rolltop and send \(Self.them(count)) again."
        case .malformed(let count):
            return "\(Self.letters(count)) arrived damaged and couldn’t be saved. Ask your contacts whether they sent you something that you didn’t get."
        }
    }

    static func person(_ name: String) -> String {
        name.isEmpty ? "someone who isn’t in your contacts yet" : "“\(name)”"
    }

    private static func letters(_ count: Int) -> String { count == 1 ? "1 letter" : "\(count) letters" }
    private static func them(_ count: Int) -> String { count == 1 ? "it" : "them" }
}
