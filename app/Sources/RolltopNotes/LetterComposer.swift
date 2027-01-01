import Foundation
import Observation
import RolltopCore
import RolltopEditor

/// Writing a letter: its text, and whom it goes to. `LetterComposers` has one of these for each window.
///
/// A letter starts blank, as a copy of a note, as a reply or as a draft. Once the user has
/// changed the text, a draft keeps it until it's sent, so going elsewhere never loses it.
/// Without a change there is nothing to keep.
///
/// Sending closes the letter at once. From then on it is in Sent, and `LettersModel.returned`
/// says if it can't be delivered.
///
/// `LetterMemory` keeps whom the letter was for.
@MainActor
@Observable
public final class LetterComposer {
    public enum Source: Equatable, Sendable {
        case blank
        case note(UUID)
        case draft(UUID)
        case reply(LetterEntry)
        /// A letter in the outbox, to send it to someone else. Its text stays there until then.
        case waiting(WaitingLetter)
    }

    public enum Recipient: Hashable, Sendable {
        /// Whoever has the typed name and address.
        case person
        case contact(UUID)
        /// Whoever wrote the letter that this one replies to.
        case sender
    }

    /// What a failure can be about.
    public enum Field: Hashable, Sendable {
        case recipient, name, address, ownAddress, password, text
        /// There is none, and only an account can send letters.
        case account
    }

    /// Nil while no letter is being written.
    public private(set) var source: Source? {
        didSet {
            // Tells the window, which shows the letter and asks before it goes elsewhere.
            app.setLetter(source == nil ? nil : LetterLink(
                leave: { [weak self] in self?.leave() ?? true }, takeInDraft: { [weak self] in self?.takeInSyncedDraft() }
            ), inWindow: window)
        }
    }
    /// Whether the user is asked if the letter should really be discarded.
    public var isAskingToDiscard = false
    public var recipient = Recipient.person
    /// What was typed for someone new. Fields show `shownName` and `shownAddress`.
    public var name = ""
    public var address = ""
    /// For the name that the user is typing.
    public let suggestions = ContactSuggestions()
    /// Asked for only if letters aren't turned on on this Mac.
    public var password = ""
    /// Whether the user has tried to send the letter while they are off. Asking before that would
    /// move the text while they write, because letters can be turned off at any time.
    private var hasAskedForPassword = false
    /// The user's own address, which goes into the letter. Asked for only if they signed in with a
    /// version of Rolltop that didn't keep it, and once: after that, Rolltop knows it.
    public var ownAddress = ""
    private var hasAskedForOwnAddress = false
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
    /// Why the text couldn't be kept as a draft.
    public private(set) var saveFailure: String?
    /// True after the letter had to stay because its text couldn't be kept.
    public var isLeavingBlocked = false

    /// Goes up with every letter that is sent from any window, so that one of them can say so.
    public var sentCount: Int { memory.sentCount }

    private var task: Task<Void, Never>?
    /// A letter in the outbox that the next one takes the place of.
    @ObservationIgnored private var replaced: UUID?
    /// The draft that keeps the text.
    @ObservationIgnored private var draft: UUID?
    /// The text that is in `draft`, or in none.
    @ObservationIgnored private var savedText = ""
    /// The text that needs no draft: what the letter began with, or what has been sent. Nil if
    /// it began as a draft.
    @ObservationIgnored private var keptText: String?
    /// The letter that this one answers.
    private var answers: LetterAnswer?
    /// Whether the draft was sent, deleted or moved on another Mac. The text stays on screen,
    /// and gets a draft again if the user changes it.
    public private(set) var isDraftGone = false
    @ObservationIgnored private var saveTimer: (any ScheduledAction)?
    @ObservationIgnored private var takeInTimer: (any ScheduledAction)?
    /// The editor that shows the letter.
    @ObservationIgnored public weak var editor: MarkdownEditorController?
    /// Whether the list of drafts doesn't know yet what happened to `draft`.
    @ObservationIgnored private var isListOutdated = false

    /// The window that the letter is written in. Nil for the first one, whose notes get another id when
    /// they open again.
    @ObservationIgnored private let window: NotesModel.ID?
    @ObservationIgnored private let memory: LetterMemory
    @ObservationIgnored private let app: AppModel
    public let letters: LettersModel
    @ObservationIgnored private let scheduler: any Scheduler

