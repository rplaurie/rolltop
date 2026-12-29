import Foundation
import Observation
import RolltopCore
import RolltopEditor

/// Writing a letter: whom it goes to, its text, and what became of it.
///
/// A letter starts as a copy of a note, which stays as it is, or as a reply. Once the user has
/// changed the text, a note of its own keeps it until it's sent, so going elsewhere never
/// loses it. Without a change there is nothing to keep.
///
/// Whom the letter was for is remembered with the note that has its text, until the notes are
/// locked, the user signs out or the app quits. It is only in memory.
@MainActor
@Observable
public final class LetterComposer {
    public enum Source: Equatable, Sendable {
        case note(UUID)
        case reply(LetterEntry)
        /// A letter in the outbox, to send it to someone else.
        case waiting(WaitingLetter)
    }

    public enum Screen: Equatable, Sendable {
        case writing
        case sending
        case sent
        /// The letter waits in Sent, and goes out by itself or once the user did something.
        case waiting(WaitingLetter)
        /// Nobody knows, because the user signed out meanwhile for example.
        case unknown
    }

    public enum Recipient: Hashable, Sendable {
        /// Whoever has the typed name and address.
        case person
        case contact(UUID)
        /// Whoever wrote the letter that this one replies to.
        case sender
    }

    public enum Field: Hashable, Sendable {
        case recipient, name, address, password, text
    }

    /// Whom a letter that wasn't sent was for.
    private struct Addressee {
        let recipient: Recipient
        let name: String
        let address: String
    }

    /// Nil while no letter is being written.
    public private(set) var source: Source? {
        didSet {
            // Tells the main window, which shows the letter and asks before it goes elsewhere.
            app.leaveLetter = source == nil ? nil : { [weak self] in self?.leave() ?? true }
        }
    }
    public private(set) var screen = Screen.writing
    public var recipient = Recipient.person
    public var name = ""
    public var address = ""
    /// Asked for only if letters aren't turned on on this Mac.
    public var password = ""
    /// The letter's Markdown. If it starts with a heading, that is the title. Views don't hear
    /// when it changes: only the editor changes it while the user writes, and laying out the
    /// letter again made each key take longer. `generation` says when there is another text.
    @ObservationIgnored public private(set) var text = ""
    /// Changes when the editor must start over with another text.
    public private(set) var generation = 0

    public private(set) var failure: String?
    /// The field that `failure` is about, if it's about one.
    public private(set) var failedField: Field?
    /// Goes up with every failure, also if it's the same one again.
    public private(set) var failureCount = 0
    /// Why the text couldn't be kept as a note.
    public private(set) var saveFailure: String?
    /// True after the letter had to stay because its text couldn't be kept.
    public var isLeavingBlocked = false

    /// The name on the letter that was sent last.
    public private(set) var sentTo = ""

    private var task: Task<Void, Never>?
    /// A letter in the outbox that the next one takes the place of.
    @ObservationIgnored private var replaced: UUID?
    /// The note that keeps the text.
    @ObservationIgnored private var draft: UUID?
    /// The text that is in `draft`, or in no note if there is none.
    @ObservationIgnored private var savedText = ""
    /// The text that needs no note: what the letter began with, or what has been sent.
    @ObservationIgnored private var keptText = ""
    @ObservationIgnored private var saveTimer: (any ScheduledAction)?
    /// Whether the note list doesn't know yet what happened to `draft`.
    @ObservationIgnored private var isListOutdated = false
    /// By the note that has the letter's text.
    @ObservationIgnored private var addressees: [UUID: Addressee] = [:]

    @ObservationIgnored private let app: AppModel
    public let letters: LettersModel
    @ObservationIgnored private let scheduler: any Scheduler

    public init(app: AppModel, letters: LettersModel, scheduler: any Scheduler = TaskScheduler()) {
        self.app = app
        self.letters = letters
        self.scheduler = scheduler
        app.onLock = { [weak self] in self?.addressees = [:] }
        letters.onAccountChange = { [weak self] in self?.forgetAddressees() }
    }

    public var isSending: Bool { task != nil }
    /// Empty if the letter has none.
    public var title: String { LetterTitle.title(of: text) }
    public var contacts: [Contact] { app.notes?.mailbox.contacts ?? [] }
    /// Whether the text is on screen and can be changed now.
    public var canEdit: Bool { source != nil && screen == .writing && !isSending && letters.hasAccount }

    /// Whether the text is on screen.
    public var isTextShown: Bool { source != nil && (screen == .writing || screen == .sending) && letters.hasAccount }

    // MARK: Opening and closing

