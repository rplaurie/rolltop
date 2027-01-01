import AppKit
import Observation
import RolltopCore
import RolltopEditor

/// A row of the sidebar.
public enum SidebarItem: Hashable, Sendable {
    case allNotes
    case recentNotes
    case folder(UUID)
    case inbox
    case drafts
    case sent

    /// Nil for notes.
    var mailbox: MailboxModel.Box? {
        switch self {
        case .inbox: .inbox
        case .drafts: .drafts
        case .sent: .sent
        case .allNotes, .recentNotes, .folder: nil
        }
    }

    init(_ mailbox: MailboxModel.Box) {
        self = switch mailbox {
        case .inbox: .inbox
        case .drafts: .drafts
        case .sent: .sent
        }
    }
}

/// The parts of the window that can have the keyboard focus.
public enum Pane: Hashable, Sendable {
    case sidebar
    case noteList
    case search
}

/// A deletion waiting for the user to confirm it.
public struct PendingDeletion: Equatable {
    public let id: UUID
    public let isFolder: Bool
    public let title: String
    /// How much is inside a folder, at any depth.
    public let noteCount: Int
    public let folderCount: Int

    public var message: String {
        guard isFolder else { return "You can’t undo this." }
        let notes = noteCount == 1 ? "1 note" : "\(noteCount) notes"
        let folders = folderCount == 1 ? "1 folder" : "\(folderCount) folders"
        switch (noteCount, folderCount) {
        case (0, 0): return "The folder is empty. You can’t undo this."
        case (_, 0): return "This also deletes the \(notes) inside it. You can’t undo this."
        case (0, _): return "This also deletes the \(folders) inside it. You can’t undo this."
        default: return "This also deletes the \(notes) and \(folders) inside it. You can’t undo this."
        }
    }
}

/// The state of one window: its sidebar, its note list and its open note. The main pane shows
/// the open note, or the note list if there is none. `NotesStore` has what all windows share, and
/// `LetterComposers` has the letter that the user is writing in each.
///
/// The open note autosaves shortly after typing stops. Everything that leaves it
/// saves it first, and stays put if that fails, so its text is never dropped
/// unless the user chooses to discard it.
///
/// A sync changes the vault at any moment, on another thread, and
/// `takeInSyncedChanges` then shows that. So `savedText` always says which version of the
/// open note the editor's text was made from. If the vault has another one by the time
/// it's saved, both texts survive.
///
/// A note is open in one window at most, see `NotesStore.bringForward`. Another window can still
/// delete, move or rename it in its list. That is as if another Mac had done it.
@MainActor
@Observable
public final class NotesModel: Identifiable {
    /// How long typing must pause before the note is saved.
    public static let autosaveDelay: Duration = .milliseconds(500)
    /// The longest that text stays unsaved while typing doesn't pause.
    public static let autosaveDeadline: Duration = .seconds(5)
    /// How long to wait before showing a synced text if the editor is busy.
    static let busyDelay: Duration = .milliseconds(300)
    /// How many notes Recent Notes holds.
    public static let recentNotesLimit = 20

    // MARK: The window

    public let id: UUID
    /// Whether this is the first window. It can be closed while others are open, and keeps its state then.
    public let isFirst: Bool
    /// What macOS calls the window in its menus. Nothing of a note, because macOS can keep it.
    public let windowTitle: String
    /// False while the window is closed.
    public private(set) var isOnScreen = true
    /// Set by the view.
    @ObservationIgnored public private(set) weak var window: NSWindow?
    public let focusMode: FocusMode
    @ObservationIgnored let store: NotesStore

    // MARK: State

    public private(set) var folders: [FolderNode] = []
    public var expandedFolders: Set<UUID> = []
    /// What the note list is about, unless the user is searching.
    public private(set) var sidebarSelection: SidebarItem = .allNotes {
        didSet {
            sidebarHighlight = sidebarSelection
            mailbox.shown = sidebarSelection.mailbox
        }
    }
    /// The sidebar's highlighted row. Differs from `sidebarSelection` only for a
    /// moment, after a click that was refused.
    public private(set) var sidebarHighlight: SidebarItem = .allNotes