    init(app: AppModel, letters: LettersModel, scheduler: any Scheduler, window: NotesModel.ID?, memory: LetterMemory) {
        self.app = app
        self.letters = letters
        self.scheduler = scheduler
        self.window = window
        self.memory = memory
    }

    /// The notes of the window that the letter is written in. Nil while the vault is closed.
    public var notes: NotesModel? {
        if let window { app.notes(inWindow: window) } else { app.notes }
    }

    public var isSending: Bool { task != nil }
    public var asksForPassword: Bool { hasAskedForPassword && letters.needsPassword }
    public var asksForOwnAddress: Bool { hasAskedForOwnAddress && letters.needsAddress }
    /// Empty if the letter has none.
    public var title: String { LetterTitle.title(of: text) }
    public var contacts: [Contact] { app.notes?.mailbox.contacts ?? [] }
    /// Whether the text is on screen and can be changed now.
    public var canEdit: Bool { source != nil && !isSending }

    // MARK: Opening and closing

    /// Whether starting `source` elsewhere would write or send the same letter twice. A note can be
    /// sent to several people at once.
    func isWriting(_ source: Source) -> Bool {
        switch source {
        case .blank, .note: return false
        case .draft(let id): return draft == id
        case .reply(let letter):
            if case .reply(let own) = self.source, own.id == letter.id { return true }
            return answers?.letter == letter.id
        case .waiting(let letter): return replaced == letter.id
        }
    }

    /// Starts a letter. One that wasn't sent makes room for it, unless its text would be lost.
    public func start(_ source: Source) {
        if source != .blank && source == self.source { return }
        guard leave() else { return }
        do {
            guard let notes else { return }
            switch source {
            case .blank: text = ""
            case .note(let id): text = Self.copy(of: try notes.currentText(of: id))
            case .draft(let id):
                let stored = try notes.vault.draft(id: id)
                text = stored.body
                draft = id
                answers = stored.entry.answers
            case .reply(let letter):
                text = Self.openingLine(for: letter.title)
                answers = try? notes.vault.answerTo(letter: letter.id)
            case .waiting(let letter): text = try letters.body(of: letter.id)
            }
        } catch {
            notes?.errorMessage = (error as? LettersError)?.message ?? NotesModel.describe(error)
            notes?.mailbox.reloadDrafts()
            return
        }
        keptText = text
        switch source {
        case .blank: break
        case .note(let id):
            if let addressee = memory.addressees.removeValue(forKey: id) { address(to: addressee) }
        case .draft(let id):
            keptText = nil
            if answers != nil { recipient = .sender }
            if let addressee = memory.addressees.removeValue(forKey: id) { address(to: addressee) }
        case .reply: recipient = .sender
        case .waiting(let letter):
            name = letter.recipientName
            replaced = letter.id
            letters.dismissReturned(letter.id)
            if let addressee = memory.sentAddressees[letter.id] { address(to: addressee) }
        }
        savedText = text
        generation += 1
        self.source = source
        // What was wrong with it is about whom it went to.
        if case .waiting(let letter) = source, letter.status == .noSuchPerson {
            if recipient == .person {
                fail("Nobody has this name and address, or they haven’t turned on letters. Check both.", in: .name)
            } else {
                fail("“\(recipientName)” can’t get letters any more. They may have given up their account or turned off letters.", in: .recipient)
            }
        }
    }

    /// Forgets the letter. What was typed stays as a draft. Returns false, and changes nothing,
    /// if it can't be saved and `confirmDiscard` says no.
    @discardableResult
    public func stop(confirmDiscard: (_ reason: String) -> Bool = { _ in false }) -> Bool {
        guard source != nil else { return true }
        if !save(), !confirmDiscard(saveFailure ?? "") { return false }
        rememberAddressee()
        forget()
        return true
    }

    /// Closes the letter as `stop` does. If the text can't be kept, the user is asked about it
    /// in its window.
    @discardableResult
    public func leave() -> Bool {
        if stop() { return true }
        isLeavingBlocked = true
        return false
    }

    /// Keeps the letter as a draft and closes it. The user asked for that, so a copy that wasn't
    /// changed is kept too.
    public func saveDraft() {
        if hasText {
            keptText = nil
            if draft == nil || isDraftGone { savedText = "" }
        }
        leave()
    }

