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
        var pending: [UUID?] = [nil]
        while let parent = pending.popLast() {
            let list = try vault.children(parentId: parent).sorted(by: Self.titleOrder)
            children[parent] = list
            for entry in list {
                entries[entry.id] = entry
                if entry.kind == .folder { pending.append(entry.id) }
            }
        }
    }

    subscript(id: UUID) -> Entry? { entries[id] }

    var folders: [FolderNode] { folders(in: nil) }

    private func folders(in parent: UUID?) -> [FolderNode] {
        (children[parent] ?? []).filter { $0.kind == .folder }.map {
            FolderNode(id: $0.id, title: $0.title, children: folders(in: $0.id))
        }
    }

    var allNotes: [Entry] {
        entries.values.filter { $0.kind == .note }.sorted(by: Self.titleOrder)
    }

    func notes(in folder: UUID) -> [Entry] {
        (children[folder] ?? []).filter { $0.kind == .note }.sorted(by: Self.titleOrder)
    }

    mutating func update(_ id: UUID, title: String, editedAt: Date?) {
        guard var entry = entries[id] else { return }
        entry.title = title
        entry.editedAt = editedAt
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

    private static func titleOrder(_ a: Entry, _ b: Entry) -> Bool {
        switch a.title.localizedStandardCompare(b.title) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: a.id.uuidString < b.id.uuidString
        }
    }
}
