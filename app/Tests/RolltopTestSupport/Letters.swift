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
    isFirstFromSender: Bool = false, fromRemovedMac: Bool = false, date: Date = .now
) -> Letter {
    let body = body ?? "# \(title)\n\nText"
    return Letter(
        entry: LetterEntry(
            id: UUID(), mailbox: mailbox, name: name, isFirstFromSender: isFirstFromSender, title: title,
            preview: preview(title, body), date: date, isRead: isRead || mailbox == .sent, fromRemovedMac: fromRemovedMac
        ),
        body: body
    )
}

func lettersReport(_ error: LettersError? = nil, addedMacs: [UInt8] = [], unverified: UInt32 = 0, tooOld: UInt32 = 0, malformed: UInt32 = 0) -> LettersReport {
    LettersReport(
        error: error, addedMacs: Data(addedMacs), unverified: unverified, unreadable: 0, tooNew: 0, tooOld: tooOld, malformed: malformed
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

/// A value that a test changes while the app reads it on another thread.
@propertyWrapper
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }
    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Letters that never leave the test. An exchange does what the test says, and otherwise
/// sends everything that is waiting.
final class FakeLetters: LettersProtocol, @unchecked Sendable {
    struct Written: Equatable {
        let recipient: LetterRecipient
        let title: String
        let body: String
    }

    @Locked var waiting: [WaitingLetter] = []
    @Locked var changes: [KeyChange] = []
    @Locked var list = [MacWithLetters(number: 1, isThisMac: true)]
    @Locked var bodies: [UUID: String] = [:]
    /// Letters in the outbox that are damaged.
    @Locked var unreadable: UInt32 = 0
    /// Thrown by `outbox`, `keyChanges` and `macs`.
    @Locked var outboxError: LettersError?
    @Locked var changesError: LettersError?
    @Locked var macsError: LettersError?
    /// How often the outbox was read, and what has to happen before such a read ends.
    let reads = Mutex(0)
    @Locked var onRead: @Sendable () -> Void = {}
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

    /// How often addresses were checked.
    let checks = Mutex(0)
    var onCheck: @Sendable (SyncObserver) async -> UInt32? = { _ in nil }

    func checkAddresses(observer: SyncObserver) async -> UInt32? {
        checks.withLock { $0 += 1 }
        return await onCheck(observer)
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

    func outbox() throws -> Outbox {
        precondition(!Thread.isMainThread, "The outbox was read on the main thread")
        reads.withLock { $0 += 1 }
        let found = Result { [outboxError, waiting, unreadable] in
            if let outboxError { throw outboxError }
            return Outbox(letters: waiting, unreadable: unreadable)
        }
        onRead()
        return try found.get()
    }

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

    func keyChanges() throws -> [KeyChange] {
        if let changesError { throw changesError }
        return changes
    }

    func acceptKey(change: KeyChange) throws {
        guard changes.contains(where: { $0 === change }) else { throw LettersError.NotFound }
        changes.removeAll { $0 === change }
    }

    func macs() throws -> [MacWithLetters] {
        if let macsError { throw macsError }
        return list
    }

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
