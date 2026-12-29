import Foundation
import RolltopCore
@testable import RolltopNotes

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
    /// Thrown when these notes are read.
    var noteErrors: [UUID: any Error] = [:]

    init(_ vault: Vault) { self.vault = vault }

    func updateNote(id: UUID, title: String, body: String) throws -> Note {
        if let updateError { throw updateError }
        updates += 1
        editedAt[id] = nil
        return try vault.updateNote(id: id, title: title, body: body)
    }

    func saveNote(id: UUID, loadedBody: String, title: String, body: String) throws -> SavedNote {
        if let updateError { throw updateError }
        updates += 1
        editedAt[id] = nil
        return try vault.saveNote(id: id, loadedBody: loadedBody, title: title, body: body)
    }

    func syncStatus(accountId: String) throws -> SyncStatus? { try vault.syncStatus(accountId: accountId) }

    func delete(id: UUID) throws {
        if let deleteError { throw deleteError }
        try vault.delete(id: id)
    }

    func entries() throws -> [Entry] { try vault.entries().map(dated) }
    func children(parentId: UUID?) throws -> [Entry] { try vault.children(parentId: parentId).map(dated) }
    func createFolder(parentId: UUID?, title: String) throws -> Entry { try vault.createFolder(parentId: parentId, title: title) }
    func createNote(parentId: UUID?, title: String, body: String) throws -> Note { try vault.createNote(parentId: parentId, title: title, body: body) }
    func entry(id: UUID) throws -> Entry { try vault.entry(id: id) }
    func maxNoteBytes() -> UInt64 { vault.maxNoteBytes() }
    func moveEntry(id: UUID, parentId: UUID?) throws -> Entry {
        if let moveError { throw moveError }
        return try vault.moveEntry(id: id, parentId: parentId)
    }
    func note(id: UUID) throws -> Note {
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
    func changeKey(newKey: Data) throws { try vault.changeKey(newKey: newKey) }
    func close() { vault.close() }
    func letters(mailbox: LetterMailbox) throws -> [LetterEntry] {
        mail.map(\.entry).filter { $0.mailbox == mailbox }.sorted { $0.date > $1.date }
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
    func unreadLetters() throws -> UInt32 { UInt32(mail.count { $0.entry.mailbox == .inbox && !$0.entry.isRead }) }
    func contacts() throws -> [Contact] { people }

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
