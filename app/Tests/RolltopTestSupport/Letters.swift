import Foundation
import RolltopCore
@testable import RolltopNotes
import Synchronization

func waitingLetter(
    _ title: String = "Hello", to name: String = "Ben", body: String = "", status: LetterStatus = .waiting, mayBeSent: Bool = false,
    writtenAt: Date = .now
) -> WaitingLetter {
    WaitingLetter(
        id: UUID(), recipientName: name, title: title, preview: preview(title, body), writtenAt: writtenAt, status: status, mayBeSent: mayBeSent
    )
}

/// As the core has it made.
private func preview(_ title: String, _ body: String) -> String { title.isEmpty ? NoteTitleReader().preview(start: body) : "" }

func letter(
    _ title: String, from name: String = "Ben", in mailbox: LetterMailbox = .inbox, body: String? = nil, isRead: Bool = false,
    isNameConfirmed: Bool = true, fromRemovedMac: Bool = false, date: Date = .now
) -> Letter {
    let body = body ?? "# \(title)\n\nText"
    return Letter(
        entry: LetterEntry(
            id: UUID(), mailbox: mailbox, name: name, isNameConfirmed: isNameConfirmed, contact: UUID(), title: title,
            preview: preview(title, body), date: date, isRead: isRead || mailbox == .sent, fromRemovedMac: fromRemovedMac
        ),
        body: body
    )
}

func lettersReport(_ error: LettersError? = nil, addedMacs: [UInt8] = [], unverified: UInt32 = 0, tooOld: UInt32 = 0, malformed: UInt32 = 0) -> LettersReport {
    LettersReport(
        error: error, received: [], sent: [], addedMacs: Data(addedMacs), unverified: unverified, keyChanged: 0,
        unreadable: 0, tooNew: 0, tooOld: tooOld, malformed: malformed
    )
}

final class FakeKeyChange: KeyChange, @unchecked Sendable {
    private let person: String

    init(name: String) {
        person = name
        super.init(noHandle: NoHandle())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("Not used") }

    override func name() -> String { person }
}

/// Letters that never leave the test. An exchange does what the test says, and otherwise
/// sends everything that is waiting.
final class FakeLetters: LettersProtocol, @unchecked Sendable {
    struct Written: Equatable {
        let recipient: LetterRecipient
        let title: String
        let body: String
    }

    var waiting: [WaitingLetter] = []
    var changes: [KeyChange] = []
    var list = [MacWithLetters(number: 1, isThisMac: true)]
    var bodies: [UUID: String] = [:]
    /// Thrown by `write`, and by `turnOn` and `removeMac`.
    var writeError: LettersError?
    var passwordError: LettersError?
    var onTurnOn: @Sendable () async -> Void = {}
    private(set) var written: [Written] = []
    private(set) var passwords: [String] = []
    private(set) var removed: [UInt8] = []
    let exchanges = Mutex(0)
    var onExchange: @Sendable (FakeLetters, SyncObserver) async -> LettersReport = { letters, _ in
        letters.waiting = []
        return lettersReport()
    }

    func exchange(observer: SyncObserver) async -> LettersReport {
        exchanges.withLock { $0 += 1 }
        return await onExchange(self, observer)
    }

    func write(to recipient: LetterRecipient, title: String, body: String) throws -> UUID {
        if let writeError { throw writeError }
        written.append(Written(recipient: recipient, title: title, body: body))
        let name = if case .person(let name, _) = recipient { name } else { "Ben" }
        let letter = waitingLetter(title, to: name, body: body)
        waiting.append(letter)
        bodies[letter.id] = body
        return letter.id
    }

    func outbox() throws -> [WaitingLetter] { waiting }

    func outboxBody(id: UUID) throws -> String {
        guard let body = bodies[id] else { throw LettersError.NotFound }
        return body
    }

    func discard(id: UUID) throws {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { throw LettersError.NotFound }
        if waiting[index].mayBeSent { throw LettersError.MayBeSent }
        waiting.remove(at: index)
    }

    func retry(id: UUID) throws {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { throw LettersError.NotFound }
        waiting[index].status = .waiting
    }

    func keyChanges() throws -> [KeyChange] { changes }

    func acceptKey(change: KeyChange) throws {
        guard changes.contains(where: { $0 === change }) else { throw LettersError.NotFound }
        changes.removeAll { $0 === change }
    }

    func macs() throws -> [MacWithLetters] { list }

    func turnOn(password: String) async throws {
        passwords.append(password)
        await onTurnOn()
        if let passwordError { throw passwordError }
    }

    func removeMac(number: UInt8, password: String, observer: SyncObserver) async throws {
        passwords.append(password)
        if let passwordError { throw passwordError }
        removed.append(number)
        if list.contains(where: { $0.number == number && $0.isThisMac }) { list = [] }
        list.removeAll { $0.number == number }
    }
}
