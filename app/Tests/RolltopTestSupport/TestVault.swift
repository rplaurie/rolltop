import Foundation
import RolltopCore
@testable import RolltopNotes
import Synchronization

/// `MAX_NOTE_BYTES` in rolltop-vault.
let maxNoteBytes = 1 << 20

/// Who wrote or got all letters of a `TestVault`.
let lettersContact = UUID()

extension Vault {
    func entry(id: UUID) throws -> Entry {
        guard let entry = try entries().first(where: { $0.id == id }) else { throw VaultError.NotFound(id: id) }
        return entry
    }

    /// The notes and folders that aren't in a folder.
    func topLevel() throws -> [Entry] { try entries().filter { $0.parentId == nil } }

    /// Replaces a note's text with what another Mac has written.
    func replace(_ id: UUID, with body: String) throws {
        _ = try saveNote(id: id, loadedBody: note(id: id).body, title: NoteTitle.title(of: body), body: body)
    }
}

/// A real vault that counts note updates and can be told to fail. Its letters and contacts are
/// made up, because only an exchange can put real ones into a vault.
final class TestVault: VaultProtocol, @unchecked Sendable {
    let vault: Vault
    var updateError: VaultError?
    var deleteError: VaultError?
    var moveError: VaultError?
    private(set) var updates = 0
    var mail: [Letter] = []
    var people: [Contact] = []
    /// Edited dates to report instead of the vault's, until the note's next edit.
    var editedAt: [UUID: Date] = [:]
    /// The same for both dates, for as long as the vault is open.
    var dates: [UUID: (created: Date?, edited: Date?)] = [:]
    /// Called before a note is read.
    var onNote: (UUID) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// The same for a draft.
    var onDraft: (UUID) -> Void = { _ in }
    /// Whose letters the drafts answer.
    var answeredContact: UUID?
    /// Thrown when these notes are read.
    var noteErrors: [UUID: any Error] = [:]
    private let reads = Mutex<[String]>([])

    init(_ vault: Vault) { self.vault = vault }

    /// What has been read since the last call, in that order.
    func takeReads() -> [String] {
        reads.withLock { reads in
            defer { reads = [] }
            return reads
        }
    }

    private func didRead(_ part: String) { reads.withLock { $0.append(part) } }

    func saveNote(id: UUID, loadedBody: String, title: String, body: String) throws -> SavedNote {
        if let updateError { throw updateError }
        updates += 1
        editedAt[id] = nil
        return try vault.saveNote(id: id, loadedBody: loadedBody, title: title, body: body)
    }

    func backup(accountId: String) throws -> Backup { try vault.backup(accountId: accountId) }

    func delete(id: UUID) throws {
        if let deleteError { throw deleteError }
        try vault.delete(id: id)
    }

