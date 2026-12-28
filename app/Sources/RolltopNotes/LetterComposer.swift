import Foundation
import Observation
import RolltopCore

/// The letter window: whom a letter goes to, its text, and what became of it.
///
/// A letter is a snapshot of a note, which stays as it is. A reply has no note, so what the
/// user types is kept as a note until it's sent. Closing the window never loses text.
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

    /// Nil while the window is closed.
    public private(set) var source: Source?
    public private(set) var screen = Screen.writing
    public var recipient = Recipient.person
    public var name = ""
    public var address = ""
    /// Asked for only if letters aren't turned on on this Mac.
    public var password = ""
    /// The letter's Markdown, with the title in its first line.
    public private(set) var text = ""
    /// Changes when the editor must start over with another text.
    public private(set) var generation = 0

    public private(set) var failure: String?
    /// The field that `failure` is about, if it's about one.
    public private(set) var failedField: Field?
    /// Goes up with every failure, also if it's the same one again.
    public private(set) var failureCount = 0
    /// Why the text of a reply couldn't be kept as a note.
    public private(set) var saveFailure: String?

    /// The name on the letter that was sent last.
    public private(set) var sentTo = ""

    private var task: Task<Void, Never>?
    /// A letter in the outbox that the next one takes the place of.
    @ObservationIgnored private var replaced: UUID?
    /// The note that keeps the text of a reply.
    @ObservationIgnored private var draft: UUID?
    /// The text that is in `draft`, or doesn't need one.
    @ObservationIgnored private var savedText = ""
    @ObservationIgnored private var saveTimer: (any ScheduledAction)?

    @ObservationIgnored private let app: AppModel
    public let letters: LettersModel
    @ObservationIgnored private let scheduler: any Scheduler

    public init(app: AppModel, letters: LettersModel, scheduler: any Scheduler = TaskScheduler()) {
        self.app = app
        self.letters = letters
        self.scheduler = scheduler
    }

    public var isSending: Bool { task != nil }
    /// Goes up each time the user locks the notes. The window closes then.
    public var lockCount: Int { app.lockCount }
    public var title: String { NoteTitle.title(of: text) }
    public var contacts: [Contact] { app.notes?.mailbox.contacts ?? [] }
    /// Whether the user writes the text here. Otherwise it's the note's.
    public var isTextEditable: Bool {
        if case .reply = source { return true }
        return false
    }

    // MARK: Opening and closing

    /// Starts a letter. One that wasn't sent makes room for it, unless its text would be lost.
    public func start(_ source: Source) {
        if source == self.source, screen == .writing { return }
        guard stop() else { return }
        do {
            switch source {
            case .note(let id):
                text = try app.notes?.currentText(of: id) ?? ""
            case .reply(let letter):
                recipient = .sender
                text = Self.openingLine(for: letter.title)
            case .waiting(let letter):
                name = letter.recipientName
                text = try letters.body(of: letter.id)
                replaced = letter.id
            }
        } catch {
            app.notes?.errorMessage = (error as? LettersError)?.message ?? NotesModel.describe(error)
            return
        }
        savedText = text
        generation += 1
        self.source = source
    }

    /// Goes back to the note's latest text. Call it when the user comes back to the window,
    /// so that they see what they send.
    public func refresh() {
        guard case .note(let id) = source, screen == .writing,
              let newText = try? app.notes?.currentText(of: id), !newText.isIdentical(to: text)
        else { return }
        text = newText
        generation += 1
    }

    /// Forgets the letter. What was typed stays as a note. Returns false, and changes nothing,
    /// if it can't be saved and `confirmDiscard` says no. A letter that is on its way isn't
    /// stopped by this.
    @discardableResult
    public func stop(confirmDiscard: (_ reason: String) -> Bool = { _ in false }) -> Bool {
        if !save(), !confirmDiscard(saveFailure ?? "") { return false }
        saveTimer?.cancel()
        saveTimer = nil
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
        saveFailure = nil
        draft = nil
        replaced = nil
        return true
    }

    /// Shows Sent in the main window.
    public func showSent() { app.notes?.selectSidebar(.sent) }

    /// The title of an answer.
    static func openingLine(for title: String) -> String {
        if title.isEmpty { return "# " }
        return "# " + (title.lowercased().hasPrefix("re: ") ? title : "Re: \(title)") + "\n\n"
    }

    // MARK: Writing a reply

    /// Takes a change from the editor that was made for `generation`.
    public func edit(_ newText: String, generation: Int) {
        guard isTextEditable, screen == .writing, generation == self.generation, !newText.isIdentical(to: text) else { return }
        text = newText
        if saveTimer == nil {
            saveTimer = scheduler.schedule(after: NotesModel.autosaveDeadline) { [weak self] in self?.save() }
        }
    }

    /// Keeps what was typed as a note. Returns false if that failed.
    @discardableResult
    public func save() -> Bool {
        saveTimer?.cancel()
        saveTimer = nil
        guard isTextEditable, !text.isIdentical(to: savedText) else { return true }
        do {
            guard let vault = app.vault else { throw VaultError.Closed }
            if let draft {
                _ = try vault.saveNote(id: draft, loadedBody: savedText, title: title, body: text)
            } else {
                draft = try vault.createNote(parentId: nil, title: title, body: text).id
            }
            savedText = text
            saveFailure = nil
            app.notes?.takeInWrittenNote()
            return true
        } catch {
            saveFailure = NotesModel.describe(error)
            return false
        }
    }

    /// Deletes the note that kept the text, now that the letter does. Not if the user has gone
    /// on with it in the main window.
    private func removeDraft() {
        defer {
            draft = nil
            savedText = text
        }
        guard let draft, let vault = app.vault, app.notes?.openNoteID != draft,
              (try? vault.note(id: draft).body)?.isIdentical(to: text) == true
        else { return }
        try? vault.delete(id: draft)
        app.notes?.takeInWrittenNote()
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
            // The window may be open again with another letter.
            if !Task.isCancelled { task = nil }
        }
    }

    private func deliver() async throws(LettersError) {
        if letters.needsPassword {
            try await letters.unlock(password: password)
            // The window was closed before anything was written.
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
    private var recipientName: String {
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
        failure = nil
        failedField = nil
    }
}
