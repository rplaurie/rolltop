import AppKit
import RolltopCore
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// Two windows with notes. Both show their open note in a real editor, in windows that are never
/// on the screen.
@MainActor
@Suite struct WindowsTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let scheduler = ManualScheduler()
    private let settings = SettingsDomain()
    private let first: Side
    private let note: UUID

    /// Notes what the app asks for, and stays off the screen.
    private final class HiddenWindow: NSWindow {
        var isInDock = false
        var timesInFront = 0
        override var isMiniaturized: Bool { isInDock }
        override func deminiaturize(_ sender: Any?) { isInDock = false }
        override func makeKeyAndOrderFront(_ sender: Any?) { timesInFront += 1 }
    }

    /// A window, and the part of the app's `EditorPane` that matters here.
    @MainActor
    private final class Side {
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

        let model: NotesModel
        let controller = MarkdownEditorController()
        let window = HiddenWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        var editor: MarkdownTextView? { controller.textView }

        init(_ model: NotesModel) {
            self.model = model
            model.editor = controller
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Pane(model: model, controller: controller))
            model.windowDidOpen(window)
            settle()
        }

        func settle() {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date())
            window.contentView?.layoutSubtreeIfNeeded()
        }

        func select(_ string: String) {
            guard let editor else { return }
            editor.setSelectedRange((editor.string as NSString).range(of: string))
        }

        func type(_ text: String) {
            editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        /// As the view does when the user clicks in the window.
        func comeToFront() {
            model.windowDidComeToFront()
            settle()
        }
    }

    init() throws {
        directory = try TemporaryDirectory()
        vault = TestVault(try Vault.open(path: directory.url.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32)))
        note = try vault.add("# Title\none two\nthree")
        let model = NotesModel(vault: vault, scheduler: scheduler, defaults: settings.defaults)
        model.sort(by: .title)
        first = Side(model)
    }

    private func openWindow(_ note: UUID? = nil) throws -> Side {
        let side = Side(try #require(NotesModel(showing: note ?? self.note, beside: first.model)))
        side.comeToFront()
        return side
    }

    /// Checks that `open`, called in the first window, brings forward `second` with `note`.
    private func expectInFront(_ second: Side, _ open: () throws -> Void) rethrows {
        first.comeToFront()
        let place = (first.model.openNoteID, first.model.sidebarSelection, first.model.searchText, first.model.listSelection)
        let before = second.window.timesInFront
        try open()
        // That window is in front, and this one is as it was.
        #expect(second.window.timesInFront == before + 1 && first.model.store.front == second.model.id)
        #expect(place == (first.model.openNoteID, first.model.sidebarSelection, first.model.searchText, first.model.listSelection))
        #expect(first.model.store.windows.count { $0.openNoteID == note } == 1 && second.model.openNoteID == note)
    }

    /// Begins a character that takes several keys.
    private func compose(_ text: String, in side: Side) {
        side.editor?.setMarkedText(
            text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func copies() throws -> [String] {
        try vault.vault.recentNotes(limit: 100).filter { $0.conflictOf != nil }.map { try vault.body($0.id) }
    }

    /// Long enough for a save and for the other window to hear of it.
    private func pause() {
        scheduler.advance(by: NotesModel.autosaveDelay)
        scheduler.advance(by: .zero)
    }

    // MARK: Opening

    @Test func aNewWindowHasTheNoteAndNoSidebar() throws {
        let folder = try vault.addFolder("Folder"), inside = try vault.add("# Inside", in: folder)
        first.model.takeInSyncedChanges()
        first.model.selectSidebar(.folder(folder))
        _ = vault.takeReads()
        let model = try #require(NotesModel(showing: inside, beside: first.model))
        // Everything else is shared, so that the window is there at once.
        #expect(vault.takeReads() == ["note"])
        #expect(model.openNoteID == inside && model.text == "# Inside")
        #expect(!model.sidebar.isShown && first.model.sidebar.isShown)
        #expect(!model.windowTitle.contains("Inside"))
        #expect(model.windowTitle != first.model.windowTitle)
        #expect(first.model.openNoteID == nil)

        // Behind the note is the list that it was opened from.
        model.closeNote()
        #expect(model.sidebarSelection == .folder(folder))
        #expect(model.notes.map(\.id) == [inside] && model.listSelection == inside)
        model.selectSidebar(.allNotes)
        model.sidebar.isShown = true
        #expect(model.notes.count == 2)
        #expect(first.model.sidebarSelection == .folder(folder) && first.model.notes.count == 1)
    }

    @Test func aNoteThatIsGoneOpensNothing() throws {
        try vault.delete(id: note)
        #expect(NotesModel(showing: note, beside: first.model) == nil)
        #expect(first.model.errorMessage != nil)
        #expect(first.model.notes.isEmpty)
    }

    @Test func theyAreCalledByNumber() throws {
        let second = try openWindow()
        var third: Side? = try openWindow(vault.add("# Third"))
        #expect([first, second, third].map { $0?.model.windowTitle } == ["Rolltop", "Rolltop 2", "Rolltop 3"])
        third?.model.windowDidClose()
        third = nil
        #expect(try openWindow(vault.add("# Fourth")).model.windowTitle == "Rolltop 3")
    }

    // MARK: One window for each note

    @Test func aNoteThatIsOpenComesToTheFront() throws {
        let second = try openWindow()
        second.select("one")
        second.type("typed")
        expectInFront(second) { first.model.openNote(note) }
        expectInFront(second) { #expect(NotesModel(showing: note, beside: first.model) == nil) }
        first.model.searchText = "three"
        expectInFront(second) { first.model.openNote(note) }
        #expect(first.model.errorMessage == nil && first.model.store.windows.count == 2)
        // Nothing has happened to its text, and the cursor is where it was.
        #expect(second.editor?.markdown == "# Title\ntyped two\nthree")
        second.type("!")
        #expect(second.model.save())
        #expect(try vault.body(note) == "# Title\ntyped! two\nthree" && copies().isEmpty)
    }

    /// A note that the window shows itself stays open.
    @Test func openingItFromAnotherNote() throws {
        let second = try openWindow(), other = try vault.add("# Other")
        first.model.takeInSyncedChanges()
        first.model.openNote(other)
        first.settle()
        first.select("Other")
        first.type("Typed")
        expectInFront(second) { first.model.openNote(note) }
        #expect(first.model.text == "# Typed" && first.editor?.markdown == "# Typed")
        second.model.openNote(other)
        #expect(first.model.store.front == first.model.id && first.window.timesInFront == 1)
        #expect(second.model.openNoteID == note)
    }

    @Test func aMinimizedWindowCounts() throws {
        let second = try openWindow()
        second.window.isInDock = true
        expectInFront(second) { first.model.openNote(note) }
        #expect(!second.window.isInDock)
    }

    @Test func itsEditorGetsTheKeyboard() throws {
        let second = try openWindow()
        second.window.makeFirstResponder(nil)
        expectInFront(second) { first.model.openNote(note) }
        #expect(second.window.firstResponder === second.editor)
    }

    @Test func aClosedWindowHasNoNote() throws {
        let second = try openWindow()
        second.model.closeNote()
        first.model.openNote(note)
        first.settle()
        first.model.focusMode.enter()
        first.select("one")
        compose("ni", in: first)
        #expect(first.model.prepareToClose { _ in false })
        first.model.windowDidClose()
        #expect(try vault.body(note) == "# Title\nni two\nthree")
        #expect(first.model.openNoteID == nil && !first.model.focusMode.isOn)

        // So it opens where the user asks for it.
        second.comeToFront()
        second.model.openNote(note)
        #expect(second.model.openNoteID == note && first.window.timesInFront == 0)
        // Back again, the first window has its list.
        first.model.windowDidOpen(first.window)
        #expect(first.model.notes.map(\.id) == [note] && first.model.listSelection == note)

        second.model.windowDidClose()
        first.model.openNote(note)
        #expect(first.model.openNoteID == note)
    }

    @Test func aNewNoteOpensOnlyWhereItWasMade() throws {
        let second = try openWindow()
        second.model.createNote(in: nil)
        let new = try #require(second.model.openNoteID)
        scheduler.advance(by: .zero)
        #expect(first.model.notes.contains { $0.id == new } && first.model.openNoteID == nil)
        first.comeToFront()
        first.model.openNote(new)
        #expect(first.model.openNoteID == nil && first.model.store.front == second.model.id)
    }

    @Test func aConflictCopyAndItsOriginal() throws {
        let second = try openWindow()
        second.select("one")
        second.type("typed")
        try vault.vault.replace(note, with: "# Title\nsynced")
        first.model.takeInSyncedChanges()
        // The other window saves then, and this one hears of the copy.
        for _ in 0..<2 { scheduler.advance(by: .zero) }
        #expect(second.model.text == "# Title\ntyped two\nthree")
        let copy = try #require(first.model.notes.first { $0.id != note }).id
        first.comeToFront()
        first.model.openNote(copy)
        #expect(first.model.openNoteID == copy && first.model.text == "# Title\nsynced")
        // As the button in the copy does.
        let original = try #require(first.model.originalOfOpenNote)
        #expect(original == note)
        expectInFront(second) { first.model.openNote(original) }
        #expect(first.model.openNoteID == copy)
    }

    /// As if the user had opened the note in that window.
    @Test func aLetterAboveTheNoteLeaves() throws {
        let second = try openWindow(vault.add("# Other"))
        first.model.openNote(note)
        var canLeave = false
        first.model.leaveLetter = { [model = first.model] in
            if canLeave { model.leaveLetter = nil }
            return canLeave
        }
        second.model.openNote(note)
        #expect(first.model.store.front == first.model.id && first.model.isWritingLetter)
        canLeave = true
        second.comeToFront()
        second.model.openNote(note)
        #expect(first.model.store.front == first.model.id && first.model.isNoteShown)
    }

    // MARK: Saving

    @Test func textThatAnInputMethodHasNotFinishedIsSavedWhenTheWindowCloses() throws {
        let second = try openWindow()
        second.select("one")
        compose("ni", in: second)
        #expect(second.model.prepareToClose { _ in false })
        #expect(try vault.body(note) == "# Title\nni two\nthree")
    }

    @Test func itIsSavedWhenTheNotesAreLocked() throws {
        let second = try openWindow(), other = try vault.add("# Other")
        first.model.openNote(other)
        first.settle()
        for side in [first, second] {
            side.editor?.setSelectedRange(NSRange(location: 0, length: 0))
            compose("ni", in: side)
        }
        // The vault is closed after this.
        var saved: Set<String> = []
        vault.onClose = { [vault, note] in saved = Set([note, other].compactMap { try? vault.body($0) }) }
        #expect(first.model.closeVault())
        #expect(saved == ["# niTitle\none two\nthree", "# niOther"])
    }

    @Test func aWindowThatCannotSaveKeepsItsText() throws {
        let second = try openWindow()
        second.select("one")
        second.type("typed")
        vault.updateError = .Storage(message: "disk full")
        pause()
        expectInFront(second) { first.model.openNote(note) }
        #expect(second.model.saveFailure != nil && second.editor?.markdown == "# Title\ntyped two\nthree")
        #expect(!second.model.prepareToClose { _ in false })
    }

    @Test func aSyncReachesAllWindows() throws {
        let second = try openWindow(), editor = try #require(second.editor)
        second.select("three")
        try vault.vault.replace(note, with: "# New\none two\nthree")
        first.model.takeInSyncedChanges()
        scheduler.advance(by: .zero)
        #expect(editor.markdown == "# New\none two\nthree" && second.model.text == editor.markdown)
        #expect((editor.string as NSString).substring(with: editor.selectedRange()) == "three")
        #expect(editor.undoManager?.undoMenuItemTitle.contains("Change from Another Mac") == true)
        #expect(first.model.notes.map(\.title) == ["New"])
    }

    // MARK: Deleting, renaming and moving

    @Test func deletingANoteThatIsOpenElsewhere() throws {
        let second = try openWindow()
        first.comeToFront()
        first.model.requestDeletion(of: note)
        first.model.confirmDeletion()
        #expect(first.model.notes.isEmpty)
        scheduler.advance(by: .zero)
        #expect(second.model.isOpenNoteDeleted)
        #expect(second.editor?.markdown == "# Title\none two\nthree")
        #expect(try vault.entries().isEmpty)

        second.comeToFront()
        second.select("one")
        second.type("1")
        pause()
        #expect(!second.model.isOpenNoteDeleted && second.model.saveFailure == nil)
        // The vault has never synced, and so has nothing left of the old one.
        let new = try #require(second.model.openNoteID)
        #expect(first.model.notes.map(\.id) == [new] && new != note)
        #expect(try vault.body(new) == "# Title\n1 two\nthree")
        // The editor can't know of the new id yet.
        second.type("!")
        #expect(second.model.save())
        #expect(try vault.body(new) == "# Title\n1! two\nthree")
    }

    /// The question is a sheet of its own window. The user can still type in the other one.
    @Test func whatIsTypedDuringTheQuestionIsAskedAbout() throws {
        let second = try openWindow()
        first.comeToFront()
        first.model.requestDeletion(of: note)
        second.select("one")
        second.type("1")
        first.model.confirmDeletion()
        scheduler.advance(by: .zero)
        #expect(first.model.pendingDeletion != nil)
        #expect(try vault.body(note) == "# Title\n1 two\nthree")
        first.model.confirmDeletion()
        #expect(try vault.entries().isEmpty)
    }

    @Test func deletingTheFolderThatAnotherWindowShows() throws {
        let folder = try vault.addFolder("Folder")
        first.model.takeInSyncedChanges()
        let second = try openWindow()
        second.model.closeNote()
        second.model.selectSidebar(.folder(folder))
        first.model.requestDeletion(of: folder)
        first.model.confirmDeletion()
        scheduler.advance(by: .zero)
        #expect(second.model.sidebarSelection == .allNotes)
        #expect(second.model.folders.isEmpty && second.model.notes.map(\.id) == [note])
    }

    @Test func renamingANoteThatIsOpenElsewhere() throws {
        let second = try openWindow(), editor = try #require(second.editor)
        second.select("one")
        second.type("1")
        first.model.beginRenaming(note)
        first.model.renameText = "Name"
        first.model.commitRenaming()
        scheduler.advance(by: .zero)
        // In place, as one step for undo.
        #expect(second.editor === editor && editor.markdown == "# Name\n1 two\nthree" && second.model.text == editor.markdown)
        #expect(editor.undoManager?.undoMenuItemTitle.contains("Change from Another Window") == true)
        #expect(try copies().isEmpty)
    }

    /// As with a sync, the row that is being named must not move or go away.
    @Test func namingGoesOnWhileAnotherWindowChangesThings() throws {
        let second = try openWindow()
        first.model.createFolder(in: nil)
        first.model.renameText = "Half a na"
        second.model.createFolder(in: nil)
        second.model.cancelRenaming()
        scheduler.advance(by: .zero)
        #expect(first.model.folders.count == 1 && first.model.renamingID != nil && first.model.renameText == "Half a na")
        first.model.commitRenaming()
        #expect(first.model.folders.map(\.title).sorted() == ["Half a na", "New Folder"])
        scheduler.advance(by: .zero)
        #expect(second.model.folders.map(\.title).sorted() == ["Half a na", "New Folder"])
    }

    @Test func movingANoteThatIsOpenElsewhere() throws {
        let folder = try vault.addFolder("Folder")
        first.model.takeInSyncedChanges()
        let second = try openWindow()
        second.select("one")
        second.type("1")
        first.model.selectSidebar(.folder(folder))
        second.model.move(note, to: folder)
        scheduler.advance(by: .zero)
        #expect(first.model.notes.map(\.id) == [note])
        #expect(second.model.text == "# Title\n1 two\nthree")
        #expect(second.model.moveDestinations(for: note).contains { $0.isCurrent && $0.folder == folder })
        #expect(try copies().isEmpty)
    }

    // MARK: Lists

    /// Making a long list again takes a moment.
    @Test func theOtherListWaitsUntilTypingPauses() throws {
        let second = try openWindow()
        second.select("Title")
        second.type("New")
        #expect(second.model.save())
        second.type("er")
        scheduler.advance(by: .zero)
        #expect(first.model.notes.map(\.title) == ["Title"])
        second.type("!")
        pause()
        scheduler.advance(by: NotesModel.busyDelay)
        scheduler.advance(by: NotesModel.busyDelay)
        #expect(first.model.notes.map(\.title) == ["Newer!"])

        // Going there doesn't wait.
        second.type("?")
        #expect(second.model.save())
        second.type("?")
        first.comeToFront()
        #expect(first.model.notes.map(\.title) == ["Newer!?"])
    }

    @Test func eachWindowHasItsOwnPlaceAndOrder() throws {
        let other = try vault.add("# Another")
        first.model.takeInSyncedChanges()
        let second = try openWindow()
        second.model.closeNote()
        #expect(second.model.order == first.model.order)
        second.model.sort(by: .title)
        #expect(second.model.notes.map(\.id) == [note, other])
        #expect(first.model.notes.map(\.id) == [other, note])
        second.model.searchText = "three"
        #expect(second.model.notes.map(\.id) == [note])
        #expect(!first.model.isSearching && first.model.notes.count == 2)
        second.model.focusSearch()
        #expect(first.model.searchFocusRequest == 0)
        second.model.focusMode.enter()
        #expect(!first.model.focusMode.isOn)
    }

    @Test func wordsAreLearnedForAllWindows() throws {
        let second = try openWindow()
        second.model.setLearned("Rolltop", true)
        #expect(first.model.learnedWords == ["Rolltop"])
    }

    @Test func aLetterReadInOneWindowIsReadInTheOther() throws {
        let letter = letter("Hello")
        vault.mail = [letter]
        first.model.mailbox.reload()
        let second = try openWindow()
        for side in [first, second] { side.model.selectSidebar(.inbox) }
        #expect(second.model.mailbox.rows.map(\.isUnread) == [true])
        second.model.mailbox.open(letter.entry.id)
        scheduler.advance(by: .zero)
        #expect(first.model.mailbox.rows.map(\.isUnread) == [false])
        #expect(first.model.mailbox.openLetter == nil && first.model.mailbox.unreadCount == 0)

        first.model.mailbox.requestDeletion(of: first.model.mailbox.rows[0])
        first.model.mailbox.confirmDeletion()
        scheduler.advance(by: .zero)
        #expect(second.model.mailbox.openLetter == nil && second.model.mailbox.rows.isEmpty)
    }
}

/// What the app does with several windows.
@MainActor
@Suite struct AppWindowsTests {
    private let mac: TestMac
    private var app: AppModel { mac.app }

    init() throws {
        mac = try TestMac()
        for title in ["# One\n1", "# Two\n2"] { try mac.write(title) }
    }

    private func first() throws -> NotesModel { try #require(app.notes) }

    private func id(_ title: String) throws -> UUID { try #require(first().notes.first { $0.title == title }).id }

    private func openWindow(_ title: String) throws -> NotesModel {
        let id = try #require(app.addWindow(showing: id(title), from: first()))
        let model = try #require(app.notes(inWindow: id))
        model.windowDidComeToFront()
        return model
    }

    private func signIn() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
    }

    @Test func commandsAreForTheWindowInFront() throws {
        let first = try first()
        #expect(app.frontNotes === first)
        let second = try openWindow("One"), third = try openWindow("Two")
        #expect(app.frontNotes === third)
        second.windowDidComeToFront()
        #expect(app.frontNotes === second)
        // This one is open already.
        mac.sync.showNote(try id("Two"))
        #expect(app.frontNotes === third && second.openNoteID != third.openNoteID && first.openNoteID == nil)

        // Another app or Settings can be in front after that.
        second.windowDidComeToFront()
        app.windowDidClose(second)
        #expect(app.frontNotes === first && app.notes(inWindow: second.id) == nil)
        app.windowDidClose(first)
        #expect(app.frontNotes === third && app.notes === first)
        #expect(third.isFirstOnScreen && !first.isFirstOnScreen)
    }

    @Test func aClosedWindowIsForgotten() throws {
        weak var closed: NotesModel?
        try autoreleasepool {
            let second = try openWindow("One")
            closed = second
            app.windowDidClose(second)
        }
        #expect(closed == nil)
        #expect(app.allWindows.count == 1)
    }

    @Test func lockingSavesAndClosesAllWindows() async throws {
        try await signIn()
        let first = try first(), one = try id("One"), two = try id("Two")
        first.openNote(two)
        let second = try openWindow("One")
        second.edit(one, text: "# One\nsecond")
        first.edit(two, text: "# Two\nfirst")
        try mac.flow.account.lockNow()
        #expect(app.lockedName == "Ada")
        #expect(app.notes(inWindow: second.id) == nil && app.otherWindows.isEmpty)
        #expect(app.frontNotes == nil && app.allWindows.isEmpty)

        #expect(await mac.unlock(password: "password") == nil)
        // Only the first window comes back, without a note.
        #expect(app.allWindows.count == 1 && app.notes?.openNoteID == nil)
        #expect(try app.vault?.note(id: one).body == "# One\nsecond")
        #expect(try app.vault?.note(id: two).body == "# Two\nfirst")
    }

    @Test func aWindowThatCannotSaveKeepsTheNotesOpen() async throws {
        try await signIn()
        let second = try openWindow("One"), one = try id("One")
        let long = String(repeating: "x", count: maxNoteBytes + 1)
        second.edit(one, text: long)
        #expect(throws: (any Error).self) { try mac.flow.account.lockNow() }
        #expect(app.lockedName == nil && second.text == long && second.saveFailure != nil)
        #expect(app.save() === second)

        let export = ExportModel(app: app, composers: mac.composers)
        await export.export(to: URL(filePath: "/dev/null/never"))
        guard case .failed(let message) = export.state else { Issue.record("It was exported"); return }
        #expect(message.contains(try #require(second.saveFailure)))
    }

    /// Signing in to an account moves the notes to its key, so they close for a moment.
    @Test func windowsComeBackAfterAMoveToAnotherKey() async throws {
        let one = try id("One"), two = try id("Two")
        try first().openNote(two)
        let old = try openWindow("One")
        old.edit(one, text: "# One\ntyped")
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        let new = try #require(app.notes(inWindow: old.id))
        #expect(new !== old && new.openNoteID == one && new.text == "# One\ntyped")
        #expect(new.store === app.notes?.store && app.notes?.openNoteID == two)
    }

    // MARK: Letters

    @Test func aNoteIsSentWhileAnotherWindowHasIt() throws {
        let second = try openWindow("One"), one = try id("One")
        second.edit(one, text: "# One\nnot saved")
        try mac.composers.start(.note(one), in: first())
        #expect(mac.composer.text == "# One\nnot saved")
        #expect(try first().isWritingLetter && !second.isWritingLetter)
        #expect(second.noteTarget == one)
        // The note goes on in its window, and the letter in the other.
        second.edit(one, text: "# One\nmore")
        mac.composer.edit("# One\nDear Ben", generation: mac.composer.generation)
        #expect(app.save() == nil && mac.composer.save())
        #expect(try app.vault?.note(id: one).body == "# One\nmore")
        second.closeNote()
        #expect(mac.composer.source == .note(one))
    }

    @Test func aDraftThatAnotherWindowMoves() async throws {
        let second = try openWindow("One")
        second.selectSidebar(.drafts)
        mac.composer.start(.blank)
        mac.composer.edit("# Draft\nDear Ben", generation: mac.composer.generation)
        #expect(mac.composer.save())
        // The list there has it at once, and not only after the letter has closed.
        try await mac.wait { second.mailbox.drafts.count == 1 && second.mailbox.rows.count == 1 }
        let draft = try #require(second.mailbox.drafts.first?.id)
        #expect(second.move(draft, to: nil))
        try await mac.wait { mac.composer.isDraftGone }
        #expect(mac.composer.text == "# Draft\nDear Ben")
        mac.composer.edit("# Draft\nDear Ben,", generation: mac.composer.generation)
        #expect(mac.composer.save() && !mac.composer.isDraftGone)
        #expect(try app.vault?.drafts().count == 1)
        mac.composer.leave()
        // A letter covers the first window's list.
        try await mac.wait { app.notes?.notes.count == 3 }
    }

    @Test func questionsAboutLettersAreInTheWindowInFront() throws {
        let second = try openWindow("One")
        mac.letters.sheet = .macs
        #expect(mac.letters.sheetWindow == second.id)
        try first().windowDidComeToFront()
        #expect(mac.letters.sheetWindow == second.id)
        mac.letters.sheet = nil
        mac.letters.sheet = .macs
        #expect(try mac.letters.sheetWindow == first().id)
    }
}
