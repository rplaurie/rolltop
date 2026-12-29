import Foundation
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The list of letters that haven't been sent, and moving them to the desk.
@MainActor
@Suite struct DraftsTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let settings = SettingsDomain()
    private let notes: NotesModel
    private let changes = Counter()
    private var mailbox: MailboxModel { notes.mailbox }

    private final class Counter { var count = 0 }

    init() throws {
        directory = try TemporaryDirectory()
        vault = TestVault(try Vault.open(path: directory.url.appending(path: "vault").path, key: Data(repeating: 1, count: 32)))
        notes = NotesModel(vault: vault, scheduler: ManualScheduler(), defaults: settings.defaults)
        notes.onChange = { [changes] in changes.count += 1 }
    }

    /// Adds a draft and opens the list.
    @discardableResult
    private func add(_ body: String) throws -> UUID {
        let id = try vault.vault.saveDraft(id: nil, loadedBody: "", title: LetterTitle.title(of: body), body: body, answers: nil).draft.entry.id
        mailbox.reload()
        if notes.sidebarSelection != .drafts { notes.selectSidebar(.drafts) }
        return id
    }

    @Test func draftsAreOnlyInTheirList() throws {
        let id = try add("# Walrus\n\nseal")
        #expect(notes.isMailboxShown && mailbox.rows.map(\.id) == [id])
        for item in [SidebarItem.allNotes, .recentNotes, .inbox, .sent] {
            notes.selectSidebar(item)
            #expect(notes.notes.isEmpty && mailbox.rows.isEmpty)
        }
        notes.searchText = "seal"
        #expect(notes.notes.isEmpty)
    }

    @Test func aDraftMovesToTheDesk() throws {
        let folder = try vault.addFolder("Folder")
        notes.takeInSyncedChanges()
        let (first, second) = (try add("# Hello\n\nBen"), try add("# \n\nBen"))
        mailbox.select(first)
        #expect(notes.moveTarget == first && notes.noteTarget == nil && notes.deletionTarget == nil)
        #expect(notes.moveDestinations(for: first).map(\.title) == ["All Notes", "Folder"])
        #expect(notes.moveDestinations(for: first).allSatisfy { !$0.isCurrent })
        #expect(notes.canMove(first, to: nil) && notes.canMove(first, to: folder) && !notes.canMove(first, to: second))
        #expect(notes.move(first, to: folder))
        #expect(changes.count == 1)
        // The list stays, and the next one has the highlight.
        #expect(mailbox.rows.map(\.id) == [second] && mailbox.selection == second)
        #expect(try vault.note(id: first).parentId == folder)
        #expect(try vault.body(first) == "# Hello\n\nBen")

        // A note has a title.
        #expect(notes.move(second, to: nil))
        #expect(mailbox.rows.isEmpty && notes.moveTarget == nil)
        notes.selectSidebar(.allNotes)
        #expect(Set(notes.notes.map(\.title)) == ["Hello", "Untitled Letter"])
        #expect(try vault.body(second) == "# Untitled Letter\n\nBen")
        #expect(!notes.canMove(second, to: nil))
    }

    /// The first line of a letter is its title only if it's a heading.
    @Test(arguments: [
        ("", "# Untitled Letter"), ("# ", "# Untitled Letter"), ("\n\n", "# Untitled Letter"),
        ("Dear Ben,\nhi", "# Untitled Letter\n\nDear Ben,\nhi"), ("\n# \n\nBen", "# Untitled Letter\n\nBen"),
        ("- one\n- two", "# Untitled Letter\n\n- one\n- two"), ("## Hello\n\nBen", "## Hello\n\nBen"),
    ])
    func aDraftWithoutATitleGetsOneOnTheDesk(text: String, body: String) throws {
        let id = try add(text)
        #expect(notes.move(id, to: nil))
        let note = try vault.note(id: id)
        #expect(note.title == (body.contains("Hello") ? "Hello" : "Untitled Letter"))
        #expect(note.body.trimmingCharacters(in: .whitespacesAndNewlines) == body)
    }

    @Test func aDraftWithoutATitleShowsHowItStarts() throws {
        let mac = try TestMac()
        _ = try mac.app.vault?.saveDraft(id: nil, loadedBody: "", title: "", body: "Dear *Ben*,\n\nhi", answers: nil)
        mac.app.notes?.takeInSyncedChanges()
        #expect(mac.app.notes?.mailbox.drafts.map(\.preview) == ["Dear Ben, hi"])
    }

    @Test func aDraftMovesToANewFolder() throws {
        let id = try add("# Hello")
        notes.moveToNewFolder(id)
        let folder = try #require(notes.folders.first?.id)
        #expect(notes.renamingID == folder && notes.isNamingForMove)
        notes.commitRenaming()
        #expect(try vault.note(id: id).parentId == folder)
        #expect(mailbox.rows.isEmpty)
    }

    @Test func aDraftThatCannotBeMovedStays() throws {
        let id = try add("# Hello")
        vault.moveError = .Storage(message: "full")
        #expect(!notes.move(id, to: nil))
        #expect(notes.errorMessage != nil && mailbox.rows.map(\.id) == [id])
    }

    @Test func aDraftIsDeletedLikeANote() throws {
        let id = try add("# Hello")
        mailbox.select(id)
        mailbox.requestDeletion(of: try #require(notes.letterTarget))
        mailbox.cancelDeletion()
        #expect(mailbox.rows.count == 1)

        // Another Mac changes it while the user is being asked.
        mailbox.requestDeletion(of: mailbox.rows[0])
        _ = try vault.vault.saveDraft(id: id, loadedBody: "# Hello", title: "Hi", body: "# Hi", answers: nil)
        mailbox.confirmDeletion()
        #expect(mailbox.errorMessage != nil && mailbox.rows.map(\.title) == ["Hi"])

        mailbox.requestDeletion(of: mailbox.rows[0])
        mailbox.confirmDeletion()
        #expect(mailbox.rows.isEmpty && changes.count == 1)
    }

    @Test func theRowsSayWhomTheyAnswerAndWhen() throws {
        try add("# Hello")
        let row = mailbox.rows[0]
        #expect(row.name == nil && row.title == "Hello" && !row.isUnread && row.canDelete)
        #expect(NoteDates().description(of: row).hasPrefix("Edited today at"))
    }
}
