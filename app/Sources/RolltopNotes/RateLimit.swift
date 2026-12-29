/// A wait that the server has asked for, and what may try again before it is over.
///
/// A short one is kept. A long one can be a mistake of the server's, or be about a network
/// that the Mac has left, so the user and the Mac can cut it short. They can do that only now
/// and then, however often they ask.
@MainActor
final class RateLimit {
    enum Trigger {
        /// The Mac has woken up or is online again, for example.
        case mac
        case user
    }

    /// In seconds. Everything keeps a wait that isn't longer than this.
    static let longestKept = SyncModel.longestRetryDelay
    /// The shortest time between two early tries.
    static let macPause: Duration = .seconds(longestKept)
    static let userPause: Duration = .seconds(5)

    private(set) var isActive = false
    private var isLong = false
    /// These go on after the wait, because the server's next answer may begin another.
    private var pauses: [Trigger: any ScheduledAction] = [:]
    private let scheduler: any Scheduler

    init(scheduler: any Scheduler) {
        self.scheduler = scheduler
    }

    func begin(seconds: UInt32) {
        isActive = true
        isLong = Double(seconds) > Self.longestKept
    }

    func end() { isActive = false }

    /// Whether this may try now. Nil is for anything that has to wait until the end.
    func allows(_ trigger: Trigger?) -> Bool {
        guard isActive else { return true }
        guard isLong, let trigger else { return false }
        return pauses[trigger] == nil
    }

    /// Call this before a try that `allows` has let through.
    func willTry(_ trigger: Trigger?) {
        guard isActive, let trigger else { return }
        pause(.mac, for: Self.macPause)
        if trigger == .user { pause(.user, for: Self.userPause) }
    }

    private func pause(_ trigger: Trigger, for time: Duration) {
        pauses[trigger]?.cancel()
        pauses[trigger] = scheduler.schedule(after: time) { [weak self] in self?.pauses[trigger] = nil }
    }
}
