import Foundation

/// A place in the "Move to" menu that a note can go to.
public struct MoveDestination: Identifiable, Equatable {
    /// How far the menu indents at most. Folders deeper down name their parent
    /// instead.
    static let deepestIndent = 10
    /// The longest title that the menu shows in full.
    static let longestTitle = 50

    /// Nil is the top level.
    public let folder: UUID?
    public let title: String
    /// How many levels to indent the title by.
    public let indent: Int
    /// Where the folder is, if its title and indent don't tell.
    public let detail: String?
    /// Whether the note is here already.
    public let isCurrent: Bool

    public var id: UUID? { folder }

    /// The top level, then every folder in the sidebar's order. `current` is the
    /// folder that the note is in. A draft isn't in any of these places.
    static func all(in folders: [FolderNode], current: UUID?, isDraft: Bool = false) -> [MoveDestination] {
        let places = flatten(folders, path: [])
        let details = details(of: places)
        let topLevel = MoveDestination(folder: nil, title: "All Notes", indent: 0, detail: nil, isCurrent: current == nil && !isDraft)
        return [topLevel] + places.map { place in
            MoveDestination(
                folder: place.id,
                title: place.title,
                indent: min(place.path.count, deepestIndent),
                detail: details[place.id],
                isCurrent: place.id == current
            )
        }
    }

    /// A folder with the titles of the folders around it, from the outside in.
    private struct Place {
        let id: UUID
        let title: String
        let path: [String]
    }

    private static func flatten(_ folders: [FolderNode], path: [String]) -> [Place] {
        folders.flatMap { folder in
            let title = shortened(folder.title)
            return [Place(id: folder.id, title: title, path: path)] + flatten(folder.children, path: path + [title])
        }
    }

    /// Tells folders with the same title apart, by as much of their paths as that
    /// takes. Folders with the same path as well are numbered in their order.
    private static func details(of places: [Place]) -> [UUID: String] {
        var details: [UUID: String] = [:]
        for namesakes in Dictionary(grouping: places, by: \.title).values {
            guard namesakes.count > 1 || namesakes[0].path.count > deepestIndent else { continue }
            let samePath = Dictionary(grouping: namesakes, by: \.path)
            var length = 1
            while Set(samePath.keys.map { $0.suffix(length) }).count < samePath.count { length += 1 }
            for (path, twins) in samePath {
                let location = path.isEmpty ? "Top level" : "In " + path.suffix(length).joined(separator: " › ")
                for (index, twin) in twins.enumerated() {
                    details[twin.id] = twins.count == 1 ? location : "\(location), \(index + 1) of \(twins.count)"
                }
            }
        }
        return details
    }

    /// Leaves out the middle of a long title, so it can't make the menu too wide.
    private static func shortened(_ title: String) -> String {
        guard title.count > longestTitle else { return title }
        let half = (longestTitle - 1) / 2
        return "\(title.prefix(half))…\(title.suffix(half))"
    }
}
