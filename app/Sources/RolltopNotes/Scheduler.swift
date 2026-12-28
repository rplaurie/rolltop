import Foundation

/// Runs actions later. Tests replace it to control time.
@MainActor
public protocol Scheduler {
    /// Runs `action` after `delay`, unless the returned action is cancelled first.
    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction
}

@MainActor
public protocol ScheduledAction {
    func cancel()
}

/// Schedules on the main actor.
public struct TaskScheduler: Scheduler {
    private struct Scheduled: ScheduledAction {
        let task: Task<Void, Never>
        func cancel() { task.cancel() }
    }

    public nonisolated init() {}

    public func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction {
        Scheduled(task: Task { @MainActor in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { action() }
        })
    }
}
