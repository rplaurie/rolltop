import Foundation
import Observation
import RolltopCore

/// Inbox, Drafts and Sent: their lists and the open letter, which take the main pane like the
/// note list and the open note. Letters can be read and deleted, but never changed.
/// `LetterComposer` opens drafts, and `NotesModel` moves them to the desk.
///
/// `VaultLetters` reads the vault, for all windows. `LettersModel` puts letters into it, and has the
/// ones that haven't been sent. Those are at the top of Sent. Only this one has the rows of its
/// window, and makes them once for each change.
@MainActor
@Observable
public final class MailboxModel {
    public enum Box: Hashable, Sendable {
        case inbox, drafts, sent
    }

    /// A row of a list.
    public enum Row: Identifiable, Equatable, Sendable {
        case letter(LetterEntry)
        case draft(DraftEntry)
        /// Not sent yet.
        case waiting(WaitingLetter)

        public var id: UUID {
            switch self {
            case .letter(let letter): letter.id
            case .draft(let draft): draft.id
            case .waiting(let letter): letter.id
            }
        }

        public var title: String {
            switch self {
            case .letter(let letter): letter.title
            case .draft(let draft): draft.title
            case .waiting(let letter): letter.title
            }
        }

        /// How the text starts, without marks. Empty if there is a title.
        public var preview: String {
            switch self {
            case .letter(let letter): letter.preview
            case .draft(let draft): draft.preview
            case .waiting(let letter): letter.preview
            }
        }

        /// The title, or else what tells the letter from others.
        public var shownTitle: String {
            if !title.isEmpty { return title }
            return preview.isEmpty ? "Letter without a title" : preview
        }

        /// The other person's name. Can be empty. Nil for a draft that isn't a reply.
        public var name: String? {
            switch self {
            case .letter(let letter): letter.name
            case .draft(let draft): draft.answers?.name
            case .waiting(let letter): letter.recipientName
            }
        }

        public var isUnread: Bool {
            if case .letter(let letter) = self { return !letter.isRead }
            return false
        }

        /// Whether the user had neither got a letter from them nor sent them one before.
        public var isFirstFromSender: Bool {
            if case .letter(let letter) = self { return letter.isFirstFromSender }
            return false
        }

        /// Whether it can be deleted, or taken back if it hasn't been sent.
        public var canDelete: Bool {
            if case .waiting(let letter) = self { return !letter.mayBeSent }
            return true
        }
    }

    public struct OpenLetter: Equatable, Sendable {
        public fileprivate(set) var row: Row
        /// Markdown.
        public let body: String
        /// That of whoever wrote a letter in the Inbox. Nil if it isn't known.
        public fileprivate(set) var writersAddress: String?
    }

    /// The mailbox in the main pane. Nil if the notes are there.
    public internal(set) var shown: Box? {
        didSet {
            closeLetter()
            guard shown != oldValue else { return }
            selection = nil
            // This shows them, too.
            if shown == .drafts, shared.areDraftsOutdated { reloadDrafts() } else { showRows() }
        }
    }
    /// The rows of the shown list, newest first.
    public private(set) var rows: [Row] {
        get {
            _ = listChanges
            return listed
        }
        set {
            listed = newValue
            listChanges += 1
        }
    }
    /// Goes up with each change of `rows`, so that views don't compare thousands of them.
    public private(set) var listChanges = 0
    @ObservationIgnored private var listed: [Row] = []
    /// The last edited first.
    public var drafts: [DraftEntry] { shared.drafts }
    /// How many letters in the Inbox haven't been read.
    public var unreadCount: Int { shared.unreadCount }
    /// Everyone the user has written to or got a letter from, by name.
    public var contacts: [Contact] { shared.contacts }
    /// The highlighted row. While a letter is open, that one's.
    public private(set) var selection: UUID?
    public private(set) var openLetter: OpenLetter?
    /// What the user has been asked about deleting.
    public private(set) var pendingDeletion: Row?
    /// The text of the draft that the user has been asked about.
    @ObservationIgnored private var doomedText: String?
    public var errorMessage: String?

    /// Called after the user changed something that other Macs should know.
    @ObservationIgnored var onChange: () -> Void = {}
    /// Called after a sync may have changed contacts, and with them the keys that the user trusts.
    /// This one and the next three are the same for all windows.
    var onSync: () -> Void {
        get { shared.onSync }
        set { shared.onSync = newValue }
    }
    /// The letters that haven't been sent, oldest first. Call `reloadWaiting` when they change.
    var waiting: () -> [WaitingLetter] {
        get { shared.waiting }
        set { shared.waiting = newValue }
    }
    /// These two reach them.
    var readWaiting: (UUID) throws -> String {
        get { shared.readWaiting }
        set { shared.readWaiting = newValue }
    }
    var discardWaiting: (UUID) throws -> Void {
        get { shared.discardWaiting }
        set { shared.discardWaiting = newValue }
    }
    /// Called after this has read something again, for the other windows.
    @ObservationIgnored var onReload: (VaultChanges) -> Void = { _ in }

    @ObservationIgnored private let shared: VaultLetters
    private var vault: any VaultProtocol { shared.vault }

    /// Reads nothing. The caller does, for the first window.
    init(_ shared: VaultLetters) { self.shared = shared }

    /// Reads the drafts again, after the user has changed one.
    func reloadDrafts() { reload(VaultChanges(drafts: true)) }