    /// Closes the letter without what couldn't be kept as a draft.
    public func closeWithoutSaving() {
        rememberAddressee()
        forget()
    }

    /// Discards the letter, and asks first if the user has typed something.
    public func requestDiscard() {
        guard source != nil else { return }
        let hasTyped = if let keptText { !text.isIdentical(to: keptText) } else { hasText }
        if hasTyped { isAskingToDiscard = true } else { discard() }
    }

    /// Closes the letter and deletes its draft. What it was copied from stays.
    public func discard() {
        guard source != nil else { return }
        removeDraft()
        forget()
    }

    /// Whether there is more than the marks of an empty heading.
    private var hasText: Bool { text.contains { !$0.isWhitespace && $0 != "#" } }

    private func forget() {
        saveTimer?.cancel()
        saveTimer = nil
        takeInTimer?.cancel()
        takeInTimer = nil
        if isListOutdated {
            isListOutdated = false
            notes?.mailbox.reloadDrafts()
        }
        task?.cancel()
        task = nil
        clearFailure()
        source = nil
        hasAskedForPassword = false
        isAskingToDiscard = false
        recipient = .person
        name = ""
        address = ""
        suggestions.close()
        password = ""
        hasAskedForOwnAddress = false
        ownAddress = ""
        text = ""
        savedText = ""
        keptText = nil
        answers = nil
        isDraftGone = false
        saveFailure = nil
        isLeavingBlocked = false
        draft = nil
        replaced = nil
    }

    // MARK: Whom it was for

    /// Remembers whom the letter is for.
    private func rememberAddressee() {
        guard letters.hasAccount else { return }
        // Its text is in the draft that keeps it, or else still in the note it was copied from.
        let original: UUID? = if case .note(let id) = source { id } else { nil }
        // A draft remembers by itself whom it answers.
        guard let id = draft ?? original, recipient != .sender else { return }
        guard recipient != .person || !name.isEmpty || !address.isEmpty else { return }
        // The contact may be gone by the time that the letter is opened again.
        memory.addressees[id] = LetterMemory.Addressee(recipient: recipient, name: shownName, address: shownAddress)
    }

    private func address(to addressee: LetterMemory.Addressee) {
        name = addressee.name
        address = addressee.address
        if case .contact(let id) = addressee.recipient, contacts.contains(where: { $0.id == id }) {
            recipient = addressee.recipient
        }
    }

