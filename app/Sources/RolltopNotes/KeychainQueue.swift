import Foundation
import Synchronization

/// Runs everything that uses the Keychain, one after the other and never on the main thread.
/// macOS may ask the user before it answers, which can take any time.
///
/// Writes that belong together go in one `change`. Nothing can then come in between, and quitting
/// waits for all of them.
public final class KeychainQueue: Sendable {
    /// A queue of its own, because waiting would hold up one of the few threads for async
    /// functions. What the Keychain gives back is freed after each piece of work.
    private let queue = DispatchQueue(label: "com.rolltop.app.keychain", qos: .userInitiated, autoreleaseFrequency: .workItem)
    /// The changes that haven't been written.
    private let writes = DispatchGroup()
    /// The changes whose callers haven't gone on. They may be about to begin the next one.
    private let changes = DispatchGroup()

    /// Runs `work`, which has its place in the queue as soon as this is called. It still runs if
    /// the task is cancelled. Quitting doesn't wait for it, because it may be waiting for the user.
    /// It may finish a change that was interrupted, which the next launch would do again.
    func read<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation, _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Does the same as `read` for work that changes something. Quitting waits for it.
    func change<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation, _ work: @escaping @Sendable () -> T
    ) async -> T {
        writes.enter()
        changes.enter()
        defer { changes.leave() }
        return await withCheckedContinuation { continuation in
            queue.async { [writes] in
                let result = work()
                writes.leave()
                continuation.resume(returning: result)
            }
        }
    }

    /// Makes quitting wait for a write that is part of a `read`, once it begins.
    func write<T>(_ work: () throws -> T) rethrows -> T {
        writes.enter()
        changes.enter()
        defer {
            writes.leave()
            changes.leave()
        }
        return try work()
    }

    /// Whether a change has begun and its caller hasn't gone on.
    public var isChanging: Bool { changes.wait(timeout: .now()) == .timedOut }

    /// Whether something of a change isn't written. Unlike `isChanging`, this also becomes false
    /// while the caller can't go on.
    public var isWriting: Bool { writes.wait(timeout: .now()) == .timedOut }

    /// Waits until no change is left, also none that follows right after another.
    public func finish(isolation: isolated (any Actor)? = #isolation) async {
        while isChanging {
            await withCheckedContinuation { continuation in
                changes.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
            }
        }
    }

    /// Holds up this thread until every change that has begun is done. Only for the very end,
    /// when the app has no window left.
    public func finishNow() { writes.wait() }
}

/// A secret that waits for its turn in a `KeychainQueue`, and can be taken back until then.
final class WaitingSecret: Sendable {
    private let secret: Mutex<Data?>

    init(_ secret: Data?) { self.secret = Mutex(secret) }

    var value: Data? { secret.withLock { $0 } }
    func forget() { secret.withLock { $0 = nil } }
}