    /// The notes in the note list: the selected folder's, or the search results.
    public private(set) var notes: [Entry] {
        get {
            _ = listChanges
            return listed
        }
        set {
            listed = newValue
            listChanges += 1
        }
    }
    /// Goes up with each change of `notes` that has to show, so that views don't compare
    /// thousands of entries to find out.
    public private(set) var listChanges = 0
    @ObservationIgnored private var listed: [Entry] = []
    /// Whether `listed` has changed without `listChanges` going up, while a note hid the list.
    @ObservationIgnored private var isListOutdated = false
    /// How All Notes and the folders are sorted. Other lists have their own order.
    public private(set) var order: NoteOrder
    /// The note list's highlighted row. While a note is open, that note's, unless
    /// it was moved out of the list.
    public private(set) var listSelection: UUID?
    /// Searches every note while it isn't blank. The results take the open note's
    /// place, so searching is refused if that note can't be saved.
    public var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            if isRevertingSearch { return }
            if isSearching, isListCovered {
                guard canLeaveNote() else {
                    // As a separate change, or the search field doesn't notice it.
                    _ = scheduler.schedule(after: .zero) { [weak self] in self?.revertSearch(to: oldValue) }
                    return
                }
                show(nil)
            }
            if isSearching { mailbox.closeLetter() }
            reloadList()
        }
    }

    private func revertSearch(to text: String) {
        isRevertingSearch = true
        searchText = text
        isRevertingSearch = false
    }

    /// Changes when the search field should take the keyboard focus.
    public private(set) var searchFocusRequest = 0

    public private(set) var openNoteID: UUID?
    /// The open note's Markdown, including changes that aren't saved yet.
    public private(set) var text = ""
    /// Changes whenever the editor must start over with a new text and an empty
    /// undo stack: another note is open, or the open one was changed from outside
    /// the editor.
    public private(set) var editorGeneration = 0

    /// Why the open note's latest text isn't saved. Nil when it is, or when
    /// saving hasn't been tried yet.
    public private(set) var saveFailure: String?
    /// Whether the open note was deleted on another Mac. It stays on screen, and comes
    /// back if the user changes it.
    public private(set) var isOpenNoteDeleted = false
    /// True after something was refused because it would have lost text that
    /// can't be saved.
    public var isLeavingBlocked = false
    /// A failure to tell the user about, other than `saveFailure`.
    public var errorMessage: String?

    public private(set) var pendingDeletion: PendingDeletion?
    /// The note or folder whose title is being edited in place.
    public private(set) var renamingID: UUID? {
        didSet {
            guard renamingID == nil, isRefreshDue else { return }
            isRefreshDue = false
            refreshKeepingPlace()
        }
    }
    public var renameText = ""
    /// Whether the last renaming was for the folder that `moveToNewFolder` made.
    /// The user goes back to the notes after it.
    public private(set) var isNamingForMove = false
    /// The pane with the keyboard focus. The view keeps it up to date.
    public var focusedPane: Pane?
    /// Whether the sidebar shows, and its width.
    public let sidebar: SidebarState

    /// The words that the user taught the spelling checker.
    public var learnedWords: Set<String> { store.learnedWords }

    /// The letters in the vault, and which of them this window shows.
    public let mailbox: MailboxModel

    /// The editor that shows the open note.
    @ObservationIgnored public weak var editor: MarkdownEditorController?
    /// The same for all windows.
    var onChange: () -> Void {
        get { store.onChange }
        set { store.onChange = newValue }
    }

    var vault: any VaultProtocol { store.vault }
    private var scheduler: any Scheduler { store.scheduler }
    @ObservationIgnored private var isRevertingSearch = false
    /// The id of the open note before it was deleted and got another one. The editor can still have it.
    @ObservationIgnored private var lostNoteID: UUID?
    /// The open note's body as the editor last loaded or saved it.
    @ObservationIgnored private var savedText = ""
    /// The name before the user began to change it.
    @ObservationIgnored private var nameBeforeRenaming = ""
    /// What the user has been asked about deleting, with the versions they could see.
    @ObservationIgnored private var doomed: [UUID: UInt64] = [:]
    /// Whether a sync changed something while a name was being edited.
    @ObservationIgnored private var isRefreshDue = false
    @ObservationIgnored private var takeInTimer: (any ScheduledAction)?
    /// What other windows have changed and this one doesn't show yet.
    @ObservationIgnored private var news = VaultChanges()
    /// Who changed that, if it can be the open note or a folder and not only what lists say of a note.
    @ObservationIgnored private var newsOrigin: TextOrigin?
    @ObservationIgnored private var newsTimer: (any ScheduledAction)?
    /// Whether the list has to be made again once nothing covers it.
    @ObservationIgnored private var isCoveredListOld = false
    @ObservationIgnored private var pauseTimer: (any ScheduledAction)?
    @ObservationIgnored private var deadlineTimer: (any ScheduledAction)?
    private var tree: VaultTree { store.tree }

    /// The notes of the first window.
    public init(
        vault: any VaultProtocol,
        scheduler: any Scheduler = TaskScheduler(),
        defaults: UserDefaults = .standard
    ) {
        id = UUID()
        isFirst = true
        windowTitle = "Rolltop"
        focusMode = FocusMode(scheduler: scheduler)
        store = NotesStore(vault: vault, scheduler: scheduler, defaults: defaults)
        order = NoteOrder(savedIn: defaults)
        sidebar = SidebarState(defaults: defaults)
        mailbox = MailboxModel(store.letters)
        mailbox.reload()
        refresh()
        join()
    }

    /// The notes of another window, with `list` and the sidebar closed. The caller puts something above
    /// the list, and calls `join`.
    private init(beside other: NotesModel, id: UUID, list: SidebarItem, closesWithLetter: Bool = false) {
        self.id = id
        isFirst = false
        self.closesWithLetter = closesWithLetter
        store = other.store
        let taken = Set(store.windows.map(\.windowTitle))
        windowTitle = (2...).lazy.map { "Rolltop \($0)" }.first { !taken.contains($0) }!
        focusMode = FocusMode(scheduler: store.scheduler)
        order = other.order
        expandedFolders = other.expandedFolders
        sidebar = SidebarState(defaults: store.defaults, isShown: false)
        mailbox = MailboxModel(store.letters)
        folders = store.tree.folders
        (sidebarSelection, sidebarHighlight) = (list, list)
        mailbox.shown = list.mailbox
        // Something covers it, and sorting all notes would hold up the window.
        isCoveredListOld = true
    }

    /// The notes of another window, with `note` open. Behind the note is the list that `other` shows.
    /// Nil if the note is open already, in the window that comes to the front then, or if it can't be
    /// read, and `other` then says why.
    convenience init?(showing note: UUID, beside other: NotesModel, id: UUID = UUID()) {
        if other.store.bringForward(note) { return nil }
        // The user can have found the note from a mailbox.
        self.init(beside: other, id: id, list: other.isMailboxSelected ? .allNotes : other.sidebarSelection)
        do {
            let body = try vault.note(id: note).body
            (openNoteID, text, savedText, listSelection) = (note, body, body, note)
        } catch {
            other.errorMessage = Self.describe(error)
            other.refresh()
            return nil
        }
        join()
    }

    /// The same with a letter of the Inbox or Sent open, and the list that has it behind it. Nil also if
    /// the letter is gone.
    convenience init?(showingLetter letter: UUID, in box: MailboxModel.Box, beside other: NotesModel, id: UUID = UUID()) {
        if other.store.bringForward(letter: letter) { return nil }
        self.init(beside: other, id: id, list: SidebarItem(box))
        // Opening it marks it as read, which the other windows have to hear.
        join()
        mailbox.open(letter)
        if mailbox.openLetter == nil {
            if let message = mailbox.errorMessage { other.mailbox.errorMessage = message }
            store.remove(self)
            return nil
        }
    }

    /// The notes of a window in which the user writes a letter. Behind it is the list that `other` shows.
    convenience init(forLetterBeside other: NotesModel, id: UUID = UUID(), closesWithLetter: Bool = true) {
        self.init(beside: other, id: id, list: other.sidebarSelection, closesWithLetter: closesWithLetter)
        join()
    }

    private func join() {
        store.add(self)
        mailbox.onChange = { [weak self] in self?.onChange() }
        mailbox.onReload = { [weak self] in
            guard let self else { return }
            var changes = $0
            changes.notes = false
            store.tell(changes, except: self)
        }
    }

    // MARK: Other windows

    /// Whether text that the user typed waits for a pause to be saved.
    var isTyping: Bool { pauseTimer != nil }

    /// The first of all windows that are open. It shows what belongs to none of them.
    public var isFirstOnScreen: Bool { (store.windows.first { $0.isOnScreen } ?? store.windows.first) === self }

    /// The view calls this when the window opens, also if it was closed before.
    public func windowDidOpen(_ window: NSWindow) {
        self.window = window
        if !isOnScreen { isOnScreen = true }
    }

    /// The window has the keyboard from now on. Call this before it gets a key or click.
    public func windowDidComeToFront() {
        store.moveToFront(self)
        takeInNews()
    }

    /// Brings the window to the front, also from the Dock or another Space.
    public func bringToFront() {
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        windowDidComeToFront()
    }

    /// Brings the window to the front for its open note. A letter that covers the note leaves, unless it
    /// can't be kept.
    func showOpenNote() {
        bringToFront()
        if let leaveLetter, !leaveLetter() { return }
        editor?.focus()
    }

    /// The first window can open again, and shows its list then. Its note can open elsewhere meanwhile.
    public func windowDidClose() {
        if isOnScreen { isOnScreen = false }
        store.remove(self)
        guard isFirst, openNoteID != nil else { return }
        // The user has been asked about text that can't be saved.
        save()
        focusMode.leave()
        show(nil)
        reloadList()
    }

    /// Saves `note` in the window that has it open, if there is one, before its text is read or
    /// changed elsewhere. Also what an input method hasn't finished there.
    private func saveOpen(_ note: UUID) {
        guard let window = store.window(showing: note) else { return }
        window.editor?.finishComposing()
        window.save()
    }

    /// Another window has changed something, or a sync has. This one shows it soon. Without an
    /// `origin`, it is only what lists say of a note that isn't open here.
    func hear(_ changes: VaultChanges, from origin: TextOrigin?) {
        news.add(changes)
        if let origin, changes.notes { newsOrigin = origin }
        takeInNews(after: .zero)
    }

    private func takeInNews(after delay: Duration) {
        guard newsTimer == nil else { return }
        newsTimer = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            newsTimer = nil
            // A long list takes a moment, which the user would feel while typing in the other window.
            takeInNews(withList: store.front == id || !store.isTyping)
        }
    }

    /// Shows what the other windows have changed. The list can wait.
    private func takeInNews(withList: Bool = true) {
        newsTimer?.cancel()
        newsTimer = nil
        let changes = news, origin = newsOrigin
        (news, newsOrigin) = (VaultChanges(), nil)
        if let origin { takeInOpenNote(from: origin) }
        if changes.drafts { takeInDraft() }
        mailbox.show(changes)
        guard changes.notes else { return }
        if origin != nil, renamingID == nil { showFolders() }
        if isListCovered {
            // Nobody sees it, and making it again takes longer than everything else here.
            isCoveredListOld = true
            if renamingID != nil { isRefreshDue = true }
        } else if withList {
            if renamingID == nil { keepingPlace(reloadList) } else { isRefreshDue = true }
        } else {
            news.notes = true
            takeInNews(after: Self.busyDelay)
        }
    }

    /// After something that covered the list has gone.
    private func uncoverList() {
        guard isCoveredListOld, !isListCovered else { return }
        keepingPlace(showTree)
    }

    public var isSearching: Bool { !searchText.allSatisfy(\.isWhitespace) }

    private var isMailboxSelected: Bool { sidebarSelection.mailbox != nil }

    /// Whether the main pane belongs to the Inbox, Drafts or Sent. An open note is above it.
    public var isMailboxShown: Bool { mailbox.shown != nil && !isSearching }

    /// Whether the main pane shows a letter.
    public var isLetterOpen: Bool { isMailboxShown && !isListCovered && mailbox.openLetter != nil }

    /// Set while the user writes a letter, which covers the main pane. Closes the letter and
    /// keeps what was typed. Returns false, with the letter still there, if that failed.
    public internal(set) var leaveLetter: (() -> Bool)? {
        didSet { uncoverList() }
    }
    /// Set along with it. Shows what a sync has changed in the letter's draft.
    @ObservationIgnored var takeInDraft: () -> Void = {}
    public var isWritingLetter: Bool { leaveLetter != nil }

    func setLetter(_ letter: LetterLink?) {
        takeInDraft = letter?.takeInDraft ?? {}
        leaveLetter = letter?.leave
    }

    /// Whether the window was opened only for a letter that the user writes. Not any more once they
    /// have gone to something else in it.
    private(set) var closesWithLetter = false
    /// Whether the window has nothing left to show, and should close. Not before the user has read what
    /// went wrong.
    public var isDone: Bool { closesWithLetter && !isWritingLetter && errorMessage == nil && mailbox.errorMessage == nil }

    /// Keeps the window after its letter, because it is the only one: without any, the app would quit.
    public func stayOpen() {
        if closesWithLetter { closesWithLetter = false }
    }
    /// Whether the open note is what the main pane shows.
    public var isNoteShown: Bool { openNoteID != nil && !isWritingLetter }
    /// Whether an open note or a new letter is above the list.
    public var isListCovered: Bool { openNoteID != nil || isWritingLetter }

    /// Whether there is any note at all.
    var hasNotes: Bool { tree.hasNotes }

    public var selectedFolder: UUID? {
        if case .folder(let id) = sidebarSelection { return id }
        return nil
    }

    /// The selected folder's name, or an empty string without one.
    public var selectedFolderTitle: String { selectedFolder.flatMap { tree[$0]?.title } ?? "" }

    public func focusSearch() {
        searchFocusRequest += 1
    }

    // MARK: Selection

    /// Shows the notes of a sidebar row, closing the open note. Refused if that
    /// note can't be saved.
    public func selectSidebar(_ item: SidebarItem) {
        guard canLeaveNote() else {
            // The sidebar has already highlighted the row. Undo that as a separate
            // change, or the sidebar doesn't notice it.
            sidebarHighlight = item
            _ = scheduler.schedule(after: .zero) { [weak self] in
                guard let self else { return }
                sidebarHighlight = sidebarSelection
            }
            return
        }
        if openNoteID != nil { show(nil) }
        sidebarSelection = item
        searchText = ""
        reloadList()
    }

    /// Highlights a note in the list without opening it.
    public func selectNote(_ id: UUID) {
        guard openNoteID == nil, notes.contains(where: { $0.id == id }) else { return }
        listSelection = id
    }

    /// Moves the highlight by `offset` rows, stopping at the ends of the list.
    /// Without a highlight it starts at the first row, or the last if going up.
    public func moveSelection(by offset: Int) {
        guard openNoteID == nil, !notes.isEmpty else { return }
        let last = notes.count - 1
        let current = notes.firstIndex { $0.id == listSelection } ?? (offset > 0 ? -1 : last + 1)
        listSelection = notes[min(max(current + offset, 0), last)].id
    }

    /// Opens a note in place of the list, unless a window shows it already. That one comes to the
    /// front then, and this one stays as it is. Refused if the open note can't be saved.
    public func openNote(_ id: UUID) {
        guard !store.bringForward(id), canLeaveNote() else { return }
        show(id)
    }

    /// Opens a letter of the shown mailbox, unless another window shows it.
    public func openLetter(_ id: UUID) {
        if !store.bringForward(letter: id) { mailbox.open(id) }
    }

    /// Saves the open note and returns to the list. Refused if it can't be saved.
    public func closeNote() {
        guard openNoteID != nil, canLeaveNote() else { return }
        show(nil)
        // The note's title and edited date may have changed its place.
        reloadList()
    }

    /// Puts a note in the main pane, or the list if nil. The highlight stays on
    /// the note that was open. The caller has saved it.
    private func show(_ id: UUID?) {
        assert(id == nil || store.window(showing: id!) == nil, "A note is open in one window at most.")
        do {
            let body = try id.map { try vault.note(id: $0).body } ?? ""
            openNoteID = id
            savedText = body
            saveFailure = nil
            isOpenNoteDeleted = false
            cancelTimers()
            replaceText(body)
            if let id { listSelection = id }
        } catch {
            errorMessage = Self.describe(error)
            refresh()
        }
    }

    /// Changes the text from outside the editor.
    private func replaceText(_ newText: String) {
        text = newText
        editorGeneration += 1
    }

    private func refresh() {
        do {
            try store.readTree()
        } catch {
            errorMessage = Self.describe(error)
        }
        showTree()
    }

    /// Shows the folders and notes that have been read, also by another window.
    private func showTree() {
        showFolders()
        reloadList()
    }

    private func showFolders() {
        let new = tree.folders
        if new != folders { folders = new }
        if let folder = selectedFolder, tree[folder] == nil { sidebarSelection = .allNotes }
    }

    private func reloadList() {
        isCoveredListOld = false
        let new = listedNotes()
        // Most syncs change nothing in the list, and then it needn't be drawn again.
        if isListOutdated || new != listed {
            isListOutdated = false
            notes = new
        }
        if let openNoteID {
            // It has the highlight for when the user returns to the list. If it was
            // moved out of the list, another note has.
            if notes.contains(where: { $0.id == openNoteID }) { listSelection = openNoteID }
        } else if !notes.contains(where: { $0.id == listSelection }) {
            listSelection = nil
        }
    }

    /// Refreshes after something was moved or deleted. If that took the
    /// highlighted note off the list, highlights the one that took its place.
    private func refreshKeepingPlace() { keepingPlace(refresh) }

    private func keepingPlace(_ refresh: () -> Void) {
        let highlighted = listSelection
        let position = notes.firstIndex { $0.id == highlighted }
        refresh()
        if let position, !notes.isEmpty, !notes.contains(where: { $0.id == highlighted }) {
            listSelection = notes[min(position, notes.count - 1)].id
        }
    }

    private func listedNotes() -> [Entry] {
        if isSearching { return vault.search(query: searchText).filter { $0.kind == .note } }
        switch sidebarSelection {
        case .allNotes: return order.sorted(tree.allNotes)
        case .recentNotes: return vault.recentNotes(limit: UInt32(Self.recentNotesLimit))
        case .folder(let id): return order.sorted(tree.notes(in: id))
        case .inbox, .drafts, .sent: return []
        }
    }

    // MARK: Sorting

    /// Whether `order` applies to the note list.
    public var isListSortable: Bool {
        if isSearching { return false }
        switch sidebarSelection {
        case .allNotes, .folder: return true
        case .recentNotes, .inbox, .drafts, .sent: return false
        }
    }

    /// Sorts All Notes and every folder by `key`, or reverses their order if
    /// they already are.
    public func sort(by key: NoteOrder.Key) {
        // The list mustn't move under a name that's still being edited.
        commitRenaming()
        order.choose(key)
        order.save(to: store.defaults)
        reloadList()
    }

    // MARK: Editing and autosave

    /// Takes a change from the editor showing `noteID`, which was made for `generation`.
    public func edit(_ noteID: UUID, text newText: String, generation: Int? = nil) {
        // An editor on its way out can still report a change. Its note was saved
        // when the user left it, and this text must not reach another note, or another
        // version of this one.
        guard noteID == openNoteID || noteID == lostNoteID, generation ?? editorGeneration == editorGeneration,
              !newText.isIdentical(to: text)
        else { return }
        text = newText
        onChange()
        pauseTimer?.cancel()
        pauseTimer = scheduler.schedule(after: Self.autosaveDelay) { [weak self] in self?.save() }
        if deadlineTimer == nil {
            deadlineTimer = scheduler.schedule(after: Self.autosaveDeadline) { [weak self] in self?.save() }
        }
    }

    /// Saves the open note now if it has unsaved changes. Returns false if that
    /// failed; the text then stays in the editor and `saveFailure` says why.
    @discardableResult
    public func save() -> Bool {
        cancelTimers()
        guard let openNoteID, !text.isIdentical(to: savedText) else {
            saveFailure = nil
            return true
        }
        do {
            let title = NoteTitle.title(of: text), result: SavedNote
            do {
                result = try vault.saveNote(id: openNoteID, loadedBody: savedText, title: title, body: text)
            } catch VaultError.NotFound {
                // Deleted in another window, before any sync. The vault has nothing left of it.
                let note = try vault.createNote(parentId: nil, title: title, body: text)
                lostNoteID = openNoteID
                self.openNoteID = note.id
                result = SavedNote(note: note, conflictCopy: nil)
            }
            let saved = result.note
            savedText = text
            saveFailure = nil
            isOpenNoteDeleted = false
            onChange()
            if result.conflictCopy != nil || tree[saved.id] == nil {
                // There is another note now: a conflict copy, or this one again, which may have
                // been a draft.
                refreshWhenPossible()
                mailbox.reloadDrafts()
                store.tell(VaultChanges(notes: true), except: self)
                return true
            }
            // The list is sorted again when the user returns to it.
            store.tree.update(saved)
            store.tell(VaultChanges(notes: true), except: self, from: nil)
            // Not through `notes`: the open note hides the list, and drawing it again would
            // hold up the typing.
            if let index = listed.firstIndex(where: { $0.id == openNoteID }) {
                isListOutdated = true
                listed[index].title = saved.title
                listed[index].editedAt = saved.editedAt
            }
            return true
        } catch {
            saveFailure = Self.describe(error)
            return false
        }
    }

    private func canLeaveNote() -> Bool {
        if let leaveLetter, !leaveLetter() { return false }
        stayOpen()
        editor?.finishComposing()
        if save() { return true }
        isLeavingBlocked = true
        return false
    }

    /// Returns to the last saved text.
    public func discardChanges() {
        cancelTimers()
        saveFailure = nil
        isLeavingBlocked = false
        guard let openNoteID, !text.isIdentical(to: savedText) else { return }
        // A sync may have changed the note meanwhile.
        if let note = try? vault.note(id: openNoteID) { savedText = note.body }
        replaceText(savedText)
    }

    /// Saves before the window closes or the app quits. If that fails, asks
    /// `confirmDiscard`, giving the reason. Returns whether to go ahead.
    public func prepareToClose(confirmDiscard: (_ reason: String) -> Bool) -> Bool {
        editor?.finishComposing()
        if save() { return true }
        guard confirmDiscard(saveFailure ?? "") else { return false }
        discardChanges()
        return true
    }

    /// Saves everything in all windows and closes the vault. Their models are of no use after that.
    /// Returns false, with the vault still open, if an open note can't be saved.
    func closeVault() -> Bool {
        let windows = store.windows
        for window in windows {
            window.commitRenaming()
            window.editor?.finishComposing()
        }
        guard windows.allSatisfy({ $0.save() }) else { return false }
        vault.close()
        return true
    }

    private func cancelTimers() {
        pauseTimer?.cancel()
        deadlineTimer?.cancel()
        pauseTimer = nil
        deadlineTimer = nil
    }

    // MARK: Syncing

    /// Shows what a sync has changed in the vault, and reads only those parts of it again. What
    /// the user is doing goes on: typing, naming something, or reading. The cursor and the
    /// highlight stay where they were.
    public func takeInSyncedChanges(_ changes: VaultChanges = .everything) {
        // These two can save what was typed, which changes the lists.
        if changes.notes { takeInOpenNote(from: .anotherMac) }
        if changes.drafts { takeInDraft() }
        if changes.notes {
            refreshWhenPossible()
            store.tell(VaultChanges(notes: true), except: self, from: .anotherMac)
        }
        mailbox.reload(changes)
        if changes.contacts { mailbox.onSync() }
    }

    /// Shows the letters and contacts that `LettersModel` has put into the vault. The user's
    /// other Macs get them by syncing.
    func takeInLetters() {
        mailbox.reload()
        onChange()
    }

    /// The current text of a note, also if it can't be saved.
    func currentText(of id: UUID) throws -> String {
        try store.window(showing: id)?.text ?? vault.note(id: id).body
    }

    /// The user has changed a draft. Another window can show the drafts meanwhile.
    func draftDidChange() {
        mailbox.draftDidChange()
        if store.others(than: self).contains(where: { $0.mailbox.shown == .drafts }) { mailbox.reloadDrafts() }
        onChange()
    }

    /// Reads the folders and notes again, but doesn't show them while a name is being edited, because
    /// its row must not move or go away.
    private func refreshWhenPossible() {
        guard renamingID != nil else { return refreshKeepingPlace() }
        isRefreshDue = true
        // The other windows do show them.
        if !store.others(than: self).isEmpty { try? store.readTree() }
    }

    private func takeInOpenNote(from origin: TextOrigin) {
        takeInTimer?.cancel()
        takeInTimer = nil
        guard let openNoteID else { return }
        let hasUnsavedText = !text.isIdentical(to: savedText)
        let body: String
        do {
            body = try vault.note(id: openNoteID).body
        } catch VaultError.NotFound {
            // Text that was typed brings the note back.
            if hasUnsavedText { save() } else if !isOpenNoteDeleted { isOpenNoteDeleted = true }
            return
        } catch {
            // The next save says what is wrong.
            return
        }
        if isOpenNoteDeleted { isOpenNoteDeleted = false }
        if body.isIdentical(to: savedText) { return }
        if body.isIdentical(to: text) {
            cancelTimers()
            savedText = body
            saveFailure = nil
            return
        }
        if hasUnsavedText {
            // The typed text keeps the note, and the other one becomes a conflict copy.
            save()
            return
        }
        // The editor and this model must change together. Otherwise the next key could
        // change the old text in the editor, and be saved as an edit of the new one.
        switch editor?.replaceText(text, with: body, from: origin) ?? .notShown {
        case .done:
            text = body
        case .notShown:
            replaceText(body)
        case .busy:
            // `savedText` stays, so if the user types now, that's a conflict.
            takeInTimer = scheduler.schedule(after: Self.busyDelay) { [weak self] in self?.takeInOpenNote(from: origin) }
            return
        }
        savedText = body
    }

    /// The title of a note or folder, or nil if there is none with this id.
    public func title(of id: UUID) -> String? { tree[id]?.title }

    /// If the open note is a conflict copy: the note whose text it nearly became. That one
    /// may be deleted by now.
    public var originalOfOpenNote: UUID? { openNoteID.flatMap { tree[$0]?.conflictOf } }

    // MARK: Creating

    /// Creates an empty note in `folder` and opens it for writing.
    public func createNote(in folder: UUID?) {
        guard canLeaveNote() else { return }
        attempt {
            let note = try vault.createNote(parentId: folder, title: "", body: "")
            show(nil)
            if let folder {
                sidebarSelection = .folder(folder)
            } else if sidebarSelection != .recentNotes {
                // Recent Notes lists the new note too, so it can stay.
                sidebarSelection = .allNotes
            }
            searchText = ""
            refresh()
            show(note.id)
        }
    }

    /// Creates a folder in `parent`, selects it and starts editing its name.
    public func createFolder(in parent: UUID?) {
        guard canLeaveNote() else { return }
        attempt {
            let folder = try vault.createFolder(parentId: parent, title: "New Folder")
            refresh()
            reveal(folder.id)
            selectSidebar(.folder(folder.id))
            beginRenaming(folder.id)
        }
    }

    /// Expands the folders around `id`.
    private func reveal(_ id: UUID) {
        expandedFolders.formUnion(tree.ancestors(of: id))
    }

    // MARK: Renaming

    public func beginRenaming(_ id: UUID) {
        // So the title is the one on screen.
        saveOpen(id)
        guard let entry = tree[id] else { return }
        renameText = entry.title
        nameBeforeRenaming = entry.title
        renamingID = id
        isNamingForMove = false
    }

    public func cancelRenaming() {
        renamingID = nil
    }

    /// Applies `renameText`. A blank name changes nothing.
    public func commitRenaming() {
        guard let id = renamingID else { return }
        renamingID = nil
        let name = NoteTitle.singleLine(renameText)
        // The same name isn't a change, also if a sync has brought another one since.
        guard !name.isEmpty, name != nameBeforeRenaming, let entry = tree[id] else { return }
        attempt {
            if entry.kind == .folder {
                if name != entry.title { _ = try vault.renameFolder(id: id, title: name) }
            } else if id == openNoteID {
                guard name != NoteTitle.title(of: text) else { return }
                replaceText(NoteTitle.replacingTitle(of: text, with: name))
                save()
            } else {
                saveOpen(id)
                let body = try vault.note(id: id).body
                guard name != NoteTitle.title(of: body) else { return }
                let renamed = NoteTitle.replacingTitle(of: body, with: name)
                _ = try vault.saveNote(id: id, loadedBody: body, title: NoteTitle.title(of: renamed), body: renamed)
            }
            refresh()
        }
    }

    // MARK: Moving

    public func canMove(_ id: UUID, to folder: UUID?) -> Bool {
        if let folder, tree[folder]?.kind != .folder { return false }
        if draft(id) != nil { return true }
        guard let entry = tree[id], entry.parentId != folder else { return false }
        guard let folder else { return true }
        return folder != id && !tree.ancestors(of: folder).contains(id)
    }

    /// Only drafts that show can be dragged or moved, also from another window.
    private func draft(_ id: UUID) -> DraftEntry? {
        guard store.windows.contains(where: { $0.mailbox.shown == .drafts }) else { return nil }
        return mailbox.drafts.first { $0.id == id }
    }

    /// Moves a note or folder into `folder`, or to the top level if nil. Returns
    /// false if it's already there or a folder would end up inside itself. A draft
    /// becomes a note there.
    @discardableResult
    public func move(_ id: UUID, to folder: UUID?) -> Bool {
        guard canMove(id, to: folder) else { return false }
        // Its row may leave the list, with the name being edited.
        if id == renamingID { commitRenaming() }
        saveOpen(id)
        if draft(id) != nil { return moveDraft(id, to: folder) }
        return attempt {
            _ = try vault.moveEntry(id: id, parentId: folder)
            refreshKeepingPlace()
            if tree[id]?.kind == .folder { reveal(id) }
        }
    }

    private func moveDraft(_ id: UUID, to folder: UUID?) -> Bool {
        attempt {
            var note: Note?
            // Again if a sync changes the text in between.
            while note == nil {
                let body = try vault.draft(id: id).body
                let titled = LetterTitle.textOfNote(from: body)
                note = try vault.moveDraft(id: id, parentId: folder, loadedBody: body, title: NoteTitle.title(of: titled), body: titled)
            }
            mailbox.reloadDrafts()
            refreshWhenPossible()
        }
    }

    /// The note that commands apply to.
    public var noteTarget: UUID? { isWritingLetter ? nil : openNoteID ?? listSelection }

    /// The note or draft that the Move to command applies to.
    public var moveTarget: UUID? {
        if case .draft(let draft) = letterTarget { return draft.id }
        return noteTarget
    }

    /// Where the note `id` can go, and where it is now.
    public func moveDestinations(for id: UUID) -> [MoveDestination] {
        MoveDestination.all(in: folders, current: tree[id]?.parentId, isDraft: tree[id] == nil)
    }

    /// Moves a note into a new folder at the top level and starts editing the
    /// folder's name. The list and the open note stay on screen.
    public func moveToNewFolder(_ id: UUID) {
        commitRenaming()
        attempt {
            let folder = try vault.createFolder(parentId: nil, title: "New Folder")
            refresh()
            if move(id, to: folder.id) {
                beginRenaming(folder.id)
                isNamingForMove = true
            } else {
                // `move` has reported why it failed.
                try? vault.delete(id: folder.id)
                refresh()
                store.tell(VaultChanges(notes: true), except: self)
            }
        }
    }

    // MARK: Deleting

    /// What the Delete command applies to: the selected folder when the sidebar
    /// has the focus, otherwise the open note or the one highlighted in the list.
    public var deletionTarget: UUID? {
        focusedPane == .sidebar ? selectedFolder : noteTarget
    }

    public var isDeletionTargetFolder: Bool { focusedPane == .sidebar }

    /// The letter or draft that commands apply to, if the Inbox, Drafts or Sent is in the main pane.
    public var letterTarget: MailboxModel.Row? {
        isMailboxShown && !isListCovered && focusedPane != .sidebar ? mailbox.target : nil
    }

    /// Asks the user to confirm deleting `id`.
    public func requestDeletion(of id: UUID) {
        saveOpen(id)
        // Another one can be in the folder.
        for other in store.others(than: self) { other.save() }
        guard let entry = tree[id] else { return }
        let contents = tree.contents(of: id)
        let folderCount = contents.count { $0.kind == .folder }
        doomed = Dictionary(uniqueKeysWithValues: (contents + [entry]).map { ($0.id, $0.version) })
        pendingDeletion = PendingDeletion(
            id: id,
            isFolder: entry.kind == .folder,
            title: entry.title,
            noteCount: contents.count - folderCount,
            folderCount: folderCount
        )
    }

    public func cancelDeletion() {
        pendingDeletion = nil
    }

    public func confirmDeletion() {
        guard let deletion = pendingDeletion else { return }
        pendingDeletion = nil
        // What was typed in another window meanwhile is asked about, too.
        for other in store.others(than: self) { other.save() }
        // A sync may have deleted it already, changed it or put more into the folder.
        refreshKeepingPlace()
        guard let entry = tree[deletion.id] else { return }
        let contents = tree.contents(of: deletion.id) + [entry]
        let doomed = Set(contents.map(\.id))
        guard contents.allSatisfy({ self.doomed[$0.id] == $0.version }) else {
            // As a separate change, or the alert that is closing takes it back.
            _ = scheduler.schedule(after: .zero) { [weak self] in self?.requestDeletion(of: deletion.id) }
            return
        }
        let parent = selectedFolder.flatMap { folder in
            // The nearest surviving folder, if the selected one goes.
            ([folder] + tree.ancestors(of: folder)).first { !doomed.contains($0) }
        }
        attempt {
            try vault.delete(id: deletion.id)
            if selectedFolder != nil { sidebarSelection = parent.map(SidebarItem.folder) ?? .allNotes }
            expandedFolders.subtract(doomed)
            if let openNoteID, doomed.contains(openNoteID) { show(nil) }
            refreshKeepingPlace()
        }
    }

    // MARK: Spelling

    /// Teaches the spelling checker a word, or makes it forget it. Words stay on this Mac.
    public func setLearned(_ word: String, _ isLearned: Bool) {
        do {
            try vault.setWordLearned(word: word, isLearned: isLearned)
            if isLearned { store.learnedWords.insert(word) } else { store.learnedWords.remove(word) }
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    // MARK: Errors

    /// Runs `body`, which changes folders or notes, and tells the other windows. Reports an error in
    /// `errorMessage`. Returns whether it succeeded.
    @discardableResult
    private func attempt(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            onChange()
            store.tell(VaultChanges(notes: true), except: self)
            return true
        } catch {
            errorMessage = Self.describe(error)
            return false
        }
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case VaultError.TooLarge(let size, let limit):
            let over = Int64(size - min(size, limit)).formatted(.byteCount(style: .memory))
            let most = Int64(limit).formatted(.byteCount(style: .memory))
            return "This note is \(over) over the limit of \(most). Shorten it to save it."
        case VaultError.Tampered:
            return "The stored copy is damaged or was changed by another program."
        case VaultError.NotFound:
            return "It’s no longer in the vault."
        case VaultError.Closed:
            return "Your notes are closed for a moment, while they move to your account."
        case VaultError.Storage(let message):
            return "The vault file couldn’t be read or written: \(message)."
        default:
            return error.localizedDescription
        }
    }
}
