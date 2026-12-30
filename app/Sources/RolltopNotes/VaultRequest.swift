import RolltopCore
import Synchronization

/// Runs a request to the server that also uses the vault: a sync, or an exchange of letters.
/// Each model has its own, and runs one at a time.
///
/// A request that has to end at once is abandoned. All it can still do is wait for an answer,
/// which may take minutes if the connection is dead: it can't use the vault any more, and
/// nobody hears of its answer.
@MainActor
final class VaultRequest {
    private var running: (session: AccountSession, abandon: () -> Void)?

    /// Whose request is running. Nil if none is.
    var session: AccountSession? { running?.session }

    /// The answer that `work` gives, or nil as soon as this is abandoned. `show` is called with
    /// what `work` has changed in the vault, also if it was abandoned after that.
    func run<Answer: Sendable>(
        for session: AccountSession, show: @escaping @MainActor (VaultChanges) -> Void, _ work: @escaping @MainActor (VaultObserver) async -> Answer
    ) async -> Answer? {
        let observer = VaultObserver(show: show)
        let answer: Answer? = await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Answer?, Never>? = continuation
            func finish(_ answer: Answer?) {
                waiting?.resume(returning: answer)
                waiting = nil
            }
            running = (session, {
                observer.stop()
                finish(nil)
            })
            Task { finish(await work(observer)) }
        }
        running = nil
        observer.takeIn()
        return answer
    }

    func abandon() { running?.abandon() }
}

/// Follows one sync or one exchange of letters, on its thread.
final class VaultObserver: SyncObserver {
    private struct State {
        var shouldStop = false
        /// What isn't shown yet. More can come before the main thread gets to it.
        var changes = VaultChanges()
    }

    private let state = Mutex(State())
    private let show: @MainActor (VaultChanges) -> Void

    init(show: @escaping @MainActor (VaultChanges) -> Void) {
        self.show = show
    }

    func shouldStop() -> Bool { state.withLock(\.shouldStop) }

    func stop() { state.withLock { $0.shouldStop = true } }

    func vaultChanged(changes: VaultChanges) {
        let isFirst = state.withLock { state in
            defer { state.changes.add(changes) }
            return state.changes.isEmpty
        }
        if isFirst { Task { @MainActor in takeIn() } }
    }

    /// Shows the changes that aren't shown yet.
    @MainActor
    func takeIn() {
        let changes = state.withLock { state in
            defer { state.changes = VaultChanges() }
            return state.changes
        }
        if !changes.isEmpty { show(changes) }
    }
}

extension VaultChanges {
    public static let everything = VaultChanges(notes: true, drafts: true, letters: true, contacts: true)

    var isEmpty: Bool { self == VaultChanges() }

    mutating func add(_ other: VaultChanges) {
        notes = notes || other.notes
        drafts = drafts || other.drafts
        letters = letters || other.letters
        contacts = contacts || other.contacts
    }
}
