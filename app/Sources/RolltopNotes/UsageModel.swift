import Observation
import RolltopCore

/// How much of its storage and of what it may send the account has used, for Settings.
///
/// The server is asked only while Settings shows this. What it said last is kept until Rolltop
/// quits, in memory only, and is shown only to the session that asked.
@MainActor
@Observable
public final class UsageModel {
    public enum State: Equatable, Sendable {
        /// Nothing is known yet.
        case asking
        /// `trouble` is why these are the numbers from earlier, if they are.
        case known(AccountUsage, trouble: Trouble?)
        case unknown(Trouble)
        /// The server is older than this app, and can't say. That is no error: show nothing.
        case unsupported
    }

    /// Why the server didn't say how much is used.
    public enum Trouble: Sendable {
        case offline, sessionEnded, other
    }

    /// Whom the numbers are about. Ask again when this changes.
    public struct Subject: Equatable {
        fileprivate let session: AccountSession
    }

    private var answer: (subject: Subject, state: State)?
    @ObservationIgnored private var asking: Subject?
    @ObservationIgnored private let account: AccountModel

    public init(account: AccountModel) { self.account = account }

    /// Nil unless someone is signed in and the notes are unlocked.
    public var subject: Subject? { account.session.map(Subject.init) }

    /// Nil if there is no `subject`.
    public var state: State? {
        guard let subject else { return nil }
        guard let answer, answer.subject == subject else { return .asking }
        return answer.state
    }

    /// Asks the server. What is known already stays until it has answered.
    public func refresh() async {
        guard let subject, subject != asking else { return }
        asking = subject
        defer { if asking == subject { asking = nil } }
        let result: Result<AccountUsage, AccountError>
        do {
            result = .success(try await account.client.usage(session: subject.session))
        } catch {
            result = .failure(error as? AccountError ?? .UnexpectedAnswer)
        }
        // The answer is no longer about the account that is shown.
        guard subject == self.subject else { return }
        let state = state(after: result)
        if state != self.state { answer = (subject, state) }
    }

    private func state(after result: Result<AccountUsage, AccountError>) -> State {
        let trouble: Trouble
        switch result {
        case .success(let usage): return .known(usage, trouble: nil)
        case .failure(.Connection): trouble = .offline
        case .failure(.SessionEnded), .failure(.Malformed): trouble = .sessionEnded
        case .failure: trouble = .other
        }
        if case .known(let usage, _) = state { return .known(usage, trouble: trouble) }
        // Something between here and the server can answer like this too. But without any numbers
        // yet, it is most likely an older server.
        if result == .failure(.UnexpectedAnswer) { return .unsupported }
        return .unknown(trouble)
    }
}

/// One of the lines in Settings that say how much is used.
public struct UsageLine: Equatable, Sendable {
    /// Such as "3.4 MB of 14 MB".
    public let amount: String
    /// How full the bar is, from 0 to 1.
    public let share: Double
    /// Whether little or nothing is left. `note` says so too, in words.
    public let isLow: Bool
    public let note: String

    private init(amount: String, used: UInt64, limit: UInt64, notes: [String?]) {
        self.amount = amount
        share = Self.share(of: used, in: limit)
        isLow = share >= Self.low
        note = notes.compactMap(\.self).joined(separator: " ")
    }

    /// The share from which on a note says that it is almost full.
    private static let low = 0.9

    private static func share(of used: UInt64, in limit: UInt64) -> Double {
        used >= limit ? 1 : Double(used) / Double(limit)
    }

    public static func storage(_ usage: AccountUsage) -> Self {
        let (used, limit) = (usage.storage.used, usage.storage.limit)
        let warning: String? = if usage.storage.serverIsFull {
            "Rolltop’s server is full, so new changes stay only on this Mac for now."
        } else if used >= limit {
            "This is full, so new notes stay only on this Mac. Delete notes or letters you don’t need to make room."
        } else if share(of: used, in: limit) >= low {
            "This is almost full. Once it is, new notes stay only on this Mac."
        } else {
            nil
        }
        let growth = usage.storageGrowth.map { "\(size($0.perDay)) more each day, up to \(size($0.upTo))." }
        return Self(amount: "\(size(used)) of \(size(limit))", used: used, limit: limit, notes: [warning, growth])
    }

    /// Of the two limits, the one that is nearer to full.
    public static func letters(_ usage: AccountUsage) -> Self {
        let (day, hour) = (usage.letterBytes, usage.letters)
        let isHour = share(of: hour.used, in: hour.limit) > share(of: day.used, in: day.limit)
        let (used, limit) = isHour ? (hour.used, hour.limit) : (day.used, day.limit)
        let warning: String? = if used >= limit {
            "You can’t send more right now. Letters wait on this Mac, and Rolltop sends them by itself."
        } else if share(of: used, in: limit) >= low {
            "This is almost used up. After that, letters wait on this Mac until Rolltop can send them."
        } else {
            nil
        }
        return Self(
            amount: isHour ? "\(used) of \(limit) letters sent this hour" : "\(size(used)) of \(size(limit)) sent today",
            used: used, limit: limit,
            // Not at midnight or on the hour.
            notes: [warning, "Room for more comes back bit by bit, within \(isHour ? "an hour" : "a day")."]
        )
    }
}
