import AppKit
import RolltopCore
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// A sync that changes the vault while the user is doing something. `sync` stands for
/// that: it changes the vault behind the model's back and then says so. The open note is
/// in a real editor, in a window that is never shown.
@MainActor
@Suite struct SyncedChangesTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let scheduler = ManualScheduler()
    private let settings = SettingsDomain()
    private let model: NotesModel
    private let controller = MarkdownEditorController()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)

    init() throws {
        directory = try TemporaryDirectory()
        let path = directory.url.appending(path: "vault.sqlite").path
        vault = TestVault(try Vault.open(path: path, key: Data(repeating: 1, count: 32)))
        model = NotesModel(vault: vault, scheduler: scheduler, defaults: settings.defaults)
        model.sort(by: .title)
        model.editor = controller
    }

    /// The part of the app's `EditorPane` that matters here.
    private struct Pane: View {
        let model: NotesModel
        let controller: MarkdownEditorController
        var body: some View {
            if let id = model.openNoteID {
                MarkdownEditor(
                    text: Binding { model.text } set: { [generation = model.editorGeneration] in
                        model.edit(id, text: $0, generation: generation)
                    },
                    controller: controller, hasTitle: true
                )
                .id(model.editorGeneration)
            }
        }
    }

    private func open(_ body: String) throws -> (UUID, MarkdownTextView) {
        let id = try vault.add(body)
        model.takeInSyncedChanges()
        model.openNote(id)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Pane(model: model, controller: controller))
        settle()
        return (id, try #require(controller.textView))
    }

    private func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date())
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func type(_ text: String) {
        controller.textView?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func select(_ string: String) {
        guard let textView = controller.textView else { return }
        textView.setSelectedRange((textView.string as NSString).range(of: string))
    }

    /// What another Mac did, taken in by a sync.
    private func sync(_ change: () throws -> Void) rethrows {
        try change()
        model.takeInSyncedChanges()
    }

    private func write(_ body: String, to id: UUID) throws {
        _ = try vault.vault.updateNote(id: id, title: NoteTitle.title(of: body), body: body)
    }

    private func copies(of id: UUID) throws -> [String] {
        try vault.vault.recentNotes(limit: 100).filter { $0.conflictOf == id }.map { try vault.body($0.id) }
    }

    // MARK: The open note

    @Test func withoutUnsavedTypingTheTextChangesInPlace() throws {
        let (id, textView) = try open("# Title\none two\nthree")
        select("two")
        try sync { try write("# New Title\nzero\none two\nthree", to: id) }
        #expect(textView.markdown == "# New Title\nzero\none two\nthree")
        settle()
        #expect(controller.textView === textView)
        #expect((textView.string as NSString).substring(with: textView.selectedRange()) == "two")
        #expect(model.notes.map(\.title) == ["New Title"])
        // It was no edit, so there is nothing to save.
        scheduler.advance(by: .seconds(10))
        #expect(vault.updates == 0)

        // Typing right after it, and saving that.
        type("2")
        #expect(model.save())
        #expect(try vault.body(id) == "# New Title\nzero\none 2\nthree")
        #expect(try copies(of: id).isEmpty)
    }

    @Test func undoStillWorksAndIsSaved() throws {
        let (id, textView) = try open("# Title\none")
        select("one")
        type("1")
        #expect(model.save())
        settle()
        try sync { try write("# Synced\n1", to: id) }
        settle()
        textView.undoManager?.undo()
        #expect(model.text == "# Title\n1")
        settle()
        textView.undoManager?.undo()
        #expect(model.text == "# Title\none")
        #expect(textView.markdown == model.text)
        #expect(model.save())
        #expect(try vault.body(id) == "# Title\none")
        while textView.undoManager?.canRedo == true { textView.undoManager?.redo() }
        #expect(model.text == "# Synced\n1")
    }

    @Test func unsavedTypingWinsAndTheOtherTextBecomesACopy() throws {
        let (id, textView) = try open("# Title\none")
        select("one")
        type("typed")
        try sync { try write("# Title\nsynced", to: id) }
        #expect(textView.markdown == "# Title\ntyped")
        #expect(try vault.body(id) == "# Title\ntyped")
        #expect(try copies(of: id) == ["# Title\nsynced"])
        // The list has the copy, and the user goes on.
        #expect(model.notes.count == 2)
        #expect(model.notes.contains { $0.conflictOf == id })
        settle()
        #expect(controller.textView === textView)
        type("!")
        scheduler.advance(by: .seconds(1))
        #expect(try vault.body(id) == "# Title\ntyped!")
        #expect(try copies(of: id).count == 1)
        textView.undoManager?.undo()
        #expect(textView.markdown != "# Title\ntyped!")
    }

    /// The vault has changed, but the main thread doesn't know yet.
    @Test func typingBetweenTheSyncAndTheNewsOfIt() throws {
        let (id, _) = try open("# Title\none")
        try write("# Title\nsynced", to: id)
        select("one")
        type("typed")
        scheduler.advance(by: .seconds(1))
        #expect(try vault.body(id) == "# Title\ntyped")
        #expect(try copies(of: id) == ["# Title\nsynced"])
        #expect(model.notes.count == 2)
        model.takeInSyncedChanges()
        #expect(model.text == "# Title\ntyped")
        #expect(try copies(of: id).count == 1)
    }

    @Test func leavingTheNoteBeforeTheNewsOfIt() throws {
        let (id, _) = try open("# Title\none")
        try write("# Title\nsynced", to: id)
        model.closeNote()
        model.takeInSyncedChanges()
        #expect(try vault.body(id) == "# Title\nsynced")
        #expect(try copies(of: id).isEmpty)
        #expect(model.openNoteID == nil)
    }

    @Test func theSameTextFromBothIsNoConflict() throws {
        let (id, _) = try open("# Title\none")
        select("one")
        type("two")
        try sync { try write("# Title\ntwo", to: id) }
        scheduler.advance(by: .seconds(10))
        #expect(try copies(of: id).isEmpty)
        #expect(vault.updates == 0)
        #expect(model.text == "# Title\ntwo")
    }

    /// The half-typed character stays. The synced text comes afterwards, or if the user
    /// goes on writing, it becomes a copy.
    @Test(arguments: [true, false])
    func whileACharacterIsTypedInSeveralSteps(isFinished: Bool) throws {
        let (id, textView) = try open("# Title\ncaf")
        textView.setSelectedRange(NSRange(location: 9, length: 0))
        let anywhere = NSRange(location: NSNotFound, length: 0)
        textView.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: anywhere)
        // Autosave comes first, so there is nothing unsaved.
        #expect(model.save())
        let before = textView.string
        try sync { try write("# Title\nsynced", to: id) }
        settle()
        #expect(textView.string == before)
        #expect(textView.hasMarkedText())
        if isFinished {
            textView.insertText("é", replacementRange: anywhere)
            scheduler.advance(by: .seconds(1))
            #expect(textView.markdown == "# Title\ncafé")
            #expect(try vault.body(id) == "# Title\ncafé")
            #expect(try copies(of: id) == ["# Title\nsynced"])
        } else {
            textView.unmarkText()
            scheduler.advance(by: .seconds(1))
            #expect(textView.markdown == model.text)
            let all = try [vault.body(id)] + copies(of: id)
            #expect(all.contains("# Title\nsynced"))
        }
    }

    /// The model has a note open that the editor doesn't show yet.
    @Test func whileTheEditorStillShowsAnotherNote() throws {
        let other = try vault.add("# Other")
        let (id, oldEditor) = try open("# Title\none")
        model.openNote(other)
        try sync { try write("# Other\nsynced", to: other) }
        // A last key in the old editor must not reach any note.
        oldEditor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        settle()
        #expect(controller.textView?.markdown == "# Other\nsynced")
        scheduler.advance(by: .seconds(10))
        #expect(try vault.body(id) == "# Title\none")
        #expect(try vault.body(other) == "# Other\nsynced")
        #expect(vault.updates == 0)
    }

    /// The first text of a note that nobody has typed in yet.
    @Test func beforeTheEditorExists() throws {
        let id = try vault.add("# Title")
        model.takeInSyncedChanges()
        model.openNote(id)
        try sync { try write("# Title\nsynced", to: id) }
        #expect(model.text == "# Title\nsynced")
        #expect(model.save())
        #expect(vault.updates == 0)
    }

    @Test func aTextThatCannotBeSavedStaysUntilItIsDiscarded() throws {
        let (id, _) = try open("# Title\none")
        select("one")
        type("typed")
        vault.updateError = .TooLarge(size: 2, limit: 1)
        try sync { try write("# Title\nsynced", to: id) }
        #expect(model.text == "# Title\ntyped")
        #expect(model.saveFailure != nil)
        #expect(try vault.body(id) == "# Title\nsynced")
        model.discardChanges()
        #expect(model.text == "# Title\nsynced")
        vault.updateError = nil
        #expect(model.save())
        #expect(vault.updates == 0)
    }

    // MARK: Deleted on another Mac

    @Test func aDeletedNoteStaysOnScreenAndTypingBringsItBack() throws {
        let (id, textView) = try open("# Title\none")
        try sync { try vault.vault.delete(id: id) }
        settle()
        #expect(model.isOpenNoteDeleted)
        #expect(model.notes.isEmpty)
        #expect(textView.markdown == "# Title\none")
        // Neither a save nor a command on it does harm.
        #expect(model.save())
        model.requestDeletion(of: id)
        #expect(model.pendingDeletion == nil)
        #expect(throws: VaultError.self) { try vault.vault.note(id: id) }

        // This vault never synced, so nothing is left of the note to bring back. The Rust
        // tests cover that, and `SyncServerTests` does with a server.
        model.closeNote()
        #expect(!model.isOpenNoteDeleted)
        #expect(model.openNoteID == nil)
        #expect(model.errorMessage == nil)
    }

    // MARK: Folders and the list

    @Test func theHighlightAndTheFolderStay() throws {
        let folder = try vault.addFolder("Folder")
        let b = try vault.add("b", in: folder), c = try vault.add("c", in: folder)
        model.takeInSyncedChanges()
        model.selectSidebar(.folder(folder))
        model.selectNote(c)
        try sync {
            _ = try vault.add("a", in: folder)
            _ = try vault.vault.renameFolder(id: folder, title: "Renamed")
        }
        #expect(model.notes.map(\.title) == ["a", "b", "c"])
        #expect(model.listSelection == c)
        #expect(model.selectedFolderTitle == "Renamed")
        // The highlighted note goes away, and then the folder does.
        try sync { try vault.vault.delete(id: c) }
        #expect(model.listSelection == b)
        try sync { try vault.vault.delete(id: folder) }
        #expect(model.sidebarSelection == .allNotes)
        #expect(model.errorMessage == nil)
    }

    @Test func aNameBeingEditedStays() throws {
        let id = try vault.add("m"), folder = try vault.addFolder("Folder")
        model.takeInSyncedChanges()
        model.beginRenaming(id)
        model.renameText = "typed"
        try sync {
            try write("synced", to: id)
            _ = try vault.add("a")
        }
        #expect(model.renamingID == id)
        #expect(model.renameText == "typed")
        #expect(model.notes.count == 1)
        model.commitRenaming()
        #expect(model.notes.map(\.title) == ["a", "typed"])

        // A name that wasn't changed doesn't replace the synced one.
        model.beginRenaming(folder)
        try sync { _ = try vault.vault.renameFolder(id: folder, title: "Synced") }
        model.commitRenaming()
        #expect(model.folders.map(\.title) == ["Synced"])

        model.beginRenaming(folder)
        model.renameText = "Too late"
        try sync { try vault.vault.delete(id: folder) }
        model.commitRenaming()
        #expect(model.folders.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func aFolderThatGrewWhileTheUserWasAskedIsNotDeleted() throws {
        let folder = try vault.addFolder("Folder")
        _ = try vault.add("one", in: folder)
        model.takeInSyncedChanges()
        model.requestDeletion(of: folder)
        #expect(model.pendingDeletion?.noteCount == 1)
        try sync { _ = try vault.add("two", in: folder) }
        model.confirmDeletion()
        #expect(model.pendingDeletion == nil)
        scheduler.advance(by: .zero)
        #expect(model.pendingDeletion?.noteCount == 2)
        model.confirmDeletion()
        #expect(model.folders.isEmpty)
        #expect(model.notes.isEmpty)
    }

    @Test func aNoteThatChangedWhileTheUserWasAskedIsNotDeleted() throws {
        let (id, _) = try open("# Title\none")
        // The user's own changes don't count.
        select("one")
        type("two")
        #expect(model.save())
        model.requestDeletion(of: id)
        try sync { try write("# Title\nsynced", to: id) }
        model.confirmDeletion()
        #expect(try vault.body(id) == "# Title\nsynced")
        scheduler.advance(by: .zero)
        model.confirmDeletion()
        #expect(model.notes.isEmpty)

        let other = try vault.add("other")
        model.takeInSyncedChanges()
        model.openNote(other)
        model.edit(other, text: "changed")
        model.requestDeletion(of: other)
        model.confirmDeletion()
        #expect(model.notes.isEmpty)
    }

    @Test func deletingWhatIsAlreadyDeleted() throws {
        let id = try vault.add("one")
        model.takeInSyncedChanges()
        model.requestDeletion(of: id)
        try sync { try vault.vault.delete(id: id) }
        model.confirmDeletion()
        #expect(model.notes.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func aSearchGetsNewResults() throws {
        _ = try vault.add("apple one")
        model.takeInSyncedChanges()
        model.searchText = "apple"
        try sync { _ = try vault.add("apple two") }
        #expect(model.notes.count == 2)
        #expect(model.searchText == "apple")
    }

    @Test func everyChangeOfTheUsersIsReportedAndNoneOfASync() throws {
        var changes = 0
        let (id, _) = try open("# Title")
        model.onChange = { changes += 1 }
        try sync { try write("# Synced", to: id) }
        #expect(changes == 0)
        func expectChange(_ what: String, _ work: () -> Void) {
            let before = changes
            work()
            #expect(changes > before, "\(what)")
        }
        expectChange("typing") { type("x") }
        expectChange("saving") { model.save() }
        expectChange("a new folder") { model.createFolder(in: nil) }
        let folder = try #require(model.folders.first?.id)
        model.renameText = "Name"
        expectChange("renaming") { model.commitRenaming() }
        expectChange("moving") { model.move(id, to: folder) }
        model.requestDeletion(of: folder)
        expectChange("deleting") { model.confirmDeletion() }
        expectChange("a new note") { model.createNote(in: nil) }
    }
}
