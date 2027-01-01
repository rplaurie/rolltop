import Foundation
import Observation
import RolltopCore
import RolltopEditor

/// What all windows share: the vault, its folders and notes, its letters, and which window is in
/// front. Each window's `NotesModel` has the rest, also the text of its open note.
///
/// When one window changes something, the others hear of it here. They show it in a later turn of
/// the run loop, each in its own, so that they never hold up the window that the user is in.
@MainActor
@Observable
final class NotesStore {
    @ObservationIgnored let vault: any VaultProtocol
    @ObservationIgnored let scheduler: any Scheduler
    @ObservationIgnored let defaults: UserDefaults
    var tree = VaultTree()
    /// The words that the user taught the spelling checker.
    var learnedWords: Set<String>
    let letters: VaultLetters
    /// The window that the user was in last.
    private(set) var front: NotesModel.ID?
    /// Called while the user types and after every change to the vault, except those that a sync
    /// made.
    @ObservationIgnored var onChange: () -> Void = {}

    private struct Member { weak var model: NotesModel? }
    @ObservationIgnored private var members: [Member] = []

    init(vault: any VaultProtocol, scheduler: any Scheduler, defaults: UserDefaults) {
        self.vault = vault
        self.scheduler = scheduler
        self.defaults = defaults
        letters = VaultLetters(vault: vault)
        // Not worth a message: without them, more words are marked.
        learnedWords = Set((try? vault.learnedWords()) ?? [])
    }

    /// Every window's notes, the first window's first.
    var windows: [NotesModel] { members.compactMap(\.model) }

    func others(than model: NotesModel) -> [NotesModel] { windows.filter { $0 !== model } }

    func add(_ model: NotesModel) {
        members.removeAll { $0.model == nil }
        members.append(Member(model: model))
    }

    /// The window that has `note` open.
    func window(showing note: UUID) -> NotesModel? { windows.first { $0.openNoteID == note } }

    /// Every way to open a note asks this first, so that it is open in one window at most. If one has
    /// it, that comes to the front and this returns true.
    func bringForward(_ note: UUID) -> Bool {
        guard let window = window(showing: note) else { return false }
        window.showOpenNote()
        return true
    }

    /// The same for a letter that can be read in another window. It can be in two at once, when a
    /// letter that the user writes covers it in one of them: they may want to look at it meanwhile.
    func bringForward(letter: UUID) -> Bool {
        let window = windows.first { $0.isOnScreen && $0.isLetterOpen && $0.mailbox.openLetter?.row.id == letter }
        window?.bringToFront()
        return window != nil
    }

    /// Forgets a window that closes. The first one stays, because it can open again.
    func remove(_ model: NotesModel) {
        members.removeAll { $0.model == nil || $0.model === model && !model.isFirst }
        if front == model.id { front = windows.first { $0.isOnScreen }?.id }
    }

    func moveToFront(_ model: NotesModel) {
        if front != model.id { front = model.id }
    }

    /// Whether text that the user typed in some window waits for a pause to be saved.
    var isTyping: Bool { windows.contains(where: \.isTyping) }

    func readTree() throws { tree = try VaultTree(reading: vault) }

    /// Tells the other windows what has changed. See `NotesModel.hear` for `origin`.
    func tell(_ changes: VaultChanges, except model: NotesModel, from origin: TextOrigin? = .anotherWindow) {
        for other in others(than: model) { other.hear(changes, from: origin) }
    }
}
