import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// A sync says which parts of the vault it has changed, and only what shows those is read again.
/// `sync` stands for a sync: it changes the vault behind the model's back and then says so.
@MainActor
@Suite struct SyncedPartsTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let settings = SettingsDomain()
    private let scheduler = ManualScheduler()
    private let notes: NotesModel
    private let news = Counter()
    private var mailbox: MailboxModel { notes.mailbox }

    private final class Counter { var count = 0 }

    init() throws {
        directory = try TemporaryDirectory()
        vault = TestVault(try Vault.open(path: directory.url.appending(path: "vault").path, key: Data(repeating: 1, count: 32)))
        vault.mail = [letter("Hello", isNameConfirmed: false), letter("Mine", from: "Cleo", in: .sent)]
        notes = NotesModel(vault: vault, scheduler: scheduler, defaults: settings.defaults)
        notes.sort(by: .title)
        mailbox.onSync = { [news] in news.count += 1 }
    }

    /// What another Mac did, taken in by a sync. Returns what was read for that.
    @discardableResult
    private func sync(_ changes: VaultChanges, _ change: () throws -> Void) rethrows -> [String] {
        try change()
        _ = vault.takeReads()
        notes.takeInSyncedChanges(changes)
        return vault.takeReads()
    }

    @discardableResult
    private func sync(_ changes: VaultChanges) -> [String] { sync(changes) {} }

    private func write(_ body: String, to id: UUID) throws {
        _ = try vault.vault.updateNote(id: id, title: NoteTitle.title(of: body), body: body)
    }

    @discardableResult
    private func addDraft(_ body: String) throws -> UUID {
        try vault.vault.saveDraft(id: nil, loadedBody: "", title: LetterTitle.title(of: body), body: body, answers: nil).draft.entry.id
    }

    // MARK: What is read

    @Test(arguments: [
        (VaultChanges(notes: true), ["note", "entries"]),
        (VaultChanges(drafts: true), ["drafts"]),
        (VaultChanges(letters: true), ["inbox", "sent", "unread"]),
        // The names in letters and drafts are those of the contacts.
        (VaultChanges(contacts: true), ["inbox", "sent", "drafts", "contacts"]),
        (VaultChanges(notes: true, drafts: true), ["note", "entries", "drafts"]),
        (VaultChanges(notes: true, letters: true), ["note", "entries", "inbox", "sent", "unread"]),
        (VaultChanges.everything, ["note", "entries", "inbox", "sent", "drafts", "contacts", "unread"]),
        (VaultChanges(), []),
    ])
    func onlyWhatChangedIsRead(changes: VaultChanges, reads: [String]) throws {
        let id = try vault.add("# Open")
        sync(VaultChanges(notes: true))
        notes.openNote(id)
        var looks = 0
        notes.takeInDraft = { looks += 1 }
        #expect(sync(changes) == reads)
        #expect(looks == (changes.drafts ? 1 : 0))
        // Another Mac may have accepted someone's new key.
        #expect(news.count == (changes.contacts ? 1 : 0))
    }

    // MARK: Notes

    @Test func aNoteArrivesWhileTheInboxShows() throws {
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[0].id)
        let change = mailbox.listChanges
        try sync(VaultChanges(notes: true)) { _ = try vault.addFolder("Folder") }
        #expect(notes.folders.map(\.title) == ["Folder"])
        #expect(mailbox.openLetter != nil && mailbox.listChanges == change)
    }

    /// What was in a folder that is gone has moved, and nothing says so but the tree.
    @Test func aDeletedFolderMovesWhatWasInIt() throws {
        let outer = try vault.addFolder("Outer"), inner = try vault.addFolder("Inner", in: outer)
        let note = try vault.add("Note", in: inner)
        sync(VaultChanges(notes: true))
        notes.selectSidebar(.folder(inner))
        #expect(notes.notes.map(\.id) == [note])
        try sync(VaultChanges(notes: true)) {
            _ = try vault.vault.moveEntry(id: note, parentId: nil)
            try vault.vault.delete(id: outer)
        }
        #expect(notes.folders.isEmpty && notes.sidebarSelection == .allNotes && notes.notes.map(\.id) == [note])
    }

    // MARK: Letters

    @Test func aLetterArrivesWhileTheUserWrites() throws {
        let id = try vault.add("# Title\none"), other = try vault.add("Other")
        sync(VaultChanges(notes: true))
        notes.openNote(id)
        notes.edit(id, text: "# Title\ntyped")
        let (change, generation) = (notes.listChanges, notes.editorGeneration)
        sync(VaultChanges(letters: true)) { vault.mail.insert(letter("New"), at: 0) }
        #expect(mailbox.unreadCount == 2)
        #expect(notes.text == "# Title\ntyped" && notes.editorGeneration == generation && notes.listChanges == change)
        #expect(vault.updates == 0)
        // The text is saved as if nothing had happened.
        scheduler.advance(by: NotesModel.autosaveDelay)
        #expect(try vault.body(id) == "# Title\ntyped" && vault.updates == 1)
        notes.closeNote()
        #expect(notes.listSelection == id && Set(notes.notes.map(\.id)) == [id, other])
    }

    @Test func aLetterIsReadAndAnotherDeletedElsewhere() throws {
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[0].id)
        sync(VaultChanges(letters: true)) { vault.mail.insert(letter("New", isRead: true), at: 0) }
        #expect(mailbox.rows.map(\.title) == ["New", "Hello"] && mailbox.unreadCount == 0 && mailbox.openLetter?.row.title == "Hello")
        sync(VaultChanges(letters: true)) { vault.mail.removeAll { $0.entry.title == "Hello" } }
        #expect(mailbox.openLetter == nil && mailbox.rows.map(\.title) == ["New"])
        #expect(mailbox.selection == mailbox.rows[0].id)
    }

    // MARK: Contacts

    /// Only the contact has changed, but its name and the warning are on the letter too.
    @Test func aContactGetsItsNameAndTheOpenLetterShowsIt() throws {
        notes.selectSidebar(.inbox)
        mailbox.open(mailbox.rows[0].id)
        sync(VaultChanges(contacts: true)) {
            vault.people = [Contact(id: vault.mail[0].entry.contact!, name: "Ben Jonson", isNameConfirmed: true)]
            vault.mail[0].entry.name = "Ben Jonson"
            vault.mail[0].entry.isNameConfirmed = true
        }
        #expect(mailbox.contacts.map(\.name) == ["Ben Jonson"])
        #expect(mailbox.rows.map(\.name) == ["Ben Jonson"])
        guard case .letter(let open)? = mailbox.openLetter?.row else { Issue.record("The letter closed"); return }
        #expect(open.name == "Ben Jonson" && open.isNameConfirmed)
        #expect(news.count == 1)
    }

    // MARK: While something is being named

    @Test func aLetterDoesNotWaitForAName() throws {
        let id = try vault.add("Note")
        sync(VaultChanges(notes: true))
        notes.beginRenaming(id)
        notes.renameText = "typed"
        sync(VaultChanges(letters: true)) { vault.mail.append(letter("New")) }
        #expect(mailbox.unreadCount == 2 && notes.renameText == "typed" && notes.renamingID == id)
        _ = vault.takeReads()
        notes.cancelRenaming()
        #expect(vault.takeReads() == [])
    }

    @Test func aNoteWaitsForANameAlsoIfLettersComeAfterIt() throws {
        let id = try vault.add("m")
        sync(VaultChanges(notes: true))
        notes.beginRenaming(id)
        try sync(VaultChanges(notes: true)) { _ = try vault.add("a") }
        sync(VaultChanges(letters: true)) { vault.mail.append(letter("New")) }
        #expect(notes.notes.map(\.title) == ["m"] && notes.renamingID == id)
        notes.cancelRenaming()
        #expect(notes.notes.map(\.title) == ["a", "m"])
    }

    // MARK: Drafts

    @Test func aDraftBecomesANoteElsewhere() throws {
        let id = try addDraft("# Hello"), other = try addDraft("# Other")
        sync(VaultChanges(drafts: true))
        notes.selectSidebar(.drafts)
        #expect(Set(mailbox.rows.map(\.id)) == [id, other])
        try sync(VaultChanges(notes: true, drafts: true)) {
            _ = try vault.vault.moveDraft(id: id, parentId: nil, loadedBody: "# Hello", title: "Hello", body: "# Hello")
        }
        #expect(mailbox.rows.map(\.id) == [other] && notes.title(of: id) == "Hello")
    }
}

