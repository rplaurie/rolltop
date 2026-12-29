import Foundation

/// When a model tries again by itself after an error. Each model has its own.
@MainActor
final class RetryTimer {
    /// How long to wait after the first error, in seconds. This doubles with each one that follows.
    static let firstDelay = 5.0
    static let longestDelay = 300.0

    /// Ends with the timer, also if that is cancelled.
    let rateLimit: RateLimit
    private var timer: (any ScheduledAction)?
    private var failures = 0
    private let scheduler: any Scheduler
    private let jitter: ClosedRange<Double>

    init(scheduler: any Scheduler, jitter: ClosedRange<Double>) {
        rateLimit = RateLimit(scheduler: scheduler)
        self.scheduler = scheduler
        self.jitter = jitter
    }

    /// Counts a failure, and says how many seconds to wait after it.
    func delayAfterFailure() -> Double {
        defer { failures += 1 }
        return min(Self.firstDelay * pow(2, Double(failures)), Self.longestDelay)
    }

    /// Call this after a success.
    func startOver() { failures = 0 }

    /// Spreads out the tries of many Macs after the server had a problem.
    func spread(_ seconds: Double) -> Double { seconds * Double.random(in: jitter) }

    func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = scheduler.schedule(after: .seconds(seconds)) { [weak self] in
            self?.cancel()
            action()
        }
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        rateLimit.end()
    }
}
