import RolltopCore

/// What one look at the letters on this Mac has found. Each part can fail by itself, and a part
/// that failed isn't an empty one.
///
/// This decrypts the whole outbox, so make it off the main thread.
struct LettersReading: Sendable {
    let outbox: Result<Outbox, LettersError>
    let keyChanges: Result<[KeyChange], LettersError>
    let macs: Result<[MacWithLetters], LettersError>

    init(_ letters: any LettersProtocol) {
        func read<T>(_ part: () throws -> T) -> Result<T, LettersError> {
            Result(catching: part).mapError { $0 as? LettersError ?? .UnexpectedAnswer }
        }
        outbox = read { try letters.outbox() }
        keyChanges = read { try letters.keyChanges() }
        macs = read { try letters.macs() }
    }
}

/// What has become of a letter that was in the outbox.
public enum LetterDelivery: Equatable, Sendable {
    /// As the last successful look at the outbox found it.
    case waiting(WaitingLetter)
    /// It has left the outbox. Only a successful look since then can say that.
    case sent
    /// The user took it back.
    case discarded
    /// Nobody has looked yet, or that failed, or the account has changed meanwhile.
    case unknown
}