/// What becomes of a sync's news on their way from its thread to the models.
@MainActor
@Suite struct VaultRequestTests {
    /// What was shown, in that order.
    private final class Shown { var changes: [VaultChanges] = [] }

    private let mac: TestMac
    private let contents = Contents()

    /// The vault of `mac`, also after it has been closed and opened again.
    private final class Contents: @unchecked Sendable {
        var vault: TestVault?

        func open(_ vault: Vault) -> any VaultProtocol {
            let opened = TestVault(vault)
            self.vault = opened
            return opened
        }
    }

    init() throws {
        mac = try TestMac()
        mac.scheduler = ManualScheduler()
        mac.app.contents = { [contents] in contents.open($0) }
    }

    private func idle() async throws { try await mac.wait { !mac.sync.isRunning && mac.letters.isIdle } }

    /// Signs in, which opens the vault again, and does the first sync.
    private func signIn() async throws -> TestVault {
        _ = mac.sync
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await idle()
        let vault = try #require(contents.vault)
        _ = vault.takeReads()
        return vault
    }

    // MARK: Adding them together

    @Test func newsThatWaitAreAddedTogether() async throws {
        let shown = Shown()
        let observer = VaultObserver { shown.changes.append($0) }
        // The main thread is busy with this test, so all of them wait.
        observer.vaultChanged(changes: VaultChanges(notes: true))
        observer.vaultChanged(changes: VaultChanges(letters: true))
        observer.vaultChanged(changes: VaultChanges(notes: true, contacts: true))
        #expect(shown.changes.isEmpty)
        try await mac.wait { !shown.changes.isEmpty }
        #expect(shown.changes == [VaultChanges(notes: true, letters: true, contacts: true)])
        observer.takeIn()
        #expect(shown.changes.count == 1)

        // The next ones count from the beginning.
        observer.vaultChanged(changes: VaultChanges(drafts: true))
        try await mac.wait { shown.changes.count == 2 }
        #expect(shown.changes[1] == VaultChanges(drafts: true))
    }

