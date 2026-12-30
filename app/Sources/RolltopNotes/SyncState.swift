import Foundation
import RolltopCore

/// How syncing is going, for the user. Only a `problem` needs them.
public enum SyncState: Equatable, Sendable {
    case synced
    case syncing
    /// Normal without a connection. Syncing goes on by itself.
    case offline
    /// The server can't sync right now. Rolltop keeps trying.
    case delayed
    /// The account has room for only a part of this Mac's notes, and gets more every day.
    /// Rolltop sends the rest by itself. In bytes.
    case partlySynced(used: UInt64, limit: UInt64)
    /// The whole server has no room for more. Rolltop keeps trying.
    case serverFull
    case problem(SyncProblem)

    public var title: String {
        switch self {
        case .synced: "Synced"
        case .syncing: "Syncing…"
        case .offline: "Offline"
        case .delayed: "Not synced yet"
        case .partlySynced: "Partly synced"
        case .serverFull: "The server is full"
        case .problem(let problem): problem.title
        }
    }

    /// Whether nothing syncs until the user signs in again.
    public var needsSignIn: Bool { self == .problem(.signedOut) || self == .problem(.wrongKey) }

    /// One or two sentences. `waiting` is how many changes the server doesn't have.
    public func message(waiting: Int) -> String {
        let changes = waiting == 1 ? "1 change is" : "\(waiting) changes are"
        switch self {
        case .synced: return "All your notes are in your account. Your other Macs get them when they’re online."
        case .syncing: return "Rolltop is sending and getting changes."
        case .offline:
            let rest = "You can go on writing. Rolltop syncs when you’re back online."
            return waiting == 0 ? rest : "\(changes) only on this Mac for now. \(rest)"
        case .delayed:
            let rest = "Rolltop will try again by itself. If this goes on for days, look for a newer version of Rolltop."
            return waiting == 0 ? "The server can’t sync right now. \(rest)" : "\(changes) only on this Mac for now. \(rest)"
        case .partlySynced(let used, let limit):
            return "Your account has \(size(used)) of notes and letters, and room for \(size(limit)) so far. That grows every day, and Rolltop sends the rest by itself, starting with the notes you edited last." + (waiting == 0 ? "" : " Until then, \(changes) only on this Mac.")
        case .serverFull:
            let rest = "Everything in your account is still there, and you can go on writing. Rolltop will try again by itself."
            return waiting == 0 ? "Rolltop’s server has no room for new changes right now. \(rest)" : "Rolltop’s server has no room for new changes right now, so \(changes) only on this Mac for now. \(rest)"
        case .problem(let problem): return problem.message
        }
    }
}

extension Backup {
    /// What the server has and what it doesn't, in one line.
    public var summary: String {
        func count(_ number: UInt32, _ name: String) -> String { "\(number.formatted()) \(name)\(number == 1 ? "" : "s")" }
        let parts = [(notes, "note"), (folders, "folder"), (letters, "letter")].filter { $0.0 > 0 }.map(count)
        guard let last = parts.last else {
            return "Nothing backed up yet" + (waiting == 0 ? "" : ", \(count(waiting, "change")) waiting")
        }
        let first = parts.dropLast().joined(separator: ", ")
        return "\(first.isEmpty ? last : "\(first) and \(last)") backed up, \(waiting == 0 ? "nothing" : count(waiting, "change")) waiting"
    }
}

/// As the server counts, with 1 MB for 1,000,000 bytes.
func size(_ bytes: UInt64) -> String {
    Int64(clamping: bytes).formatted(.byteCount(style: .file, spellsOutZero: false))
}

/// Something about syncing that the user has to do something about. All notes are still on
/// this Mac.
public enum SyncProblem: Equatable, Sendable {
    /// The session has ended, because the password was changed on another Mac for example.
    case signedOut
    /// The account's notes have another key than the ones on this Mac.
    case wrongKey
    /// Bytes, if the server said how many. The account doesn't get more by itself.
    case storageFull(limit: UInt64?)
    /// The titles of the notes that are too large, and the first one's id.
    case tooLarge(titles: [String], first: UUID)
    /// This many of the account's records can't be read here.
    case unreadable(Int)
    /// The vault file couldn't be read or written.
    case vault(String)

    public var title: String {
        switch self {
        case .signedOut, .wrongKey: "Sign in again to sync"
        case .storageFull: "Your account is full"
        case .tooLarge(let titles, _): titles.count == 1 ? "A note is too large to sync" : "\(titles.count) notes are too large to sync"
        case .unreadable: "Some notes can’t be read"
        case .vault: "Rolltop can’t sync"
        }
    }

    public var message: String {
        switch self {
        case .signedOut:
            return "This Mac was signed out, perhaps because you changed your password on another one. Your notes are all still here. Sign in again to go on syncing."
        case .wrongKey:
            return "The notes on this Mac are encrypted with another key than the ones in your account. Your notes are all still here. Sign in again to fix this."
        case .storageFull(let limit):
            let room = limit.map { " It has room for \(size($0))." } ?? ""
            return "Some changes don’t fit in your account and stay on this Mac only.\(room) Delete notes or letters you don’t need, and Rolltop syncs the rest."
        case .tooLarge(let titles, _):
            let first = titles.first.flatMap { $0.isEmpty ? nil : "“\($0)”" } ?? "A note without a title"
            if titles.count > 1 {
                return "\(first) and \(titles.count == 2 ? "one other" : "\(titles.count - 1) others") stay on this Mac only. Split them into smaller notes to sync them. Everything else syncs."
            }
            return "\(first) stays on this Mac only. Split it into smaller notes to sync it. Everything else syncs."
        case .unreadable(let count):
            return "\(count == 1 ? "One note or folder" : "\(count) notes or folders") in your account can’t be read on this Mac, perhaps because a newer version of Rolltop wrote \(count == 1 ? "it" : "them"). Update Rolltop on this Mac. Everything else syncs."
        case .vault(let reason):
            return "The vault file couldn’t be read or written: \(reason). Check that your disk isn’t full. Rolltop will try again by itself."
        }
    }
}