    /// Starts a letter. One that wasn't sent makes room for it, unless its text would be lost.
    public func start(_ source: Source) {
        if source == self.source, screen == .writing { return }
        guard leave() else { return }
        do {
            text = switch source {
            case .note(let id): Self.copy(of: try app.notes?.currentText(of: id) ?? "")
            case .reply(let letter): Self.openingLine(for: letter.title)
            case .waiting(let letter): try letters.body(of: letter.id)
            }
        } catch {
            app.notes?.errorMessage = (error as? LettersError)?.message ?? NotesModel.describe(error)
            return
        }
        switch source {
        case .note(let id):
            if let addressee = addressees.removeValue(forKey: id) { address(to: addressee) }
        case .reply: recipient = .sender
        case .waiting(let letter):
            name = letter.recipientName
            replaced = letter.id
        }
        savedText = text
        keptText = text
        generation += 1
        self.source = source
    }

    /// Forgets the letter. What was typed stays as a note. Returns false, and changes nothing,
    /// if it can't be saved and `confirmDiscard` says no. A letter that is on its way isn't
    /// stopped by this.
    @discardableResult
    public func stop(confirmDiscard: (_ reason: String) -> Bool = { _ in false }) -> Bool {
        guard source != nil else { return true }
        if !save(), !confirmDiscard(saveFailure ?? "") { return false }
        forget()
        return true
    }

    /// Closes the letter as `stop` does. If the text can't be kept, the user is asked about it
    /// in the main window.
    @discardableResult
    public func leave() -> Bool {
        if stop() { return true }
        isLeavingBlocked = true
        return false
    }

    /// Closes the letter without what couldn't be kept as a note.
    public func discard() { forget() }

    private func forget() {
        rememberAddressee()
        saveTimer?.cancel()
        saveTimer = nil
        if isListOutdated {
            isListOutdated = false
            // After the letter has closed, because reading all notes takes a moment.
            _ = scheduler.schedule(after: .zero) { [weak app] in app?.notes?.takeInWrittenNote() }
        }
        task?.cancel()
        task = nil
        clearFailure()
        source = nil
        screen = .writing
        recipient = .person
        name = ""
        address = ""
        password = ""
        sentTo = ""
        text = ""
        savedText = ""
        keptText = ""
        saveFailure = nil
        isLeavingBlocked = false
        draft = nil
        replaced = nil
    }

    // MARK: Whom it was for

    /// Remembers whom the letter is for, unless it has been sent.
    private func rememberAddressee() {
        guard screen == .writing, letters.hasAccount else { return }
        // Its text is in the note that keeps it, or else still in the one it was copied from.
        let original: UUID? = if case .note(let id) = source { id } else { nil }
        guard let note = draft ?? original else { return }
        var recipient = recipient
        if recipient == .sender {
            guard case .reply(let letter) = source, let contact = letter.contact else { return }
            recipient = .contact(contact)
        }
        guard recipient != .person || !name.isEmpty || !address.isEmpty else { return }
        addressees[note] = Addressee(recipient: recipient, name: name, address: address)
    }

    private func address(to addressee: Addressee) {
        name = addressee.name
        address = addressee.address
        if case .contact(let id) = addressee.recipient, contacts.contains(where: { $0.id == id }) {
            recipient = addressee.recipient
        }
    }

    /// Forgets everyone that a letter was for, also in the letter that is open now. They are
    /// nobody else's business who uses this Mac with another account.
    private func forgetAddressees() {
        addressees = [:]
        name = ""
        address = ""
        password = ""
        if case .contact = recipient { recipient = .person }
    }

    /// Shows Sent, which closes the letter.
    public func showSent() { app.notes?.selectSidebar(.sent) }

    /// A note's text, with its title as a heading, as the note shows it. In the letter, that is a
    /// heading like any other.
    private static func copy(of note: String) -> String {
        NoteTitle.title(of: note).isEmpty ? note : TitleLine.added(to: note)
    }

    /// The heading of an answer. A letter without a title gets an answer without one.
    static func openingLine(for title: String) -> String {
        if title.isEmpty { return "" }
        // The title is what shows, so none of it is a mark.
        return NoteTitle.replacingTitle(of: "# ", with: title.lowercased().hasPrefix("re: ") ? title : "Re: \(title)") + "\n\n"
    }

    // MARK: Writing

    /// Takes a change from the editor that was made for `generation`.
    public func edit(_ newText: String, generation: Int) {
        guard source != nil, screen == .writing, generation == self.generation, !newText.isIdentical(to: text) else { return }
        text = newText
        if saveTimer == nil {
            saveTimer = scheduler.schedule(after: NotesModel.autosaveDeadline) { [weak self] in self?.save() }
        }
    }

