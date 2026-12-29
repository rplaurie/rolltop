import Foundation
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// What the "Move to" menu lists.
@Suite struct MoveDestinationTests {
    private func folder(_ title: String, _ children: [FolderNode] = []) -> FolderNode {
        FolderNode(id: UUID(), title: title, children: children)
    }

    /// The menu's folders as text, one line each, without All Notes.
    private func lines(_ folders: [FolderNode]) -> [String] {
        MoveDestination.all(in: folders, current: nil).dropFirst().map { item in
            String(repeating: "-", count: item.indent) + item.title + (item.detail.map { " (\($0))" } ?? "")
        }
    }

    @Test func listsAllNotesAndThenEveryFolderUnderItsParent() {
        let old = folder("Old")
        let work = folder("Work", [folder("Drafts", [old]), folder("Letters")])
        let folders = [folder("Home"), work]
        let menu = MoveDestination.all(in: folders, current: old.id)
        #expect(menu.map(\.title) == ["All Notes", "Home", "Work", "Drafts", "Old", "Letters"])
        #expect(menu.map(\.indent) == [0, 0, 0, 1, 2, 1])
        #expect(menu.first?.folder == nil)
        #expect(menu[2].folder == work.id)
        #expect(menu.filter(\.isCurrent).map(\.folder) == [old.id])
        #expect(menu.allSatisfy { $0.detail == nil })
    }

    @Test func aNoteInNoFolderIsInAllNotes() {
        let menu = MoveDestination.all(in: [folder("Home")], current: nil)
        #expect(menu.map(\.isCurrent) == [true, false])
        #expect(MoveDestination.all(in: [], current: nil).map(\.title) == ["All Notes"])
    }

    @Test func foldersWithTheSameNameSayWhereTheyAre() {
        #expect(lines([
            folder("Archive"),
            folder("Home", [folder("Archive"), folder("Garden")]),
            folder("Work", [folder("Archive")]),
        ]) == [
            "Archive (Top level)", "Home", "-Archive (In Home)", "-Garden", "Work", "-Archive (In Work)",
        ])
        // As much of the path as it takes.
        #expect(lines([
            folder("Home", [folder("2027", [folder("Bills")])]),
            folder("Work", [folder("2027", [folder("Bills")])]),
        ]) == [
            "Home", "-2027 (In Home)", "--Bills (In Home › 2027)", "Work", "-2027 (In Work)", "--Bills (In Work › 2027)",
        ])
    }

    @Test func foldersWithTheSameNameInTheSamePlaceAreNumbered() {
        #expect(lines([
            folder("New Folder"), folder("New Folder"), folder("Work", [folder("New Folder")]),
        ]) == [
            "New Folder (Top level, 1 of 2)", "New Folder (Top level, 2 of 2)", "Work", "-New Folder (In Work)",
        ])
        #expect(lines([folder("A", [folder("B")]), folder("A", [folder("B")])]) == [
            "A (Top level, 1 of 2)", "-B (In A, 1 of 2)", "A (Top level, 2 of 2)", "-B (In A, 2 of 2)",
        ])
    }

    @Test func deepFoldersStopIndentingAndNameTheirParent() throws {
        var chain = folder("Level 12")
        for level in (0..<12).reversed() { chain = folder("Level \(level)", [chain]) }
        let menu = MoveDestination.all(in: [chain], current: nil)
        #expect(menu.count == 14)
        #expect(menu[11].indent == 10)
        #expect(menu[11].detail == nil)
        #expect(menu[13].indent == 10)
        #expect(menu[13].detail == "In Level 11")
    }

    @Test func longTitlesLoseTheirMiddle() {
        let start = String(repeating: "a", count: 40)
        let menu = lines([folder(start + "1" + start), folder(start + "2" + start), folder(start)])
        #expect(menu[0].hasSuffix(" (Top level, 1 of 2)"))
        #expect(menu[1].hasSuffix(" (Top level, 2 of 2)"))
        #expect(menu[0].hasPrefix(String(repeating: "a", count: 24) + "…" + String(repeating: "a", count: 24) + " "))
        #expect(menu[2] == start)
    }

    @Test func manyFoldersAreListedQuickly() {
        // Same titles everywhere are the most work.
        let folders = (0..<50).map { _ in folder("Same", (0..<20).map { _ in folder("Same", [folder("Same")]) }) }
        var menu: [MoveDestination] = []
        let duration = processorTime { menu = MoveDestination.all(in: folders, current: nil) }
        #expect(menu.count == 1 + 50 * 41)
        #expect(Set(menu.map { "\($0.title) \($0.indent) \($0.detail ?? "")" }).count == menu.count)
        #expect(duration < .seconds(1))
    }
}
