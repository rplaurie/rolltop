import Foundation
import RolltopCore
import Testing

/// Calls and records of each kind get through to Rust and back.
@Test func theBindingsReachRust() throws {
    #expect(newPasswordMinChars() == 10)

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appending(path: "vault").path
    #expect(throws: VaultError.InvalidKey) { try Vault.open(path: path, key: Data(count: 31)) }
    let vault = try Vault.open(path: path, key: Data(repeating: 1, count: 32))
    defer { vault.close() }

    let start = Date.now
    let folder = try vault.createFolder(parentId: nil, title: "Folder")
    let note = try vault.createNote(parentId: folder.id, title: "Tïtle 😀", body: "Body")
    #expect(try vault.note(id: note.id) == note)
    #expect(note.parentId == folder.id && note.title == "Tïtle 😀" && note.conflictOf == nil)
    #expect(abs(try #require(note.createdAt).timeIntervalSince(start)) < 60 && note.editedAt == note.createdAt)
    let entries = try vault.entries()
    #expect(entries.first { $0.id == folder.id } == folder && folder.kind == .folder && folder.createdAt == nil)
    #expect(entries.first { $0.id == note.id }?.kind == .note && entries.count == 2)
    let unknown = UUID()
    #expect(throws: VaultError.NotFound(id: unknown)) { try vault.note(id: unknown) }
}