    /// Keeps what was typed as a note, if there is anything new. Returns false if that failed.
    @discardableResult
    public func save() -> Bool {
        saveTimer?.cancel()
        saveTimer = nil
        if text.isIdentical(to: savedText) {
            clearSaveFailure()
            return true
        }
        if text.isIdentical(to: keptText) {
            // The user has undone everything.
            removeDraft()
            return true
        }
        do {
            guard let vault = app.vault else { throw VaultError.Closed }
            // A note always has one, in its first line.
            let title = NoteTitle.title(of: text)
            if let draft {
                _ = try vault.saveNote(id: draft, loadedBody: savedText, title: title, body: text)
            } else {
                draft = try vault.createNote(parentId: nil, title: title, body: text).id
            }
            savedText = text
            clearSaveFailure()
            draftChanged()
            return true
        } catch {
            saveFailure = NotesModel.describe(error)
            return false
        }
    }

    /// Deletes the note that kept the text, now that it isn't needed. Not if it has been
    /// changed on another Mac.
    private func removeDraft() {
        let kept = savedText
        defer {
            draft = nil
            savedText = text
            keptText = text
            clearSaveFailure()
        }
        guard let draft, let vault = app.vault, (try? vault.note(id: draft).body)?.isIdentical(to: kept) == true
        else { return }
        try? vault.delete(id: draft)
        draftChanged()
    }

    /// Lets the note sync. The list, which the letter covers, has it once the letter closes:
    /// reading all notes again would hold up the typing.
    private func draftChanged() {
        isListOutdated = true
        app.notes?.onChange()
    }

    /// Setting it to nil again would draw the letter again.
    private func clearSaveFailure() {
        if saveFailure != nil { saveFailure = nil }
    }

    // MARK: Sending

    /// Sends the letter as it is shown.
    public func send() {
        guard !isSending, source != nil, screen == .writing, letters.hasAccount else { return }
        clearFailure()
        guard text.contains(where: { !$0.isWhitespace && $0 != "#" }) else {
            return fail("There’s nothing in this letter yet.", in: .text)
        }
        guard !letters.needsPassword || !password.isEmpty else {
            return fail("Type your password.", in: .password)
        }
        task = Task {
            do throws(LettersError) {
                try await deliver()
            } catch {
                if !Task.isCancelled { show(error) }
            }
            // There may be another letter by now.
            if !Task.isCancelled { task = nil }
        }
    }

    private func deliver() async throws(LettersError) {
        if letters.needsPassword {
            try await letters.unlock(password: password)
            // The letter was closed before anything was written.
            if Task.isCancelled { return }
            password = ""
        }
        let id = try letters.write(to: target, title: title, body: text)
        if let replaced { try? letters.discard(replaced) }
        replaced = nil
        // The letter has the text now.
        saveTimer?.cancel()
        saveTimer = nil
        removeDraft()
        sentTo = recipientName
        screen = .sending
        let outcome = await letters.outcome(of: id)
        if Task.isCancelled { return }
        switch outcome {
        case .sent: screen = .sent
        case .unknown: screen = .unknown
        case .waiting(let letter) where letter.status == .noSuchPerson:
            // It stays in Sent until the user sends it to someone else.
            replaced = id
            screen = .writing
            if recipient == .person {
                fail("Nobody has this name and address, or they haven’t turned on letters. Check both, then send it again.", in: .name)
            } else {
                fail("“\(sentTo)” can’t get letters any more. They may have given up their account or turned off letters.", in: .recipient)
            }
        case .waiting(let letter): screen = .waiting(letter)
        }
    }

    private var target: LetterRecipient {
        switch (recipient, source) {
        case (.contact(let id), _): .contact(id: id)
        case (.sender, .reply(let letter)): .reply(letter: letter.id)
        default: .person(name: name, address: address)
        }
    }

    /// Whom the letter goes to, for the user.
    var recipientName: String {
        switch (recipient, source) {
        case (.contact(let id), _): contacts.first { $0.id == id }?.name ?? ""
        case (.sender, .reply(let letter)): letter.name
        default: name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: Failures

    private func show(_ error: LettersError) {
        let field: Field? = switch error {
        case .Recipient(.TooShort(let field, _, _)), .Recipient(.TooLong(let field, _, _)),
             .Recipient(.UnsupportedCharacter(let field, _)):
            field == .name ? .name : .address
        case .ToYourself: recipient == .person ? .name : .recipient
        case .WrongPassword: .password
        case .TooLarge: .text
        case .NotFound: .recipient
        default: nil
        }
        fail(error == .NotFound ? "This contact isn’t there any more. Choose someone else." : error.message, in: field)
    }

    private func fail(_ message: String, in field: Field? = nil) {
        failure = message
        failedField = field
        failureCount += 1
    }

    private func clearFailure() {
        if failure != nil { failure = nil }
        if failedField != nil { failedField = nil }
    }
}
