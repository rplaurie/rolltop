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

    /// The title of the highlighted row.
    private var highlighted: String? { mailbox.selection.flatMap(mailbox.row)?.title }

    /// As `LettersModel` does it after a look at the outbox.
    private func wait(for letters: [WaitingLetter]) {
        mailbox.waiting = { letters }
        mailbox.reloadWaiting()
    }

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

    @Test func anOpenLetterShowsItsWritersAddress() throws {
        vault.people = [Contact(id: lettersContact, name: "Ben", isNameConfirmed: false)]
        notes.selectSidebar(.inbox)
        mailbox.open(try #require(mailbox.rows.first?.id))
        #expect(mailbox.openLetter != nil && mailbox.openLetter?.writersAddress == nil)
        // It turns out to be true while the letter is open.
        vault.people[0].address = "221B Baker Street"
        notes.takeInLetters()
        #expect(mailbox.openLetter?.writersAddress == "221B Baker Street")
        notes.selectSidebar(.sent)
        mailbox.open(try #require(mailbox.rows.first?.id))
        #expect(mailbox.openLetter?.writersAddress == nil)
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
        wait(for: [first, second])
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
        wait(for: [])
        #expect(mailbox.openLetter == nil)
        #expect(titles == ["Sent"])
    }

    @Test func theArrowKeysStopAtTheEnds() {
        notes.selectSidebar(.inbox)
        mailbox.moveSelection(by: -1)
        #expect(highlighted == "Old")
        mailbox.moveSelection(by: 1)
        #expect(highlighted == "Old")
        mailbox.moveSelection(by: -1)
        mailbox.moveSelection(by: -1)
        #expect(highlighted == "New")
        // Each list starts without a highlight.
        notes.selectSidebar(.sent)
        #expect(mailbox.selection == nil)
        // An open letter has it.
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[1].id)
        mailbox.moveSelection(by: -1)
        mailbox.select(mailbox.rows[0].id)
        #expect(highlighted == "Old")
    }

    /// The list is drawn again when the number goes up.
    @Test func theRowsAreMadeOnlyWhenTheyChange() throws {
        notes.selectSidebar(.inbox)
        let change = mailbox.listChanges
        mailbox.moveSelection(by: 1)
        notes.takeInSyncedChanges()
        wait(for: [waitingLetter("Waiting")])
        vault.mail.append(letter("Sent too", in: .sent))
        notes.takeInSyncedChanges()
        _ = try vault.vault.saveDraft(id: nil, loadedBody: "", title: "Draft", body: "# Draft", answers: nil)
        mailbox.reloadDrafts()
        #expect(mailbox.listChanges == change && titles == ["New", "Old"])
        // They are there as soon as their list is.
        notes.selectSidebar(.sent)
        #expect(Set(titles) == ["Waiting", "Sent too", "Sent"] && titles.first == "Waiting")
        notes.selectSidebar(.drafts)
        #expect(titles == ["Draft"])
        #expect(mailbox.listChanges == change + 2)
    }

    @Test func theHighlightStaysThroughASync() {
        notes.selectSidebar(.inbox)
        mailbox.select(mailbox.rows[1].id)
        vault.mail.append(letter("Newest", date: .now.addingTimeInterval(10)))
        notes.takeInSyncedChanges()
        #expect(titles == ["Newest", "New", "Old"] && highlighted == "Old")
        // Without the highlighted one, the row in its place has it, or else the last.
        vault.mail.removeAll { $0.entry.title == "Old" }
        notes.takeInSyncedChanges()
        #expect(highlighted == "New")
        vault.mail.removeAll { $0.entry.title == "Newest" }
        notes.takeInSyncedChanges()
        #expect(highlighted == "New")
        vault.mail = []
        notes.takeInSyncedChanges()
        #expect(mailbox.rows.isEmpty && mailbox.selection == nil)
    }

    /// Whichever of them is sent, and in whatever order the vault and the outbox are read.
    @Test(arguments: ["First", "Second"]) func theHighlightFollowsALetterThatIsSent(title: String) throws {
        let waiting = [waitingLetter("First"), waitingLetter("Second")]
        wait(for: waiting)
        notes.selectSidebar(.sent)
        let letter = try #require(waiting.first { $0.title == title })
        mailbox.select(letter.id)
        vault.mail.append(RolltopTestSupport.letter(title, in: .sent, date: .now.addingTimeInterval(1)))
        mailbox.reload()
        #expect(mailbox.selection == letter.id)
        wait(for: waiting.filter { $0.id != letter.id })
        #expect(titles.count == 3 && highlighted == title && mailbox.selection != letter.id)
        // One that is taken back leaves the highlight to the next.
        let other = try #require(waiting.first { $0.id != letter.id })
        mailbox.select(other.id)
        wait(for: [])
        #expect(highlighted == title)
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
