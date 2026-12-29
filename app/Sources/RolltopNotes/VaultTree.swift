import Foundation
import RolltopCore

/// A folder in the sidebar's tree.
public struct FolderNode: Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let children: [FolderNode]
}

/// A snapshot of the vault's folders and notes, without note bodies.
struct VaultTree {
    private var children: [UUID?: [Entry]] = [:]
    private var entries: [UUID: Entry] = [:]

    init() {}

    init(reading vault: any VaultProtocol) throws {
        for entry in try vault.entries() {
            entries[entry.id] = entry
            children[entry.parentId, default: []].append(entry)
        }
    }

    subscript(id: UUID) -> Entry? { entries[id] }

    var folders: [FolderNode] { folders(in: nil) }

    private func folders(in parent: UUID?) -> [FolderNode] {
        // Only the folders: comparing titles as the Finder does is slow, and every list sorts
        // its notes itself.
        (children[parent] ?? []).filter { $0.kind == .folder }.sorted { NoteOrder.titlesAscend($0, $1) }.map {
            FolderNode(id: $0.id, title: $0.title, children: folders(in: $0.id))
        }
    }

    var hasNotes: Bool { entries.values.contains { $0.kind == .note } }

    /// Every note, in no particular order.
    var allNotes: [Entry] {
        entries.values.filter { $0.kind == .note }
    }

    /// The notes directly in `folder`, in no particular order.
    func notes(in folder: UUID) -> [Entry] {
        (children[folder] ?? []).filter { $0.kind == .note }
    }

    /// Takes in what saving the note changed.
    mutating func update(_ note: Note) {
        let id = note.id
        guard var entry = entries[id] else { return }
        entry.title = note.title
        entry.editedAt = note.editedAt
        entry.version = note.version
        entries[id] = entry
        if let index = children[entry.parentId]?.firstIndex(where: { $0.id == id }) {
            children[entry.parentId]?[index] = entry
        }
    }

    /// Everything inside `folder`, at any depth.
    func contents(of folder: UUID) -> [Entry] {
        var found = children[folder] ?? []
        var index = 0
        while index < found.count {
            found += children[found[index].id] ?? []
            index += 1
        }
        return found
    }

    /// The folders around `id`, from the inside out.
    func ancestors(of id: UUID) -> [UUID] {
        var ancestors: [UUID] = []
        var current = entries[id]?.parentId
        while let folder = current {
            ancestors.append(folder)
            current = entries[folder]?.parentId
        }
        return ancestors
    }
}
