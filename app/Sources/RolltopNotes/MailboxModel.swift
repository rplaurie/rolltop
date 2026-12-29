import Foundation
import Observation
import RolltopCore

/// Inbox, Drafts and Sent: their lists and the open letter, which take the main pane like the
/// note list and the open note. Letters can be read and deleted, but never changed.
/// `LetterComposer` opens drafts, and `NotesModel` moves them to the desk.
///
/// This reads the vault. `LettersModel` puts letters into it, and tells this one which
/// letters haven't been sent. Those are at the top of Sent.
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
    }

    /// The mailbox in the main pane. Nil if the notes are there.
    public internal(set) var shown: Box? {
        didSet {
            closeLetter()
            if shown != oldValue { selection = nil }
        }
    }
    private var inbox: [LetterEntry] = []
    private var sent: [LetterEntry] = []
    /// The last edited first.
    public private(set) var drafts: [DraftEntry] = []
    /// Oldest first.
    var waiting: [WaitingLetter] = [] {
        didSet { if waiting != oldValue { keepPlace(from: rows(waiting: oldValue)) } }
    }
    /// How many letters in the Inbox haven't been read.
    public private(set) var unreadCount = 0
    /// Everyone the user has written to or got a letter from, by name.
    public private(set) var contacts: [Contact] = []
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
    /// Called after a sync may have changed letters or contacts.
    @ObservationIgnored var onSync: () -> Void = {}
    /// These two reach the letters that haven't been sent.
    @ObservationIgnored var readWaiting: (UUID) throws -> String = { _ in throw LettersError.NotFound }
    @ObservationIgnored var discardWaiting: (UUID) throws -> Void = { _ in throw LettersError.NotFound }

    @ObservationIgnored private let vault: any VaultProtocol

    init(vault: any VaultProtocol) {
        self.vault = vault
        reload()
    }

    /// The rows of the shown list, newest first.
    public var rows: [Row] { rows(waiting: waiting) }

    private func rows(waiting: [WaitingLetter]) -> [Row] {
        switch shown {
        case .inbox: inbox.map(Row.letter)
        case .drafts: drafts.map(Row.draft)
        case .sent: waiting.reversed().map(Row.waiting) + sent.map(Row.letter)
        case nil: []
        }
    }

    /// Reads the drafts again, after the user has changed one.
    func reloadDrafts() {
        let old = rows
        do {
            let new = try vault.drafts()
            if new != drafts { drafts = new }
        } catch VaultError.Closed {
        } catch {
            errorMessage = NotesModel.describe(error)
        }
        keepPlace(from: old)
    }

    func title(ofDraft id: UUID) -> String? { drafts.first { $0.id == id }?.title }

    func hasLetter(_ id: UUID) -> Bool { inbox.contains { $0.id == id } || sent.contains { $0.id == id } }

    /// Reads the letters, drafts and contacts again. An open letter that was deleted on another Mac
    /// closes.
    func reload() {
        let old = rows
        do {
            inbox = try vault.letters(mailbox: .inbox)
            sent = try vault.letters(mailbox: .sent)
            drafts = try vault.drafts()
            contacts = try vault.contacts()
            unreadCount = Int(try vault.unreadLetters())
        } catch VaultError.Closed {
            // The notes are moving to another key, and a new model comes after that.
        } catch {
            errorMessage = NotesModel.describe(error)
        }
        keepPlace(from: old)
    }

    /// Follows a change of the rows. If the highlighted one is gone, highlights the one that
    /// took its place.
    private func keepPlace(from old: [Row]) {
        let rows = rows
        if let open = openLetter {
            if let row = rows.first(where: { $0.id == open.row.id }) {
                if row != open.row { openLetter?.row = row }
            } else {
                openLetter = nil
            }
        }
        guard let selection, !rows.contains(where: { $0.id == selection }) else { return }
        let position = old.firstIndex { $0.id == selection } ?? 0
        self.selection = rows.isEmpty ? nil : rows[min(position, rows.count - 1)].id
    }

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
        if openLetter == nil, rows.contains(where: { $0.id == id }) { selection = id }
    }

    /// Opens a letter of the shown list. That marks it as read. A draft is only highlighted.
    public func open(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        do {
            switch row {
            case .letter:
                openLetter = OpenLetter(row: row, body: try vault.letter(id: id).body)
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
        openLetter?.row ?? rows.first { $0.id == selection }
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
