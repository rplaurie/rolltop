import Foundation
@testable import RolltopNotes

/// A scheduler whose time moves only when a test says so.
@MainActor
final class ManualScheduler: Scheduler {
    private final class Scheduled: ScheduledAction {
        let due: Duration
        var action: (@MainActor () -> Void)?

        init(due: Duration, action: @escaping @MainActor () -> Void) {
            self.due = due
            self.action = action
        }

        func cancel() { action = nil }
    }

    private(set) var now: Duration = .zero
    private var scheduled: [Scheduled] = []

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction {
        let item = Scheduled(due: now + delay, action: action)
        scheduled.append(item)
        return item
    }

    func advance(by duration: Duration) {
        now += duration
        let due = scheduled.filter { $0.due <= now }.sorted { $0.due < $1.due }
        scheduled.removeAll { $0.due <= now }
        for item in due { item.action?() }
    }
}
