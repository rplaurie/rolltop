import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@Suite struct NoteOrderTests {
    private func note(_ title: String, created: Double? = nil, edited: Double? = nil, id: UUID = UUID()) -> Entry {
        Entry(
            id: id,
            kind: .note,
            parentId: nil,
            title: title,
            version: 1,
            createdAt: created.map(Date.init(timeIntervalSince1970:)),
            editedAt: edited.map(Date.init(timeIntervalSince1970:)),
            conflictOf: nil
        )
    }

    /// The order after choosing `keys` one after the other.
    private func order(_ keys: NoteOrder.Key...) -> NoteOrder {
        var order = NoteOrder()
        for key in keys { order.choose(key) }
        return order
    }

    /// The titles as `order` sorts them, whatever order they start in.
    private func titles(of notes: [Entry], in order: NoteOrder) -> [String] {
        let sorted = order.sorted(notes)
        #expect(order.sorted(notes.reversed()) == sorted)
        return sorted.map(\.title)
    }

    // MARK: Choosing

    @Test func startsWithTheLastEditedFirst() {
        let order = NoteOrder()
        #expect(order.key == .edited)
        #expect(!order.isReversed)
        #expect(order.directionName == "Newest first")
    }

    @Test func choosingTheCurrentKeyAgainReversesIt() {
        #expect(order(.edited).isReversed)
        #expect(order(.edited).directionName == "Oldest first")
        #expect(order(.edited, .edited) == NoteOrder())
        #expect(order(.title).directionName == "A to Z")
        #expect(order(.title, .title).directionName == "Z to A")
        // Another key starts in its usual direction.
        #expect(order(.title, .title, .created).key == .created)
        #expect(!order(.title, .title, .created).isReversed)
    }

    @Test func theArrowFollowsTheDirection() {
        #expect(!NoteOrder().isAscending)
        #expect(order(.edited).isAscending)
        #expect(order(.title).isAscending)
        #expect(!order(.title, .title).isAscending)
    }

    // MARK: Sorting

    @Test func sortsByEachDate() {
        let notes = [
            note("a", created: 1, edited: 30),
            note("b", created: 3, edited: 10),
            note("c", created: 2, edited: 20),
        ]
        #expect(titles(of: notes, in: NoteOrder()) == ["a", "c", "b"])
        #expect(titles(of: notes, in: order(.edited)) == ["b", "c", "a"])
        #expect(titles(of: notes, in: order(.created)) == ["b", "c", "a"])
        #expect(titles(of: notes, in: order(.created, .created)) == ["a", "c", "b"])
    }

    @Test func sortsTitlesLikeTheFinder() {
        let notes = ["Note 10", "note 2", "Éclair", "apple", "Note 1", "Zebra", "eat"].map { note($0) }
        let ascending = ["apple", "eat", "Éclair", "Note 1", "note 2", "Note 10", "Zebra"]
        #expect(titles(of: notes, in: order(.title)) == ascending)
        #expect(titles(of: notes, in: order(.title, .title)) == ascending.reversed())
    }

    @Test func aNoteWithoutATitleSortsAsItIsShown() {
        let notes = ["", "Apple", "Zebra"].map { note($0) }
        #expect(displayTitle("") == "New Note")
        #expect(titles(of: notes, in: order(.title)) == ["Apple", "", "Zebra"])
    }

    @Test func notesWithoutTheDateComeLastByTitle() {
        let notes = [
            note("b", edited: 9),
            note("New", created: 2, edited: 1),
            note("A", edited: 8),
            note("Old", created: 1, edited: 2),
        ]
        #expect(titles(of: notes, in: order(.created)) == ["New", "Old", "A", "b"])
        #expect(titles(of: notes, in: order(.created, .created)) == ["Old", "New", "A", "b"])

        let undated = [note("b"), note("Dated", edited: 1), note("A")]
        #expect(titles(of: undated, in: NoteOrder()) == ["Dated", "A", "b"])
        #expect(titles(of: undated, in: order(.edited)) == ["Dated", "A", "b"])
    }

    @Test func equalDatesSortByTitleInBothDirections() {
        let notes = [
            note("Note 10", created: 1, edited: 1),
            note("note 2", created: 1, edited: 1),
            note("Later", created: 2, edited: 2),
        ]
        #expect(titles(of: notes, in: NoteOrder()) == ["Later", "note 2", "Note 10"])
        #expect(titles(of: notes, in: order(.edited)) == ["note 2", "Note 10", "Later"])
        #expect(titles(of: notes, in: order(.created)) == ["Later", "note 2", "Note 10"])
    }

    @Test func equalNotesNeverSwapPlaces() {
        let notes = (0..<5).map { _ in note("Same", created: 1, edited: 1) }
        let expected = notes.map(\.id.uuidString).sorted()
        for order in [NoteOrder(), order(.edited), order(.created), order(.title), order(.title, .title)] {
            #expect(order.sorted(notes).map(\.id.uuidString) == expected)
            #expect(order.sorted(notes.reversed()).map(\.id.uuidString) == expected)
        }
    }

    // MARK: Saving

    @Test func isSavedWithItsDirection() {
        let domain = SettingsDomain()
        #expect(NoteOrder(savedIn: domain.defaults) == NoteOrder())
        for order in [order(.edited), order(.created), order(.title, .title), order(.title), NoteOrder()] {
            order.save(to: domain.defaults)
            #expect(NoteOrder(savedIn: domain.defaults) == order)
        }
    }

    @Test func ignoresAnUnknownSavedKey() {
        let domain = SettingsDomain()
        domain.defaults.set("size", forKey: "noteSortKey")
        domain.defaults.set(true, forKey: "noteSortReversed")
        #expect(NoteOrder(savedIn: domain.defaults) == NoteOrder())
    }
}
