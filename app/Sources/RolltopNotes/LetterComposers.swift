import Foundation
import Observation
import RolltopCore

/// The letters that the user is writing, one in each window at most.
///
/// A draft is open in one window at most, like a note. The same goes for the answer to a letter, and
/// for a letter that came back. `start` and `startInNewWindow` see to that.
@MainActor
public final class LetterComposers {
    /// The first window's. Its letter stays while the notes close and open again.
    public let first: LetterComposer
    private var others: [NotesModel.ID: LetterComposer] = [:]
    private let memory = LetterMemory()
    public let app: AppModel
    private let letters: LettersModel
    private let scheduler: any Scheduler

    public init(app: AppModel, letters: LettersModel, scheduler: any Scheduler = TaskScheduler()) {
        self.app = app
        self.letters = letters
        self.scheduler = scheduler
        first = LetterComposer(app: app, letters: letters, scheduler: scheduler, window: nil, memory: memory)
    }

    public var all: [LetterComposer] { [first] + others.values }

    /// What writes the letter of `window`.
    public func composer(in window: NotesModel) -> LetterComposer {
        if window.isFirst { return first }
        if let composer = others[window.id] { return composer }
        let composer = LetterComposer(app: app, letters: letters, scheduler: scheduler, window: window.id, memory: memory)
        others[window.id] = composer
        return composer
    }

    /// Starts a letter in `window`. If another window has it already, that comes to the front instead,
    /// and this returns false.
    @discardableResult
    public func start(_ source: LetterComposer.Source, in window: NotesModel) -> Bool {
        let composer = composer(in: window)
        if let other = all.first(where: { $0 !== composer && $0.isWriting(source) }), bringForward(other) { return false }
        // This would stop a letter that is just being sent.
        if !composer.isSending { composer.start(source) }
        return true
    }

    /// Makes the notes for another window, which has only this letter and closes with it. Returns the
    /// window's id. Nil if a window has the letter already, which comes to the front, or if the letter can't
    /// be read, which `window` then says.
    public func startInNewWindow(_ source: LetterComposer.Source, from window: NotesModel) -> NotesModel.ID? {
        if let other = all.first(where: { $0.isWriting(source) }), bringForward(other) { return nil }
        guard let new = app.addWindow(forLetterFrom: window) else { return nil }
        let composer = composer(in: new)
        composer.start(source)
        if composer.source != nil { return new.id }
        if let message = new.errorMessage { window.errorMessage = message }
        app.windowDidClose(new)
        return nil
    }

    private func bringForward(_ composer: LetterComposer) -> Bool {
        guard let window = composer.notes else { return false }
        window.bringToFront()
        composer.editor?.focus()
        return true
    }

    /// Saves the letters of all windows. Returns one that can't be saved.
    @discardableResult
    public func save() -> LetterComposer? {
        // All of them, also after one that failed.
        all.filter { !$0.save() }.first
    }

    /// Closes all letters. Call `save` before this.
    public func stop() { all.forEach { $0.stop() } }

    /// A closed window has no letter, so that its draft can be opened elsewhere. The user has been asked
    /// about text that can't be saved.
    func windowDidClose(_ window: NotesModel) {
        let composer = window.isFirst ? first : others[window.id]
        composer?.stop { _ in true }
        others[window.id] = nil
    }

    /// Forgets everyone that a letter was for, also in the letters that are open now. They are
    /// nobody else's business who uses this Mac with another account, or finds it locked. A
    /// letter that hasn't been sent yet stays: another account must not send it.
    func forgetAddressees() {
        (memory.addressees, memory.sentAddressees) = ([:], [:])
        all.forEach { $0.forgetAddressee() }
    }

    /// Forgets whom the letters were for that have left the outbox.
    func outboxDidRefresh() {
        guard !memory.sentAddressees.isEmpty else { return }
        memory.sentAddressees = memory.sentAddressees.filter {
            switch letters.delivery(of: $0.key) {
            case .waiting, .unknown: true
            case .sent, .discarded: false
            }
        }
    }
}

/// What the letters of all windows share: whom they were for, until the notes are locked, the user signs
/// out or the app quits. It is only in memory.
@MainActor
@Observable
final class LetterMemory {
    struct Addressee {
        let recipient: LetterComposer.Recipient
        let name: String
        let address: String
    }

    /// By the draft or note that has the letter's text.
    @ObservationIgnored var addressees: [UUID: Addressee] = [:]
    /// By the letter in the outbox. Only for as long as it is there.
    @ObservationIgnored var sentAddressees: [UUID: Addressee] = [:]
    var sentCount = 0
}

/// How a window reaches the letter that the user is writing in it.
struct LetterLink {
    /// See `NotesModel.leaveLetter` and `NotesModel.takeInDraft`.
    let leave: () -> Bool
    let takeInDraft: () -> Void
}
