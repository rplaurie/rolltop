import AppKit
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

@MainActor
@Suite struct NotesModelTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let scheduler = ManualScheduler()
    private let settings = SettingsDomain()

    init() throws {
        directory = try TemporaryDirectory()
        let path = directory.url.appending(path: "vault.sqlite").path
        vault = TestVault(try Vault.open(path: path, key: Data(repeating: 1, count: 32)))
    }

    /// A model that sorts by title, so that the order doesn't depend on the clock.
    private func makeModel() -> NotesModel {
        let model = launchModel()
        model.sort(by: .title)
        return model
    }

    /// A model as a newly launched app makes it, with the saved order.
    private func launchModel() -> NotesModel {
        NotesModel(vault: vault, scheduler: scheduler, defaults: settings.defaults)
    }

    /// A model with `id` open, or else the first note of All Notes.
    private func makeModel(opening id: UUID?) throws -> NotesModel {
        let model = makeModel()
        model.openNote(try #require(id ?? model.notes.first?.id))
        return model
    }

    private func type(_ text: String, into model: NotesModel) throws {
        model.edit(try #require(model.openNoteID), text: text)
    }

    // MARK: Spelling

    @Test func learnedWordsSurviveARelaunch() {
        let model = launchModel()
        model.setLearned("Zorblax", true)
        model.setLearned("gribble", true)
        #expect(model.learnedWords == ["Zorblax", "gribble"])
        model.setLearned("gribble", false)
        #expect(model.learnedWords == ["Zorblax"] && launchModel().learnedWords == ["Zorblax"])
        vault.vault.close()
        model.setLearned("other", true)
        #expect(model.learnedWords == ["Zorblax"] && model.errorMessage != nil)
    }

    // MARK: Selection

    @Test func startsWithAllNotes() throws {
        let folder = try vault.addFolder("Folder")
        let b = try vault.add("# B", in: folder)
        let a = try vault.add("a")
        let model = makeModel()
        #expect(model.sidebarSelection == .allNotes)
        #expect(model.notes.map(\.id) == [a, b])
        #expect(model.openNoteID == nil)
        #expect(model.listSelection == nil)
    }

    /// Drawing a long list takes many milliseconds, so this has to be rare.
    @Test func theListIsDrawnAgainOnlyWhenItChanges() throws {
        let note = try vault.add("a")
        _ = try vault.add("b")
        let model = makeModel()
        let before = model.listChanges
        model.takeInSyncedChanges()
        model.moveSelection(by: 1)
        model.openNote(note)
        try type("c", into: model)
        #expect(model.save())
        #expect(model.listChanges == before)

        // The hidden list has the new title already, but has to be drawn with it now.
        model.closeNote()
        #expect(model.notes.map(\.title) == ["b", "c"])
        #expect(model.listChanges > before)
    }

    @Test func buildsTheFolderTree() throws {
        let work = try vault.addFolder("Work")
        let old = try vault.addFolder("Old", in: work)
        let home = try vault.addFolder("home")
        #expect(makeModel().folders == [
            FolderNode(id: home, title: "home", children: []),
            FolderNode(id: work, title: "Work", children: [FolderNode(id: old, title: "Old", children: [])]),
        ])
    }

    @Test func selectingAFolderListsItsNotes() throws {
        let folder = try vault.addFolder("Folder")
        let inside = try vault.add("inside", in: folder)
        let a = try vault.add("a")
        let empty = try vault.addFolder("Empty")
        let model = makeModel()

        model.selectSidebar(.folder(folder))
        #expect(model.notes.map(\.id) == [inside])
        #expect(model.selectedFolderTitle == "Folder")

        // Choosing another list, or the same one again, closes the open note.
        model.openNote(inside)
        #expect(model.text == "inside")
        model.selectSidebar(.folder(folder))
        #expect(model.openNoteID == nil)
        #expect(model.listSelection == inside)
        model.openNote(inside)
        model.selectSidebar(.allNotes)
        #expect(model.notes.map(\.id) == [a, inside])
        #expect(model.openNoteID == nil)

        model.selectSidebar(.folder(empty))
        #expect(model.notes.isEmpty)
        #expect(model.listSelection == nil)
    }

    @Test func theArrowKeysMoveTheHighlightWithoutOpening() throws {
        let ids = try ["a", "b", "c"].map { try vault.add($0) }
        let model = makeModel()
        model.moveSelection(by: 1)
        #expect(model.listSelection == ids[0])
        model.moveSelection(by: 1)
        #expect(model.listSelection == ids[1])
        model.moveSelection(by: 5)
        #expect(model.listSelection == ids[2])
        model.moveSelection(by: -5)
        #expect(model.listSelection == ids[0])
        #expect(model.openNoteID == nil)

        // From no highlight, going up starts at the end.
        model.selectSidebar(.inbox)
        model.moveSelection(by: 1)
        #expect(model.listSelection == nil)
        model.selectSidebar(.allNotes)
        model.moveSelection(by: -1)
        #expect(model.listSelection == ids[2])

        // The list is out of sight while a note is open.
        model.openNote(ids[1])
        model.moveSelection(by: 1)
        model.selectNote(ids[0])
        #expect(model.listSelection == ids[1])
    }

    @Test func closingANoteSavesItAndReturnsToTheList() throws {
        let folder = try vault.addFolder("Folder")
        let a = try vault.add("a", in: folder)
        let b = try vault.add("b", in: folder)
        let model = makeModel()
        model.selectSidebar(.folder(folder))
        model.openNote(a)
        try type("z", into: model)
        model.closeNote()
        #expect(try vault.body(a) == "z")
        #expect(model.openNoteID == nil)
        #expect(model.sidebarSelection == .folder(folder))
        #expect(model.listSelection == a)
        // Sorted by its new title.
        #expect(model.notes.map(\.id) == [b, a])
        #expect(model.text == "")
        model.closeNote()
        #expect(model.listSelection == a)
    }

    // MARK: Sorting

    /// Notes "a", "b" and "c" in `folder`, edited in that order.
    private func addDatedNotes(in folder: UUID? = nil) throws -> [UUID] {
        let ids = try ["a", "b", "c"].map { try vault.add($0, in: folder) }
        for (minute, id) in ids.enumerated() {
            vault.editedAt[id] = Date(timeIntervalSince1970: Double(minute) * 60)
        }
        return ids
    }

    @Test func startsWithTheLastEditedNoteFirst() throws {
        let ids = try addDatedNotes()
        let model = launchModel()
        #expect(model.order == NoteOrder())
        #expect(model.notes.map(\.id) == ids.reversed())
    }

    @Test func oneOrderAppliesToAllNotesAndEveryFolder() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addDatedNotes(in: folder)
        let model = launchModel()
        model.sort(by: .title)
        #expect(model.notes.map(\.id) == ids)
        model.selectSidebar(.folder(folder))
        #expect(model.notes.map(\.id) == ids)
        model.sort(by: .title)
        #expect(model.notes.map(\.id) == ids.reversed())
        model.selectSidebar(.allNotes)
        #expect(model.notes.map(\.id) == ids.reversed())
    }

    @Test func theOrderSurvivesARelaunch() throws {
        let ids = try addDatedNotes()
        let model = launchModel()
        model.sort(by: .edited)
        #expect(launchModel().order == model.order)
        #expect(launchModel().notes.map(\.id) == ids)
        model.sort(by: .title)
        #expect(launchModel().order == model.order)
        #expect(!launchModel().order.isReversed)
    }

    @Test func recentNotesAndSearchResultsKeepTheirOwnOrder() throws {
        let ids = try addDatedNotes()
        let more = try ["x match", "match", "y\nmatch"].map { try vault.add($0) }
        let model = launchModel()
        #expect(model.isListSortable)

        let results = vault.search(query: "match").map(\.id)
        #expect(Set(results) == Set(more))
        for key in NoteOrder.Key.allCases + NoteOrder.Key.allCases.reversed() {
            model.sort(by: key)
            model.selectSidebar(.recentNotes)
            #expect(!model.isListSortable)
            #expect(model.notes.map(\.id).suffix(3) == ids.reversed())
            model.searchText = "match"
            #expect(!model.isListSortable)
            #expect(model.notes.map(\.id) == results)
            model.selectSidebar(.allNotes)
            #expect(model.isListSortable)
        }
        model.selectSidebar(.inbox)
        #expect(!model.isListSortable)
    }

    @Test func sortingKeepsTheHighlight() throws {
        let ids = try addDatedNotes()
        let model = launchModel()
        model.selectNote(ids[0])
        for key in NoteOrder.Key.allCases + NoteOrder.Key.allCases {
            model.sort(by: key)
            #expect(model.listSelection == ids[0])
        }

        // Also under an open note, whose text isn't touched.
        model.openNote(ids[1])
        try type("b, unsaved", into: model)
        model.sort(by: .edited)
        #expect(model.openNoteID == ids[1])
        #expect(model.text == "b, unsaved")
        #expect(model.listSelection == ids[1])
    }

    @Test func theListKeepsItsOrderDuringARename() throws {
        let folder = try vault.addFolder("Folder")
        let ids = try addDatedNotes()
        let model = launchModel()
        model.beginRenaming(ids[0])
        model.renameText = "z"
        #expect(model.move(ids[2], to: folder))
        #expect(model.notes.map(\.id) == ids.reversed())
        // The rename is an edit, which counts when it's done.
        model.commitRenaming()
        #expect(model.notes.map(\.id) == [ids[0], ids[2], ids[1]])

        // Choosing an order finishes the rename first.
        model.beginRenaming(ids[1])
        model.renameText = "zz"
        model.sort(by: .title)
        #expect(model.renamingID == nil)
        #expect(model.notes.map(\.title) == ["c", "z", "zz"])
    }

    // MARK: Recent Notes

    @Test func recentNotesHoldsTheLastTwenty() throws {
        let folder = try vault.addFolder("Folder")
        for number in 0..<25 { _ = try vault.add("\(number)", in: number % 2 == 0 ? folder : nil) }
        let model = makeModel()
        model.selectSidebar(.recentNotes)
        #expect(model.notes.count == 20)
        #expect(model.notes == vault.recentNotes(limit: 20))
        #expect(model.selectedFolder == nil)
    }

    @Test func recentNotesIsUpToDateAfterAnEdit() throws {
        let old = Date(timeIntervalSince1970: 1_000)
        let a = try vault.add("a")
        let b = try vault.add("b")
        vault.editedAt = [a: old, b: old.addingTimeInterval(60)]
        let model = makeModel()
        model.selectSidebar(.recentNotes)
        #expect(model.notes.map(\.id) == [b, a])

        model.openNote(a)
        try type("a2", into: model)
        #expect(model.save())
        // The row has the new date at once, and moves when the list is back.
        #expect(model.notes.map(\.id) == [b, a])
        #expect(try #require(model.notes.last?.editedAt) > old)
        model.closeNote()
        #expect(model.notes.map(\.id) == [a, b])
        #expect(model.listSelection == a)

        // The other lists show the date the vault reported as well.
        let edited = model.notes[0].editedAt
        model.selectSidebar(.allNotes)
        #expect(model.notes.first { $0.id == a }?.editedAt == edited)
    }

    @Test func aNewNoteStaysInRecentNotes() throws {
        _ = try vault.add("a")
        let model = makeModel()
        model.selectSidebar(.recentNotes)
        model.createNote(in: model.selectedFolder)
        let id = try #require(model.openNoteID)
        model.closeNote()
        #expect(model.sidebarSelection == .recentNotes)
        #expect(model.notes.contains { $0.id == id })
        #expect(model.listSelection == id)
    }

    @Test func theMailboxIsEmpty() throws {
        _ = try vault.add("a")
        let model = makeModel()
        model.selectSidebar(.inbox)
        #expect(model.notes.isEmpty)
        #expect(model.openNoteID == nil)
    }

    @Test func eachNoteGetsANewEditor() throws {
        _ = try vault.add("a")
        let b = try vault.add("b")
        let model = try makeModel(opening: nil)
        let generation = model.editorGeneration
        try type("a2", into: model)
        #expect(model.editorGeneration == generation)
        model.openNote(b)
        #expect(model.editorGeneration != generation)
        #expect(model.text == "b")
    }

    // MARK: Autosave

    @Test func savesWhenTypingPauses() throws {
        let id = try vault.add("a")
        let model = try makeModel(opening: nil)
        for text in ["ab", "abc", "abcd"] {
            try type(text, into: model)
            scheduler.advance(by: NotesModel.autosaveDelay / 2)
        }
        #expect(vault.updates == 0)
        scheduler.advance(by: NotesModel.autosaveDelay / 2)
        #expect(vault.updates == 1)
        #expect(try vault.body(id) == "abcd")
        scheduler.advance(by: .seconds(60))
        #expect(vault.updates == 1)
    }

    @Test func savesDuringLongTyping() throws {
        let id = try vault.add("a")
        let model = try makeModel(opening: nil)
        for count in 1...60 {
            try type(String(repeating: "x", count: count), into: model)
            scheduler.advance(by: .milliseconds(100))
        }
        #expect(vault.updates == 1)
        #expect(try vault.body(id).count == 50)
    }

    @Test func storesTheWholeTextAndDerivesTheTitle() throws {
        let id = try vault.add("a")
        let model = try makeModel(opening: nil)
        let text = "\n# My *title*\r\n\r\nBody  \n"
        try type(text, into: model)
        #expect(model.save())
        #expect(try vault.note(id: id).body == text)
        #expect(try vault.note(id: id).title == "My title")
        #expect(model.notes.map(\.title) == ["My title"])
    }

    @Test func unchangedTextIsNotSaved() throws {
        _ = try vault.add("a")
        let model = try makeModel(opening: nil)
        try type("ab", into: model)
        try type("a", into: model)
        scheduler.advance(by: .seconds(10))
        #expect(vault.updates == 0)
    }

    @Test func retitlingKeepsTheRowUntilTheListReloads() throws {
        let a = try vault.add("a")
        let b = try vault.add("b")
        let model = try makeModel(opening: nil)
        try type("z", into: model)
        #expect(model.save())
        #expect(model.notes.map(\.title) == ["z", "b"])
        model.selectSidebar(.allNotes)
        #expect(model.notes.map(\.id) == [b, a])
        #expect(model.notes.map(\.title) == ["b", "z"])
    }

    @Test func leavingANoteSavesIt() throws {
        let folder = try vault.addFolder("Folder")
        let a = try vault.add("a")
        let b = try vault.add("b")
        let model = try makeModel(opening: nil)

        try type("a1", into: model)
        model.openNote(b)
        #expect(try vault.body(a) == "a1")

        try type("b1", into: model)
        model.selectSidebar(.folder(folder))
        #expect(try vault.body(b) == "b1")

        model.selectSidebar(.allNotes)
        model.openNote(a)
        try type("a2", into: model)
        model.createNote(in: nil)
        #expect(try vault.body(a) == "a2")

        model.openNote(a)
        try type("a3", into: model)
        #expect(model.prepareToClose { _ in false })
        #expect(try vault.body(a) == "a3")
    }

    @Test func aLateEditDoesNotReachAnotherNote() throws {
        let a = try vault.add("a")
        let b = try vault.add("b")
        let model = try makeModel(opening: b)
        model.edit(a, text: "late")
        scheduler.advance(by: .seconds(10))
        #expect(model.text == "b")
        #expect(try vault.body(a) == "a")
        #expect(try vault.body(b) == "b")
    }

    // MARK: Failed saves

    @Test func aNoteThatIsTooLargeStaysInTheEditor() throws {
        let a = try vault.add("a")
        let b = try vault.add("b")
        let model = try makeModel(opening: nil)
        let large = String(repeating: "x", count: Int(vault.maxNoteBytes()) + 1)
        try type(large, into: model)
        scheduler.advance(by: NotesModel.autosaveDelay)
        let failure = try #require(model.saveFailure)
        #expect(failure.contains("limit"))

        // Nothing leaves the note.
        model.closeNote()
        #expect(model.isLeavingBlocked)
        #expect(model.openNoteID == a)
        #expect(model.saveFailure == failure)
        model.openNote(b)
        #expect(model.openNoteID == a)
        model.selectSidebar(.inbox)
        #expect(model.openNoteID == a)
        #expect(model.sidebarSelection == .allNotes)
        // The sidebar's highlight goes back in a change of its own.
        #expect(model.sidebarHighlight == .inbox)
        scheduler.advance(by: .zero)
        #expect(model.sidebarHighlight == .allNotes)
        model.searchText = "b"
        #expect(model.openNoteID == a)
        scheduler.advance(by: .zero)
        #expect(model.searchText == "")
        model.createNote(in: nil)
        model.createFolder(in: nil)
        #expect(model.openNoteID == a)
        #expect(try vault.children(parentId: nil).count == 2)
        #expect(model.text == large)
        #expect(try vault.body(a) == "a")

        // Shortening it fixes everything.
        try type("short", into: model)
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(model.saveFailure == nil)
        #expect(try vault.body(a) == "short")
    }

    @Test func aStorageFailureCanBeRetried() throws {
        let a = try vault.add("a")
        let model = try makeModel(opening: nil)
        vault.updateError = .Storage(message: "disk full")
        try type("ab", into: model)
        #expect(!model.save())
        #expect(model.saveFailure?.contains("disk full") == true)
        #expect(model.text == "ab")
        vault.updateError = nil
        #expect(model.save())
        #expect(model.saveFailure == nil)
        #expect(try vault.body(a) == "ab")
    }

    @Test func closingAsksBeforeDiscarding() throws {
        _ = try vault.add("a")
        let model = try makeModel(opening: nil)
        vault.updateError = .Storage(message: "disk full")
        try type("ab", into: model)
        #expect(!model.prepareToClose { _ in false })
        #expect(model.text == "ab")

        let generation = model.editorGeneration
        var reason = ""
        #expect(model.prepareToClose { reason = $0; return true })
        #expect(reason.contains("disk full"))
        #expect(model.text == "a")
        #expect(model.editorGeneration != generation)
        // Quitting after the window closed doesn't ask again.
        #expect(model.prepareToClose { _ in false })
    }

    // MARK: Creating

    @Test func createsANoteInTheSelectedFolder() throws {
        let folder = try vault.addFolder("Folder")
        _ = try vault.add("inside", in: folder)
        let model = makeModel()
        model.selectSidebar(.folder(folder))
        model.createNote(in: model.selectedFolder)
        let id = try #require(model.openNoteID)
        #expect(try vault.entry(id: id).parentId == folder)
        #expect(model.notes.count == 2)
        #expect(model.listSelection == id)
        #expect(model.text == "")
    }

    @Test func aNewNoteLeavesTheMailboxAndTheSearch() throws {
        _ = try vault.add("a")
        let model = makeModel()
        model.selectSidebar(.sent)
        model.searchText = "a"
        model.createNote(in: model.selectedFolder)
        #expect(model.sidebarSelection == .allNotes)
        #expect(model.searchText == "")
        #expect(model.notes.contains { $0.id == model.openNoteID })
    }

    @Test func createsAFolderAndStartsNamingIt() throws {
        let parent = try vault.addFolder("Parent")
        let model = makeModel()
        model.createFolder(in: parent)
        let id = try #require(model.renamingID)
        #expect(model.sidebarSelection == .folder(id))
        #expect(model.expandedFolders.contains(parent))
        model.renameText = "  Trips\n2027 "
        model.commitRenaming()
        #expect(model.renamingID == nil)
        #expect(try vault.entry(id: id).title == "Trips 2027")
        #expect(model.folders.first?.children.map(\.title) == ["Trips 2027"])
    }

    // MARK: Renaming

    @Test func aBlankOrCancelledNameChangesNothing() throws {
        let folder = try vault.addFolder("Folder")
        let model = makeModel()
        model.beginRenaming(folder)
        #expect(model.renameText == "Folder")
        model.renameText = "  "
        model.commitRenaming()
        model.beginRenaming(folder)
        model.renameText = "Other"
        model.cancelRenaming()
        // The field loses the focus after Escape, which commits again.
        model.commitRenaming()
        #expect(try vault.entry(id: folder).title == "Folder")
        #expect(try vault.entry(id: folder).version == 1)
    }

    @Test func renamingTheOpenNoteEditsItsFirstLine() throws {
        let id = try vault.add("# Old\nBody")
        let model = try makeModel(opening: nil)
        try type("# Old\nBody, longer", into: model)
        let generation = model.editorGeneration
        model.beginRenaming(id)
        model.renameText = "New"
        model.commitRenaming()
        #expect(model.text == "# New\nBody, longer")
        #expect(model.editorGeneration != generation)
        #expect(try vault.body(id) == "# New\nBody, longer")
        #expect(model.notes.map(\.title) == ["New"])
    }

    @Test func renamingAnotherNoteEditsItsFirstLine() throws {
        _ = try vault.add("a")
        let b = try vault.add("**b**\nBody")
        let model = makeModel()
        model.beginRenaming(b)
        model.commitRenaming()
        #expect(try vault.body(b) == "**b**\nBody")
        model.beginRenaming(b)
        model.renameText = "c"
        model.commitRenaming()
        #expect(try vault.body(b) == "# c\nBody")
        #expect(model.notes.map(\.title) == ["a", "c"])
    }

    @Test func renamingMakesTheTitleAHeading() throws {
        let open = try vault.add("Old\nBody")
        let model = try makeModel(opening: nil)
        model.beginRenaming(open)
        #expect(model.renameText == "Old")
        model.renameText = "New"
        model.commitRenaming()
        #expect(model.text == "# New\nBody")
        #expect(try vault.body(open) == "# New\nBody")

        // Also when the title was empty.
        try type("# \nBody", into: model)
        #expect(model.save())
        #expect(model.notes.map(\.title) == [""])
        model.beginRenaming(open)
        model.renameText = "Named"
        model.commitRenaming()
        #expect(try vault.body(open) == "# Named\nBody")
        #expect(model.notes.map(\.title) == ["Named"])
    }

    // MARK: The editor

    /// Shows the model's open note in the real editor, as the window does.
    private func showEditor(for model: NotesModel) throws -> (window: NSWindow, textView: MarkdownTextView) {
        let id = try #require(model.openNoteID)
        let controller = MarkdownEditorController()
        let editor = MarkdownEditor(
            text: Binding { model.text } set: { model.edit(id, text: $0) }, controller: controller, hasTitle: true
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: editor)
        window.contentView?.layoutSubtreeIfNeeded()
        return (window, try #require(controller.textView))
    }

    @Test func openingAnOldNoteDoesNotSaveIt() throws {
        let id = try vault.add("Old\nBody")
        let model = try makeModel(opening: nil)
        let (window, textView) = try showEditor(for: model)
        #expect(textView.markdown == "# Old\nBody")
        scheduler.advance(by: .seconds(10))
        #expect(model.save())
        #expect(vault.updates == 0)
        #expect(try vault.body(id) == "Old\nBody")

        textView.insertText("!", replacementRange: NSRange(location: 8, length: 0))
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(vault.updates == 1)
        #expect(try vault.body(id) == "# Old\nBody!")
        #expect(model.notes.map(\.title) == ["Old"])
        withExtendedLifetime(window) {}
    }

    @Test func aNewNoteIsStoredWithItsTitle() throws {
        let model = makeModel()
        model.createNote(in: nil)
        let id = try #require(model.openNoteID)
        let (window, textView) = try showEditor(for: model)
        #expect(textView.markdown == "# ")
        #expect(model.notes.map(\.title) == [""])
        for text in ["Title", "\n", "Body"] {
            textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        #expect(model.save())
        #expect(try vault.body(id) == "# Title\nBody")
        #expect(model.notes.map(\.title) == ["Title"])
        withExtendedLifetime(window) {}
    }

    // MARK: Moving

    @Test func movesNotesAndFolders() throws {
        let one = try vault.addFolder("One")
        let two = try vault.addFolder("Two")
        let note = try vault.add("note", in: one)
        let model = makeModel()
        #expect(model.move(note, to: two))
        #expect(try vault.entry(id: note).parentId == two)
        #expect(model.move(two, to: one))
        #expect(model.folders.map(\.id) == [one])
        #expect(model.folders.first?.children.map(\.id) == [two])
        #expect(model.expandedFolders.contains(one))
        #expect(model.move(note, to: nil))
        #expect(try vault.entry(id: note).parentId == nil)
    }

    @Test func refusesImpossibleMoves() throws {
        let outer = try vault.addFolder("Outer")
        let inner = try vault.addFolder("Inner", in: outer)
        let note = try vault.add("note", in: inner)
        let model = makeModel()
        #expect(!model.move(outer, to: outer))
        #expect(!model.move(outer, to: inner))
        #expect(!model.move(note, to: inner))
        #expect(!model.move(inner, to: note))
        #expect(!model.move(outer, to: nil))
        #expect(!model.move(UUID(), to: outer))
        #expect(try vault.entry(id: note).version == 1)
        #expect(model.errorMessage == nil)
    }

    @Test func movingTheOpenNoteKeepsUnsavedText() throws {
        let folder = try vault.addFolder("Folder")
        let id = try vault.add("a")
        let model = try makeModel(opening: nil)
        try type("ab", into: model)
        #expect(model.move(id, to: folder))
        #expect(model.text == "ab")
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(try vault.body(id) == "ab")
        #expect(try vault.entry(id: id).parentId == folder)
    }

    // MARK: Deleting

    @Test func deletingTheOpenNoteReturnsToTheList() throws {
        let ids = try ["a", "b", "c"].map { try vault.add($0) }
        let model = try makeModel(opening: ids[1])
        model.requestDeletion(of: ids[1])
        model.cancelDeletion()
        model.confirmDeletion()
        #expect(model.notes.count == 3)
        #expect(model.openNoteID == ids[1])

        model.requestDeletion(of: ids[1])
        #expect(model.pendingDeletion?.title == "b")
        model.confirmDeletion()
        #expect(model.openNoteID == nil)
        #expect(model.notes.map(\.id) == [ids[0], ids[2]])
        #expect(model.errorMessage == nil)

        // The highlight goes to the note that took its place, so ⌘⌫ can go on.
        #expect(model.listSelection == ids[2])
        model.requestDeletion(of: ids[2])
        model.confirmDeletion()
        #expect(model.listSelection == ids[0])
        model.requestDeletion(of: ids[0])
        model.confirmDeletion()
        #expect(model.listSelection == nil)
    }

    @Test func deletingAnotherNoteKeepsTheHighlight() throws {
        let ids = try ["a", "b", "c"].map { try vault.add($0) }
        let model = makeModel()
        model.selectNote(ids[2])
        model.requestDeletion(of: ids[0])
        model.confirmDeletion()
        #expect(model.listSelection == ids[2])
    }

    @Test func folderDeletionCountsEverythingInside() throws {
        let outer = try vault.addFolder("Outer")
        let inner = try vault.addFolder("Inner", in: outer)
        let deepest = try vault.addFolder("Deepest", in: inner)
        _ = try vault.add("1", in: outer)
        _ = try vault.add("2", in: inner)
        _ = try vault.add("3", in: deepest)
        let kept = try vault.add("kept")
        let model = makeModel()
        model.selectSidebar(.folder(deepest))
        model.openNote(try #require(model.notes.first?.id))
        try type("3, unsaved", into: model)

        model.requestDeletion(of: outer)
        let deletion = try #require(model.pendingDeletion)
        #expect(deletion.noteCount == 3)
        #expect(deletion.folderCount == 2)
        #expect(deletion.message == "This also deletes the 3 notes and 2 folders inside it. You can’t undo this.")
        model.confirmDeletion()
        #expect(model.folders.isEmpty)
        #expect(model.sidebarSelection == .allNotes)
        #expect(model.openNoteID == nil)
        #expect(model.notes.map(\.id) == [kept])
        scheduler.advance(by: .seconds(10))
        #expect(model.saveFailure == nil)
        #expect(model.errorMessage == nil)
    }

    @Test func deletingTheSelectedFolderSelectsItsParent() throws {
        let outer = try vault.addFolder("Outer")
        let inner = try vault.addFolder("Inner", in: outer)
        let model = makeModel()
        model.selectSidebar(.folder(inner))
        model.requestDeletion(of: inner)
        #expect(model.pendingDeletion?.message == "The folder is empty. You can’t undo this.")
        model.confirmDeletion()
        #expect(model.sidebarSelection == .folder(outer))
    }

    @Test func aFailedDeletionKeepsTheTextAndItsAutosave() throws {
        let folder = try vault.addFolder("Folder")
        let id = try vault.add("a", in: folder)
        let model = try makeModel(opening: nil)
        try type("ab", into: model)
        vault.deleteError = .Storage(message: "disk full")
        model.requestDeletion(of: folder)
        model.confirmDeletion()
        #expect(model.errorMessage?.contains("disk full") == true)
        #expect(model.text == "ab")
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(try vault.body(id) == "ab")
    }

    @Test func deleteAppliesToTheFocusedPane() throws {
        let folder = try vault.addFolder("Folder")
        let note = try vault.add("a", in: folder)
        let model = makeModel()
        #expect(model.deletionTarget == nil)
        model.openNote(note)
        #expect(model.deletionTarget == note)
        model.focusedPane = .sidebar
        #expect(model.deletionTarget == nil)
        model.selectSidebar(.folder(folder))
        #expect(model.deletionTarget == folder)
        // The note that was open is still highlighted in the list.
        model.focusedPane = .noteList
        #expect(model.deletionTarget == note)
    }

    // MARK: Search

    @Test func searchesEveryNoteIncludingUnsavedText() throws {
        let folder = try vault.addFolder("Apples")
        let inside = try vault.add("Fruit\napples", in: folder)
        let a = try vault.add("a")
        let model = try makeModel(opening: a)
        try type("a pineapple", into: model)

        // The results take the open note's place.
        model.searchText = "apple"
        #expect(model.notes.map(\.id) == [inside])
        #expect(model.openNoteID == nil)
        #expect(try vault.body(a) == "a pineapple")
        model.searchText = "pine"
        #expect(model.notes.map(\.id) == [a])

        // A result closes back to the results.
        model.openNote(a)
        model.closeNote()
        #expect(model.searchText == "pine")
        #expect(model.listSelection == a)
        model.searchText = " "
        #expect(model.notes.count == 2)

        model.searchText = "apple"
        model.selectSidebar(.folder(folder))
        #expect(model.searchText == "")
        #expect(model.notes.map(\.id) == [inside])
    }
}
