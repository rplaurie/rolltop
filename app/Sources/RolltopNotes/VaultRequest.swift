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

    /// The answer that `work` gives, or nil as soon as this is abandoned. `show` is called for
    /// what `work` has changed in the vault, also if it was abandoned after that.
    func run<Answer: Sendable>(
        for session: AccountSession, show: @escaping @MainActor () -> Void, _ work: @escaping @MainActor (VaultObserver) async -> Answer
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
        var hasChanges = false
    }

    private let state = Mutex(State())
    private let show: @MainActor () -> Void

    init(show: @escaping @MainActor () -> Void) {
        self.show = show
    }

    func shouldStop() -> Bool { state.withLock(\.shouldStop) }

    func stop() { state.withLock { $0.shouldStop = true } }

    func vaultChanged() {
        let isKnown = state.withLock { state in
            defer { state.hasChanges = true }
            return state.hasChanges
        }
        if !isKnown { Task { @MainActor in takeIn() } }
    }

    /// Shows the changes that aren't shown yet.
    @MainActor
    func takeIn() {
        let hasChanges = state.withLock { state in
            defer { state.hasChanges = false }
            return state.hasChanges
        }
        if hasChanges { show() }
    }
}