    /// The user has changed a draft in the letter that covers this list. It is read again once a list of
    /// drafts shows.
    func draftDidChange() { shared.areDraftsOutdated = true }

    /// Shows what has changed in the letters that haven't been sent.
    func reloadWaiting() {
        if shown == .sent { showRows() }
        onReload(VaultChanges(letters: true))
    }

    func title(ofDraft id: UUID) -> String? { drafts.first { $0.id == id }?.title }

    func hasLetter(_ id: UUID) -> Bool { shared.inbox.contains { $0.id == id } || shared.sent.contains { $0.id == id } }

    /// Reads again what has changed of the letters, drafts and contacts, and shows it.
    func reload(_ changes: VaultChanges = .everything) {
        guard changes.letters || changes.drafts || changes.contacts else { return }
        do {
            try shared.read(changes)
        } catch VaultError.Closed {
            // The notes are moving to another key, and a new model comes after that.
        } catch {
            errorMessage = NotesModel.describe(error)
        }
        show(changes)
        onReload(changes)
    }

    /// Shows what has been read again, also by another window. An open letter that was deleted
    /// there or on another Mac closes.
    func show(_ changes: VaultChanges) {
        guard changes.letters || changes.drafts || changes.contacts else { return }
        showRows()
        if changes.letters || changes.contacts, let open = openLetter {
            let address = writersAddress(of: open.row)
            if address != open.writersAddress { openLetter?.writersAddress = address }
        }
    }

    private func writersAddress(of row: Row) -> String? {
        guard case .letter(let letter) = row, letter.mailbox == .inbox else { return nil }
        return try? vault.writerAddress(letter: letter.id)
    }

    /// Makes the rows again. If the highlighted one is gone, highlights the one that took its place.
    private func showRows() {
        let old = listed
        let new = switch shown {
        case .inbox: shared.inbox.map(Row.letter)
        case .drafts: shared.drafts.map(Row.draft)
        case .sent: waiting().reversed().map(Row.waiting) + shared.sent.map(Row.letter)
        case nil: [Row]()
        }
        guard new != old else { return }
        rows = new
        if let open = openLetter {
            if let row = row(open.row.id) {
                if row != open.row { openLetter?.row = row }
            } else {
                openLetter = nil
            }
        }
        guard let selection, row(selection) == nil, let position = old.firstIndex(where: { $0.id == selection }) else { return }
        self.selection = sentCopy(of: old[position])?.id ?? (new.isEmpty ? nil : new[min(position, new.count - 1)].id)
    }

    /// A letter that was waiting gets another id when it is sent.
    private func sentCopy(of row: Row) -> LetterEntry? {
        guard shown == .sent, case .waiting(let letter) = row else { return nil }
        return shared.sent.first { $0.title == letter.title && $0.preview == letter.preview && $0.date >= letter.writtenAt }
    }

    /// A row of the shown list.
    public func row(_ id: UUID) -> Row? { rows.first { $0.id == id } }

    // MARK: Reading

    /// Moves the highlight by `offset` rows, stopping at the ends of the list.
    public func moveSelection(by offset: Int) {
        let rows = rows
        guard openLetter == nil, !rows.isEmpty else { return }
        let last = rows.count - 1
        let current = rows.firstIndex { $0.id == selection } ?? (offset > 0 ? -1 : last + 1)
        selection = rows[min(max(current + offset, 0), last)].id
    }

    /// Highlights a row without opening it.
    public func select(_ id: UUID) {
        if openLetter == nil, row(id) != nil { selection = id }
    }

    /// Opens a letter of the shown list. That marks it as read. A draft is only highlighted.
    public func open(_ id: UUID) {
        guard let row = row(id) else { return }
        do {
            switch row {
            case .letter:
                openLetter = OpenLetter(row: row, body: try vault.letter(id: id).body, writersAddress: writersAddress(of: row))
            case .waiting:
                openLetter = OpenLetter(row: row, body: try readWaiting(id))
            case .draft: break
            }
            selection = id
        } catch {
            errorMessage = Self.describe(error)
            reload()
            return
        }
        // If this fails, the letter only stays marked.
        if row.isUnread, (try? vault.markLetterRead(id: id)) != nil {
            reload()
            onChange()
        }
    }

    public func closeLetter() {
        if openLetter != nil { openLetter = nil }
    }

    // MARK: Deleting

    /// The row that the Delete command applies to.
    public var target: Row? {
        openLetter?.row ?? selection.flatMap(row)
    }

    /// Asks the user to confirm deleting a letter, or taking back one that hasn't been sent.
    public func requestDeletion(of row: Row) {
        guard row.canDelete else { return }
        if case .draft = row { doomedText = try? vault.draft(id: row.id).body }
        pendingDeletion = row
    }

    public func cancelDeletion() { pendingDeletion = nil }

    public func confirmDeletion() {
        guard let row = pendingDeletion else { return }
        pendingDeletion = nil
        do {
            switch row {
            case .letter:
                try vault.deleteLetter(id: row.id)
                reload()
                onChange()
            case .draft:
                let isGone = try vault.deleteDraft(id: row.id, knownBody: doomedText)
                reload()
                if isGone {
                    onChange()
                } else {
                    errorMessage = "Another Mac has just changed this draft. Look at it before you delete it."
                }
            case .waiting:
                try discardWaiting(row.id)
            }
        } catch VaultError.NotFound {
            // Another Mac was faster.
            reload()
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LettersError)?.message ?? NotesModel.describe(error)
    }
}
