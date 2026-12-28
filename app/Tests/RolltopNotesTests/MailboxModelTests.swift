import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The lists of letters and the open letter.
@MainActor
@Suite struct MailboxModelTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let settings = SettingsDomain()
    private let notes: NotesModel
    private var mailbox: MailboxModel { notes.mailbox }

    init() throws {
        directory = try TemporaryDirectory()
        vault = TestVault(try Vault.open(path: directory.url.appending(path: "vault").path, key: Data(repeating: 1, count: 32)))
        vault.mail = [
            letter("Old", isRead: true, date: .now.addingTimeInterval(-1000)), letter("New"),
            letter("Sent", from: "Cleo", in: .sent),
        ]
        notes = NotesModel(vault: vault, scheduler: ManualScheduler(), defaults: settings.defaults)
    }

    private var titles: [String] { mailbox.rows.map(\.title) }

    @Test func theSidebarChoosesTheList() throws {
        #expect(!notes.isMailboxShown)
        #expect(mailbox.rows.isEmpty)
        #expect(mailbox.unreadCount == 1)
        notes.selectSidebar(.inbox)
        #expect(notes.isMailboxShown)
        #expect(titles == ["New", "Old"])
        #expect(notes.notes.isEmpty)
        notes.selectSidebar(.sent)
        #expect(titles == ["Sent"])
        notes.searchText = "x"
        #expect(!notes.isMailboxShown)
        notes.searchText = ""
        notes.createNote(in: nil)
        #expect(!notes.isMailboxShown)
    }

    @Test func openingALetterMarksItAsRead() throws {
        var changes = 0
        notes.onChange = { changes += 1 }
        notes.selectSidebar(.inbox)
        mailbox.moveSelection(by: 1)
        let id = try #require(mailbox.selection)
        mailbox.open(id)
        #expect(mailbox.openLetter?.body == "# New\n\nText")
        #expect(mailbox.openLetter?.row.isUnread == false)
        #expect(mailbox.unreadCount == 0)
        #expect(changes == 1)
        #expect(notes.isLetterOpen)
        #expect(notes.letterTarget?.id == id)
        // Back to the list, as a click on the selected row of the sidebar does.
        notes.selectSidebar(.inbox)
        #expect(mailbox.openLetter == nil)
        #expect(mailbox.selection == id)
        mailbox.open(id)
        #expect(changes == 1)
        notes.searchText = "x"
        #expect(mailbox.openLetter == nil)
    }

    @Test func deleting() throws {
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[0].id)
        mailbox.requestDeletion(of: try #require(notes.letterTarget))
        #expect(titles.count == 2)
        mailbox.confirmDeletion()
        #expect(mailbox.openLetter == nil)
        #expect(titles == ["Old"])
        #expect(mailbox.selection == mailbox.rows[0].id)
        vault.deleteError = .Storage(message: "disk full")
        mailbox.requestDeletion(of: mailbox.rows[0])
        mailbox.confirmDeletion()
        #expect(mailbox.errorMessage?.contains("disk full") == true)
        #expect(titles == ["Old"])
    }

    @Test func aSyncBringsAndTakesLetters() throws {
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[0].id)
        vault.mail.append(letter("Newest", date: .now.addingTimeInterval(10)))
        notes.takeInSyncedChanges()
        #expect(titles == ["Newest", "New", "Old"])
        #expect(mailbox.openLetter?.row.title == "New")
        #expect(mailbox.unreadCount == 1)
        vault.mail.removeAll { $0.entry.title == "New" }
        notes.takeInSyncedChanges()
        #expect(mailbox.openLetter == nil)
    }

    @Test func waitingLettersComeFirstInSent() throws {
        var discarded: [UUID] = []
        let first = waitingLetter("First"), second = waitingLetter("Second", mayBeSent: true)
        mailbox.readWaiting = { _ in "# First" }
        mailbox.discardWaiting = { discarded.append($0) }
        mailbox.waiting = [first, second]
        notes.selectSidebar(.sent)
        #expect(titles == ["Second", "First", "Sent"])
        mailbox.requestDeletion(of: .waiting(second))
        #expect(mailbox.pendingDeletion == nil)
        mailbox.open(first.id)
        #expect(mailbox.openLetter?.body == "# First")
        mailbox.requestDeletion(of: .waiting(first))
        mailbox.confirmDeletion()
        #expect(discarded == [first.id])
        // It has been sent.
        mailbox.waiting = []
        #expect(mailbox.openLetter == nil)
        #expect(titles == ["Sent"])
    }

    /// Letters can't be moved, renamed or deleted like notes.
    @Test func commandsForNotesLeaveLettersAlone() throws {
        notes.selectSidebar(.inbox)
        mailbox.moveSelection(by: 1)
        let id = try #require(mailbox.selection)
        #expect(notes.moveTarget == nil)
        #expect(notes.deletionTarget == nil)
        #expect(!notes.canMove(id, to: nil))
        notes.beginRenaming(id)
        #expect(notes.renamingID == nil)
        notes.focusedPane = .sidebar
        #expect(notes.letterTarget == nil)
    }
}