    /// Forgets whom the letter is for. See `LetterComposers.forgetAddressees`.
    func forgetAddressee() {
        task?.cancel()
        task = nil
        name = ""
        address = ""
        suggestions.close()
        password = ""
        hasAskedForPassword = false
        ownAddress = ""
        hasAskedForOwnAddress = false
        // It can say their name.
        clearFailure()
        if case .contact = recipient { recipient = .person }
    }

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
        guard source != nil, generation == self.generation, !newText.isIdentical(to: text) else { return }
        text = newText
        // These are above the text, and don't move it.
        if failure != nil, failedField == nil || failedField == .text { clearFailure() }
        if saveTimer == nil {
            saveTimer = scheduler.schedule(after: NotesModel.autosaveDeadline) { [weak self] in self?.save() }
        }
    }

    /// Keeps what was typed as a draft, if there is anything new. Returns false if that failed.
    @discardableResult
    public func save() -> Bool {
        saveTimer?.cancel()
        saveTimer = nil
        if text.isIdentical(to: savedText) {
            clearSaveFailure()
            return true
        }
        if let keptText, text.isIdentical(to: keptText) {
            // The user has undone everything.
            removeDraft()
            return true
        }
        do {
            guard let vault = app.notes?.vault else { throw VaultError.Closed }
            draft = try vault.saveDraft(
                id: draft, loadedBody: savedText, title: title, body: text, answers: answers
            ).entry.id
            savedText = text
            if isDraftGone { isDraftGone = false }
            clearSaveFailure()
            draftChanged()
            return true
        } catch {
            saveFailure = NotesModel.describe(error)
            return false
        }
    }

    /// Deletes the draft that kept the text, now that it isn't needed. Not if it has been
    /// changed on another Mac.
    private func removeDraft() {
        let kept = savedText
        defer {
            draft = nil
            savedText = text
            keptText = text
            clearSaveFailure()
        }
        guard let draft, let vault = app.notes?.vault else { return }
        _ = try? vault.deleteDraft(id: draft, knownBody: kept)
        draftChanged()
    }

    /// Lets the draft sync. The list that the letter covers has it once the letter closes.
    private func draftChanged() {
        isListOutdated = true
        notes?.draftDidChange()
    }

    /// Shows what a sync has changed in the draft, as `NotesModel` does for the open note.
    private func takeInSyncedDraft() {
        takeInTimer?.cancel()
        takeInTimer = nil
        guard let draft, !isSending, let vault = app.notes?.vault else { return }
        let hasUnsavedText = !text.isIdentical(to: savedText)
        let body: String
        do {
            body = try vault.draft(id: draft).body
        } catch VaultError.NotFound {
            // Text that was typed brings the draft back.
            if hasUnsavedText { save() } else if !isDraftGone { isDraftGone = true }
            return
        } catch {
            // The next save says what is wrong.
            return
        }
        if isDraftGone { isDraftGone = false }
        if body.isIdentical(to: savedText) { return }
        if body.isIdentical(to: text) {
            savedText = body
            return
        }
        if hasUnsavedText {
            // The typed text keeps the draft, and the other one becomes a conflict copy.
            save()
            return
        }
        switch editor?.replaceText(text, with: body) ?? .notShown {
        case .done:
            text = body
        case .notShown:
            text = body
            generation += 1
        case .busy:
            takeInTimer = scheduler.schedule(after: NotesModel.busyDelay) { [weak self] in self?.takeInSyncedDraft() }
            return
        }
        savedText = body
    }

    /// Setting it to nil again would draw the letter again.
    private func clearSaveFailure() {
        if saveFailure != nil { saveFailure = nil }
    }

    // MARK: Sending

    /// Sends the letter as it is shown, or says what is still missing. It can't be taken back.
    public func send() {
        guard !isSending, source != nil else { return }
        clearFailure()
        guard letters.hasAccount else { return fail("You need an account to send letters.", in: .account) }
        if recipient == .person {
            if Self.isBlank(name) { return fail("Write the name of whoever gets the letter.", in: .name) }
            if Self.isBlank(address) { return fail("Write their address too.", in: .address) }
        }
        guard hasText else { return fail("There’s nothing in this letter yet.", in: .text) }
        // Both show at once, so that the letter doesn't ask twice.
        if letters.needsPassword { hasAskedForPassword = true }
        if letters.needsAddress {
            hasAskedForOwnAddress = true
            if Self.isBlank(ownAddress) {
                return fail("Your letters now say your address, like an envelope. Type the address of your account to send this one.", in: .ownAddress)
            }
        }
        if letters.needsPassword {
            if password.isEmpty {
                return fail("Letters are off on this Mac. Type the password of your account to turn them on and send the letter.", in: .password)
            }
        }
        task = Task {
            do throws(LettersError) {
                try await deliver()
            } catch {
                if !Task.isCancelled { show(error) }
            }
            // The letter is closed by now, or there is another one.
            if Task.isCancelled { return }
            task = nil
            takeInSyncedDraft()
        }
    }

    /// Goes back to writing while the password is being checked. Nothing is sent before that. Returns
    /// whether there was anything to stop.
    @discardableResult
    public func stopSending() -> Bool {
        guard let task else { return false }
        task.cancel()
        self.task = nil
        password = ""
        takeInSyncedDraft()
        return true
    }

    /// What Esc does: first it stops sending, then it closes the letter.
    public func escape() {
        if !stopSending() { leave() }
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private func deliver() async throws(LettersError) {
        if letters.needsAddress {
            guard try await letters.setAddress(ownAddress) else {
                return fail("This isn’t the address of your account. Type it as you do when you sign in, with the same commas.", in: .ownAddress)
            }
            ownAddress = ""
            if Task.isCancelled { return }
        }
        if letters.needsPassword {
            try await letters.unlock(password: password)
            // The user has gone back to writing, or closed the letter.
            if Task.isCancelled { return }
            password = ""
        }
        let id = try letters.write(to: target, title: title, body: text)
        if let replaced {
            try? letters.discard(replaced)
        }
        memory.sentAddressees[id] = sentAddressee
        // The letter has the text now.
        removeDraft()
        memory.sentCount += 1
        forget()
    }

    /// Whom the letter goes to, for the case that nobody has this name and address.
    private var sentAddressee: LetterMemory.Addressee {
        let recipient: Recipient = switch target {
        case .contact(let id): .contact(id)
        case .reply: answers?.contact.map { .contact($0) } ?? .person
        case .person: .person
        }
        return LetterMemory.Addressee(recipient: recipient, name: recipientName, address: shownAddress)
    }

    private var target: LetterRecipient {
        switch recipient {
        case .contact(let id): return .contact(id: id)
        case .person: return .person(name: name, address: address)
        case .sender:
            // The letter may have been deleted since.
            if let answers, app.notes?.mailbox.hasLetter(answers.letter) == false, let contact = answers.contact {
                return .contact(id: contact)
            }
            if case .reply(let letter) = source { return .reply(letter: letter.id) }
            return answers.map { .reply(letter: $0.letter) } ?? .person(name: name, address: address)
        }
    }

    /// Whom the letter goes to, for the user.
    public var recipientName: String {
        switch (recipient, source) {
        case (.contact(let id), _): contacts.first { $0.id == id }?.name ?? ""
        case (.sender, .reply(let letter)): letter.name
        case (.sender, _): answers?.name ?? ""
        default: name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The contact that the letter goes to. Nil for a name and address that were typed.
    private var recipientContact: Contact? {
        let id: UUID? = switch recipient {
        case .person: nil
        case .contact(let id): id
        case .sender: answers?.contact
        }
        return id.flatMap { id in contacts.first { $0.id == id } }
    }

    /// The name in its field. Changing that of a contact makes it someone new, whose address
    /// isn't the contact's.
    public var shownName: String {
        get { if case .contact = recipient { recipientName } else { name } }
        set {
            guard newValue != shownName else { return }
            if case .contact = recipient {
                recipient = .person
                address = ""
            }
            name = newValue
            suggestions.search(newValue, in: contacts)
        }
    }

    /// The address in its field, or that of whoever wrote the letter that this one answers. Empty if
    /// it isn't known. Changing that of a contact keeps only their name.
    public var shownAddress: String {
        get { recipient == .person ? address : recipientContact?.address ?? "" }
        set {
            guard newValue != shownAddress else { return }
            if case .contact = recipient {
                name = recipientName
                recipient = .person
            }
            address = newValue
        }
    }

    /// Whether the user has whoever gets the letter in their contacts, also if they typed the name
    /// and address again.
    public var isInContacts: Bool {
        guard recipient == .person else { return recipientContact != nil }
        let name = recipientName
        if name.isEmpty || Self.isBlank(address) { return false }
        let typed = Self.withoutSpaces(address)
        return contacts.contains { contact in
            guard let known = contact.address, contact.name.compare(name, options: .caseInsensitive) == .orderedSame else { return false }
            return Self.withoutSpaces(known).compare(typed, options: .caseInsensitive) == .orderedSame
        }
    }

    /// Spaces and line breaks don't matter in an address.
    private static func withoutSpaces(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// Takes the user's choice.
    public func choose(_ recipient: Recipient) {
        if self.recipient != recipient { self.recipient = recipient }
        if case .contact = recipient { (name, address) = ("", "") }
        suggestions.close()
        if [.recipient, .name, .address].contains(failedField) { clearFailure() }
    }

    // MARK: Failures

    /// The user has changed a field and left it, so what was wrong with it may not be any more.
    /// Until then the failure stays, or the fields would move while they type.
    public func didEdit(_ field: Field) {
        if failedField == field || field == .name && failedField == .recipient { clearFailure() }
    }

    private func show(_ error: LettersError) {
        let field: Field? = switch error {
        case .Recipient(.TooShort(let field, _)), .Recipient(.TooLong(let field, _)),
             .Recipient(.UnsupportedCharacter(let field)):
            field == .name ? .name : .address
        case .ToYourself: recipient == .person ? .name : .recipient
        case .WrongPassword: .password
        case .NotFound: .recipient
        default: nil
        }
        if error == .NotFound, recipient == .sender {
            // The letter and whoever wrote it are gone.
            name = recipientName
            recipient = .person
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
