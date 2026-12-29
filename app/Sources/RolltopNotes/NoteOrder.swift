import Foundation
import RolltopCore

/// How All Notes and the folders sort their notes: by what, and which way.
public struct NoteOrder: Equatable, Sendable {
    /// What notes can be sorted by. The raw values are saved in the user's
    /// settings, so don't change them.
    public enum Key: String, CaseIterable, Identifiable, Sendable {
        case edited
        case created
        case title

        public var id: Self { self }

        public var name: String {
            switch self {
            case .edited: "Last Edited"
            case .created: "Date Created"
            case .title: "Title"
            }
        }
    }

    public private(set) var key: Key = .edited
    /// False for a key's usual direction: dates newest first, titles from A to Z.
    public private(set) var isReversed = false

    public init() {}

    /// Sorts by `key` in its usual direction, or reverses the order if it's
    /// already sorted by that.
    mutating func choose(_ key: Key) {
        isReversed = key == self.key && !isReversed
        self.key = key
    }

    /// Whether later dates or titles are further down.
    public var isAscending: Bool { (key == .title) != isReversed }

    public var directionName: String {
        switch key {
        case .edited, .created: isReversed ? "Oldest first" : "Newest first"
        case .title: isReversed ? "Z to A" : "A to Z"
        }
    }

    // MARK: Sorting

    func sorted(_ notes: [Entry]) -> [Entry] {
        switch key {
        case .edited: sorted(notes, by: \.editedAt)
        case .created: sorted(notes, by: \.createdAt)
        case .title:
            notes.indices.sorted { Self.titlesAscend(notes[$0], notes[$1], reversed: isReversed) }.map { notes[$0] }
        }
    }

    /// Equal dates are sorted by title from A to Z, whichever way the dates go.
    /// So are the notes without a date, after all others.
    private func sorted(_ notes: [Entry], by date: (Entry) -> Date?) -> [Entry] {
        // Sorting moves everything many times, and entries are slow to copy. Numbers aren't.
        let dates = notes.map { date($0)?.timeIntervalSinceReferenceDate }
        return notes.indices.sorted { a, b in
            switch (dates[a], dates[b]) {
            case (let a?, let b?) where a != b: (a > b) != isReversed
            case (_?, nil): true
            case (nil, _?): false
            default: Self.titlesAscend(notes[a], notes[b])
            }
        }.map { notes[$0] }
    }

    /// Compares titles as they are shown, the way the Finder sorts names. Equal
    /// titles always have the same order, so a list doesn't shuffle them.
    static func titlesAscend(_ a: Entry, _ b: Entry, reversed: Bool = false) -> Bool {
        switch displayTitle(a.title).localizedStandardCompare(displayTitle(b.title)) {
        case .orderedAscending: !reversed
        case .orderedDescending: reversed
        case .orderedSame: a.id.uuidString < b.id.uuidString
        }
    }

    // MARK: Saving

    private static let keyDefault = "noteSortKey"
    private static let reversedDefault = "noteSortReversed"

    /// The saved order, or the default one if there is none.
    init(savedIn defaults: UserDefaults) {
        guard let key = defaults.string(forKey: Self.keyDefault).flatMap(Key.init) else { return }
        self.key = key
        isReversed = defaults.bool(forKey: Self.reversedDefault)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(key.rawValue, forKey: Self.keyDefault)
        defaults.set(isReversed, forKey: Self.reversedDefault)
    }
}

/// What to call a note or folder in the UI.
public func displayTitle(_ title: String) -> String {
    title.isEmpty ? "New Note" : title
}