    /// Many threads at once, and the main thread takes them in meanwhile.
    @Test func noneIsLost() async throws {
        let shown = Shown()
        for _ in 0..<50 {
            shown.changes = []
            let observer = VaultObserver { shown.changes.append($0) }
            await withTaskGroup(of: Void.self) { group in
                for changes in [
                    VaultChanges(notes: true), VaultChanges(drafts: true), VaultChanges(letters: true), VaultChanges(contacts: true),
                ] {
                    group.addTask { observer.vaultChanged(changes: changes) }
                }
            }
            observer.takeIn()
            for part in [\VaultChanges.notes, \.drafts, \.letters, \.contacts] {
                #expect(shown.changes.count { $0[keyPath: part] } == 1)
            }
        }
    }

    @Test func whatWaitsIsShownBeforeTheAnswer() async throws {
        let shown = Shown()
        let request = VaultRequest()
        let answer = await request.run(for: session("token"), show: { shown.changes.append($0) }) { observer in
            observer.vaultChanged(changes: VaultChanges(notes: true))
            observer.vaultChanged(changes: VaultChanges(letters: true))
            return shown.changes.count
        }
        #expect(answer == 0)
        #expect(shown.changes == [VaultChanges(notes: true, letters: true)])
    }

    // MARK: In a sync

