import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// Moving notes with the "Move to" menu.
@MainActor
@Suite struct MovingNotesTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let scheduler = ManualScheduler()
    private let settings = SettingsDomain()

    init() throws {
        directory = try TemporaryDirectory()
        let path = directory.url.appending(path: "vault.sqlite").path
        vault = TestVault(try Vault.open(path: path, key: Data(repeating: 1, count: 32)))
    }

    /// A model as a newly launched app makes it: the last edited note comes first.
    private func makeModel(showing folder: UUID? = nil) -> NotesModel {
        let model = NotesModel(vault: vault, scheduler: scheduler, defaults: settings.defaults)
        if let folder { model.selectSidebar(.folder(folder)) }
        return model
    }

    /// Adds notes that the list shows in this order, each edited before the last.
    private func addNotes(_ titles: [String], in folder: UUID? = nil) throws -> [UUID] {
        let ids = try titles.map { try vault.add($0, in: folder) }
        for (index, id) in ids.enumerated() {
            vault.editedAt[id] = Date(timeIntervalSince1970: 100_000 - Double(index) * 60)
        }
        return ids
    }

    @Test func theMenuFollowsTheVault() throws {
        let work = try vault.addFolder("Work")
        let drafts = try vault.addFolder("Drafts", in: work)
        let note = try vault.add("a", in: drafts)
        let loose = try vault.add("b")
        let model = makeModel()
        #expect(model.moveDestinations(for: note).map(\.title) == ["All Notes", "Work", "Drafts"])
        #expect(model.moveDestinations(for: note).map(\.isCurrent) == [false, false, true])
        #expect(model.moveDestinations(for: loose).map(\.isCurrent) == [true, false, false])
        #expect(model.move(note, to: work))
        #expect(model.moveDestinations(for: note).map(\.isCurrent) == [false, true, false])
    }

    @Test func theCommandAppliesToTheOpenOrTheHighlightedNote() throws {
        let folder = try vault.addFolder("Folder")
        let a = try vault.add("a", in: folder)
        let b = try vault.add("b", in: folder)
        let model = makeModel(showing: folder)
        #expect(model.moveTarget == nil)
        model.selectNote(b)
        model.focusedPane = .sidebar
        #expect(model.moveTarget == b)
        model.openNote(a)
        #expect(model.moveTarget == a)
        // Also after another note got the highlight in the list.
        #expect(model.move(a, to: nil))
        #expect(model.moveTarget == a)
    }

    @Test func movingANoteOutOfTheListSelectsTheNextOne() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["c", "a", "d", "b"], in: folder)
        let model = makeModel(showing: folder)
        #expect(model.notes.map(\.id) == ids)
        model.selectNote(ids[1])
        #expect(model.move(ids[1], to: nil))
        #expect(model.notes.map(\.id) == [ids[0], ids[2], ids[3]])
        #expect(model.listSelection == ids[2])
        #expect(model.openNoteID == nil)

        // The last one, and one that isn't highlighted.
        model.selectNote(ids[3])
        #expect(model.move(ids[3], to: nil))
        #expect(model.listSelection == ids[2])
        #expect(model.move(ids[0], to: nil))
        #expect(model.listSelection == ids[2])
        #expect(model.move(ids[2], to: nil))
        #expect(model.notes.isEmpty)
        #expect(model.listSelection == nil)
    }

    @Test func theNextNoteFollowsTheOrderOnScreen() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["c", "a", "d", "b"], in: folder)
        let model = makeModel(showing: folder)
        model.sort(by: .title)
        model.selectNote(ids[1])
        #expect(model.move(ids[1], to: nil))
        #expect(model.listSelection == ids[3])
        // Reversed: d, c, b.
        model.sort(by: .title)
        model.selectNote(ids[2])
        #expect(model.move(ids[2], to: nil))
        #expect(model.listSelection == ids[0])
    }

    @Test func movingWithinTheListKeepsTheHighlight() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["a1", "a2", "a3"])
        let model = makeModel()
        for item in [SidebarItem.allNotes, .recentNotes] {
            model.selectSidebar(item)
            model.selectNote(ids[1])
            let before = model.notes.map(\.id)
            #expect(model.move(ids[1], to: folder))
            #expect(model.notes.map(\.id) == before)
            #expect(model.listSelection == ids[1])
            #expect(model.move(ids[1], to: nil))
        }
        model.searchText = "a"
        model.selectNote(ids[1])
        #expect(model.move(ids[1], to: folder))
        #expect(model.notes.count == 3)
        #expect(model.listSelection == ids[1])
        #expect(model.isSearching)
    }

    @Test func movingAnOpenNoteSavesItAndKeepsItOpen() throws {
        let folder = try vault.addFolder("Folder")
        let other = try vault.addFolder("Other")
        let ids = try addNotes(["a", "b", "c"], in: folder)
        let model = makeModel(showing: folder)
        model.openNote(ids[1])
        let generation = model.editorGeneration
        model.edit(ids[1], text: "b, unsaved")
        #expect(model.move(ids[1], to: other))
        #expect(try vault.body(ids[1]) == "b, unsaved")
        #expect(try vault.entry(id: ids[1]).parentId == other)
        #expect(model.openNoteID == ids[1])
        #expect(model.text == "b, unsaved")
        // The same editor, with its undo stack and cursor.
        #expect(model.editorGeneration == generation)

        // It goes on saving, and closes to the folder it was opened from.
        model.edit(ids[1], text: "b, longer")
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(try vault.body(ids[1]) == "b, longer")
        model.closeNote()
        #expect(model.sidebarSelection == .folder(folder))
        #expect(model.notes.map(\.id) == [ids[0], ids[2]])
        #expect(model.listSelection == ids[2])
    }

    @Test func movingAnOpenNoteAwayAndBackKeepsItsHighlight() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["a", "b", "c"], in: folder)
        let model = makeModel(showing: folder)
        model.openNote(ids[1])
        #expect(model.move(ids[1], to: nil))
        #expect(model.move(ids[1], to: folder))
        model.closeNote()
        #expect(model.notes.map(\.id) == ids)
        #expect(model.listSelection == ids[1])
    }

    @Test func movingKeepsTheEditedDate() throws {
        let folder = try vault.addFolder("Folder")
        let id = try vault.add("a")
        let edited = try #require(try vault.entry(id: id).editedAt)
        // So that a new date would differ.
        Thread.sleep(forTimeInterval: 0.02)
        let model = makeModel()
        model.openNote(id)
        #expect(model.move(id, to: folder))
        model.moveToNewFolder(id)
        #expect(try vault.entry(id: id).editedAt == edited)
        #expect(vault.updates == 0)
    }

    @Test func aNoteThatCannotBeSavedStillMovesWithItsText() throws {
        let folder = try vault.addFolder("Folder")
        let id = try vault.add("a")
        let model = makeModel()
        model.openNote(id)
        let large = String(repeating: "x", count: Int(vault.maxNoteBytes()) + 1)
        model.edit(id, text: large)
        #expect(model.move(id, to: folder))
        #expect(model.text == large)
        #expect(model.saveFailure != nil)
        #expect(!model.isLeavingBlocked)
        #expect(try vault.entry(id: id).parentId == folder)
    }

    // MARK: New Folder

    @Test func movesToANewFolderAndNamesIt() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["a", "b"], in: folder)
        let model = makeModel(showing: folder)
        model.selectNote(ids[0])
        model.moveToNewFolder(ids[0])
        let new = try #require(model.renamingID)
        #expect(try vault.entry(id: new).parentId == nil)
        #expect(try vault.entry(id: ids[0]).parentId == new)
        #expect(model.renameText == "New Folder")
        #expect(model.isNamingForMove)
        // The list stays, without the note.
        #expect(model.sidebarSelection == .folder(folder))
        #expect(model.notes.map(\.id) == [ids[1]])
        #expect(model.listSelection == ids[1])

        model.renameText = "Trips"
        model.commitRenaming()
        #expect(model.folders.map(\.title) == ["Folder", "Trips"])
        #expect(model.moveDestinations(for: ids[0]).first(where: \.isCurrent)?.title == "Trips")
        model.beginRenaming(folder)
        #expect(!model.isNamingForMove)
    }

    @Test func movingAnOpenNoteToANewFolderKeepsItOpen() throws {
        let id = try vault.add("a")
        let model = makeModel()
        model.openNote(id)
        model.edit(id, text: "ab")
        let generation = model.editorGeneration
        model.moveToNewFolder(id)
        #expect(model.openNoteID == id)
        #expect(model.editorGeneration == generation)
        #expect(try vault.body(id) == "ab")
        #expect(try vault.entry(id: id).parentId == model.renamingID)
    }

    @Test func aNameBeingEditedIsKept() throws {
        let folder = try vault.addFolder("Folder")
        let id = try vault.add("a", in: folder)
        let model = makeModel(showing: folder)
        model.beginRenaming(id)
        model.renameText = "b"
        #expect(model.move(id, to: nil))
        #expect(model.renamingID == nil)
        #expect(try vault.entry(id: id).title == "b")

        model.beginRenaming(id)
        model.renameText = "c"
        model.moveToNewFolder(id)
        #expect(try vault.entry(id: id).title == "c")
        #expect(model.renameText == "New Folder")
    }

    // MARK: Failures

    @Test func aFailedMoveChangesNothing() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addNotes(["a", "b"], in: folder)
        let model = makeModel(showing: folder)
        model.openNote(ids[0])
        model.edit(ids[0], text: "a, unsaved")
        vault.moveError = .Storage(message: "disk full")

        #expect(!model.move(ids[0], to: nil))
        #expect(model.errorMessage?.contains("disk full") == true)
        model.errorMessage = nil
        model.moveToNewFolder(ids[0])
        #expect(model.errorMessage?.contains("disk full") == true)
        #expect(model.folders.map(\.id) == [folder])
        #expect(try vault.children(parentId: nil).map(\.id) == [folder])
        #expect(model.renamingID == nil)

        #expect(try vault.entry(id: ids[0]).parentId == folder)
        #expect(model.openNoteID == ids[0])
        #expect(model.text == "a, unsaved")
        #expect(model.notes.count == 2)
        #expect(model.listSelection == ids[0])
        #expect(model.moveDestinations(for: ids[0]).first(where: \.isCurrent)?.folder == folder)
    }
}
