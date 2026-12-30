import Dispatch

/// A test waited in vain. Swift Testing shows an error that ends a test at the start of that
/// test, so this says itself where it was.
struct TimedOut: Error, CustomStringConvertible {
    let place: String
    let looks: Int
    let time: Duration

    var description: String { "Timed out at \(place), after \(looks) looks in \(time)" }
}

/// Waits until `condition` is true.
///
/// This counts how often it has looked, not the time. Hundreds of tests take turns on the main
/// thread, so on a busy Mac what a test waits for takes longer, but each look does too. If
/// nothing else runs, it gives up after half a minute.
///
/// It doesn't use `Task.sleep`, which needs one of Swift's few threads. Some stand-ins hold up
/// theirs until a test goes on, and on a Mac with few processors those could be all there are.
@MainActor
func wait(until condition: () -> Bool, file: String = #fileID, line: Int = #line) async throws {
    let start = ContinuousClock.now, looks = 6000
    for _ in 0..<looks {
        if condition() { return }
        try Task.checkCancellation()
        await withCheckedContinuation { next in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) { next.resume() }
        }
    }
    throw TimedOut(place: "\(file):\(line)", looks: looks, time: .now - start)
}
