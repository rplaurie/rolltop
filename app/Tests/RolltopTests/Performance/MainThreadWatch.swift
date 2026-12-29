import Foundation

/// Measures how long the main thread is busy without a break. Nothing on screen moves and
/// no key or click gets an answer during that time, so the longest stretch is what a person
/// feels.
@MainActor
final class MainThreadWatch {
    private var observer: CFRunLoopObserver?
    private var busySince: ContinuousClock.Instant?
    private var longest: Duration = .zero

    init() {
        let activities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeWaiting, .exit]
        // The last of all observers, so that SwiftUI's and Core Animation's work, which
        // other observers do before the run loop sleeps, counts too.
        observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { [weak self] _, activity in
            MainActor.assumeIsolated {
                if activity == .entry || activity == .afterWaiting { self?.begin() } else { self?.end() }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }

    private func begin() { busySince = .now }

    private func end() {
        if let busySince { longest = max(longest, .now - busySince) }
        busySince = nil
    }

    /// The longest stretch while `action` runs and in the `time` after it, in which the window
    /// shows the result.
    func longestStretch(for time: Duration = .milliseconds(60), of action: () throws -> Void) async throws -> Duration {
        // Lets what came before finish.
        try await Task.sleep(for: .milliseconds(20))
        longest = .zero
        busySince = .now
        try action()
        try await Task.sleep(for: time)
        return longest
    }
}
