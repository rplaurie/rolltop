import Foundation

/// How long a processor worked on `work`, for tests that nothing takes too long.
///
/// Unlike the time on the clock, it doesn't count how long the thread waited for a processor
/// while other programs were busy. It doesn't count work that `work` leaves to other threads
/// either. What the user feels is the time on the clock, which the performance tests measure.
func processorTime(of work: () -> Void) -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    work()
    return .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start))
}