    func entries() throws -> [Entry] {
        didRead("entries")
        return try vault.entries().map(dated)
    }
    func createFolder(parentId: UUID?, title: String) throws -> Entry { try vault.createFolder(parentId: parentId, title: title) }
    func createNote(parentId: UUID?, title: String, body: String) throws -> Note { try vault.createNote(parentId: parentId, title: title, body: body) }
    func entry(id: UUID) throws -> Entry { try vault.entry(id: id) }
    func moveEntry(id: UUID, parentId: UUID?) throws -> Entry {
        if let moveError { throw moveError }
        return try vault.moveEntry(id: id, parentId: parentId)
    }
    func note(id: UUID) throws -> Note {
        didRead("note")
        onNote(id)
        if let error = noteErrors[id] { throw error }
        var note = try vault.note(id: id)
        if let dates = dates[id] { (note.createdAt, note.editedAt) = dates }
        return note
    }
    func recentNotes(limit: UInt32) -> [Entry] {
        if editedAt.isEmpty { return vault.recentNotes(limit: limit) }
        let notes = vault.recentNotes(limit: .max).map(dated)
        return Array(notes.sorted { $0.editedAt ?? .distantPast > $1.editedAt ?? .distantPast }.prefix(Int(limit)))
    }
    func renameFolder(id: UUID, title: String) throws -> Entry { try vault.renameFolder(id: id, title: title) }
    func search(query: String) -> [Entry] { vault.search(query: query) }
    func unreadableRecords() -> [UUID] { vault.unreadableRecords() }
    func learnedWords() throws -> [String] { try vault.learnedWords() }
    func setWordLearned(word: String, isLearned: Bool) throws { try vault.setWordLearned(word: word, isLearned: isLearned) }
    func changeKey(newKey: Data) throws { try vault.changeKey(newKey: newKey) }
    func close() {
        onClose()
        vault.close()
    }
    func letters(mailbox: LetterMailbox) throws -> [LetterEntry] {
        didRead(mailbox == .inbox ? "inbox" : "sent")
        return mail.lazy.map(\.entry).filter { $0.mailbox == mailbox }.sorted { $0.date > $1.date }
    }
    func letter(id: UUID) throws -> Letter {
        guard let letter = mail.first(where: { $0.entry.id == id }) else { throw VaultError.NotFound(id: id) }
        return letter
    }
    func markLetterRead(id: UUID) throws {
        guard let index = mail.firstIndex(where: { $0.entry.id == id }) else { throw VaultError.NotFound(id: id) }
        mail[index].entry.isRead = true
    }
    func deleteLetter(id: UUID) throws {
        if let deleteError { throw deleteError }
        guard let index = mail.firstIndex(where: { $0.entry.id == id }) else { throw VaultError.NotFound(id: id) }
        mail.remove(at: index)
    }
    func unreadLetters() throws -> UInt32 {
        didRead("unread")
        return UInt32(mail.count { $0.entry.mailbox == .inbox && !$0.entry.isRead })
    }
    func drafts() throws -> [DraftEntry] {
        didRead("drafts")
        return try vault.drafts()
    }
    /// The core finds the contact by the account, which is made up here.
    func draft(id: UUID) throws -> Draft {
        didRead("draft")
        onDraft(id)
        var draft = try vault.draft(id: id)
        if let answeredContact { draft.entry.answers?.contact = answeredContact }
        return draft
    }
    /// Of whoever wrote the letters.
    func writerAddress(letter: UUID) throws -> String? { people.first { $0.id == lettersContact }?.address }
    func answerTo(letter: UUID) throws -> LetterAnswer {
        let entry = try self.letter(id: letter).entry
        return LetterAnswer(letter: letter, contact: lettersContact, name: entry.name, accountId: "AAAAAAAAAAAAAAAAAAAAAA")
    }
    func saveDraft(id: UUID?, loadedBody: String, title: String, body: String, answers: LetterAnswer?) throws -> Draft {
        if let updateError { throw updateError }
        updates += 1
        return try vault.saveDraft(id: id, loadedBody: loadedBody, title: title, body: body, answers: answers)
    }
    func moveDraft(id: UUID, parentId: UUID?, loadedBody: String, title: String, body: String) throws -> Note? {
        if let moveError { throw moveError }
        return try vault.moveDraft(id: id, parentId: parentId, loadedBody: loadedBody, title: title, body: body)
    }
    func deleteDraft(id: UUID, knownBody: String?) throws -> Bool {
        if let deleteError { throw deleteError }
        return try vault.deleteDraft(id: id, knownBody: knownBody)
    }
    func contacts() throws -> [Contact] {
        didRead("contacts")
        return people
    }

    private func dated(_ entry: Entry) -> Entry {
        var entry = entry
        if let date = editedAt[entry.id] { entry.editedAt = date }
        if let dates = dates[entry.id] { (entry.createdAt, entry.editedAt) = dates }
        return entry
    }

    /// Adds a note the way the app does, with its title from the first line.
    func add(_ body: String, in folder: UUID? = nil) throws -> UUID {
        try vault.createNote(parentId: folder, title: NoteTitle.title(of: body), body: body).id
    }

    func addFolder(_ title: String, in parent: UUID? = nil) throws -> UUID {
        try vault.createFolder(parentId: parent, title: title).id
    }

    func body(_ id: UUID) throws -> String { try vault.note(id: id).body }
}