    /// Several pages, and then the connection is lost.
    @Test func aSyncThatFailsLaterShowsAllPages() async throws {
        let vault = try await signIn()
        mac.client.onSync = { [mac] real, _, observer in
            _ = try real.createNote(parentId: nil, title: "First page", body: "First page")
            observer.vaultChanged(changes: VaultChanges(notes: true))
            await MainActor.run {
                vault.mail = [letter("Second page")]
                #expect(mac.app.notes != nil)
            }
            observer.vaultChanged(changes: VaultChanges(letters: true))
            throw SyncError.Offline(message: "")
        }
        mac.sync.serverDidChange()
        try await idle()
        #expect(mac.sync.state == .offline)
        #expect(mac.app.notes?.notes.map(\.title) == ["First page"])
        #expect(mac.app.notes?.mailbox.unreadCount == 1)
        let reads = vault.takeReads()
        #expect(reads.count { $0 == "entries" } == 1 && reads.count { $0 == "inbox" } == 1)
    }

    @Test func aSyncWithoutChangesReadsNothing() async throws {
        let vault = try await signIn()
        mac.sync.serverDidChange()
        try await idle()
        #expect(vault.takeReads() == [])
    }

    /// An exchange brings only these, but names on drafts can change with them.
    @Test func anExchangeReadsEverythingButTheNotes() async throws {
        let vault = try await signIn()
        mac.mail.onExchange = { _, observer in
            vault.mail = [letter("New")]
            vault.people = [Contact(id: UUID(), name: "Ben", isNameConfirmed: false)]
            observer.vaultChanged(changes: VaultChanges(letters: true, contacts: true))
            return lettersReport()
        }
        mac.letters.macDidWake()
        try await idle()
        #expect(mac.letters.unreadCount == 1 && mac.composer.contacts.map(\.name) == ["Ben"])
        #expect(vault.takeReads() == ["inbox", "sent", "drafts", "contacts", "unread"])
    }

    /// The Mac woke up in between. The page is in the vault, so it has to show, although the next
    /// sync brings nothing new.
    @Test func whatAnAbandonedSyncHadChangedStillShows() async throws {
        let vault = try await signIn()
        let gate = Gate(), told = Mutex(false)
        mac.client.onSync = { [syncs = mac.client.syncs.withLock { $0 }, client = mac.client] real, _, observer in
            guard client.syncs.withLock({ $0 }) == syncs + 1 else { return report() }
            _ = try real.createNote(parentId: nil, title: "Synced", body: "Synced")
            await gate.wait()
            observer.vaultChanged(changes: VaultChanges(notes: true))
            told.withLock { $0 = true }
            throw SyncError.Stopped
        }
        let syncs = mac.client.syncs.withLock { $0 }
        mac.sync.serverDidChange()
        try await mac.wait { mac.client.syncs.withLock { $0 } == syncs + 1 }
        try await mac.wait { (try? vault.vault.entries().count) == 1 }
        mac.sync.macDidWake()
        try await idle()
        #expect(mac.app.notes?.notes.isEmpty == true)
        gate.open()
        try await mac.wait { told.withLock { $0 } && mac.app.notes?.notes.isEmpty == false }
        #expect(mac.app.notes?.notes.map(\.title) == ["Synced"])
    }

    /// The notes were read again when they opened, so they have everything.
    @Test func aLateSyncLeavesNotesAloneThatHaveOpenedSince() async throws {
        let old = try await signIn()
        try await mac.flow.account.turnOnLock(password: "password")
        let gate = Gate(), told = Mutex(false), first = mac.client.syncs.withLock { $0 } + 1
        mac.client.onSync = { [client = mac.client] _, _, observer in
            guard client.syncs.withLock({ $0 }) == first else { return report() }
            await gate.wait()
            observer.vaultChanged(changes: .everything)
            told.withLock { $0 = true }
            throw SyncError.Stopped
        }
        mac.sync.serverDidChange()
        try await mac.wait { mac.client.syncs.withLock { $0 } == first }
        try await SessionEnd.lock.happen(on: mac)
        #expect(await mac.unlock(password: "password") == nil)
        try await idle()
        let new = try #require(contents.vault)
        #expect(new !== old)
        _ = (old.takeReads(), new.takeReads())
        gate.open()
        try await mac.wait { told.withLock { $0 } }
        for _ in 0..<20 { await Task.yield() }
        #expect(old.takeReads() == [] && new.takeReads() == [])
    }
}
