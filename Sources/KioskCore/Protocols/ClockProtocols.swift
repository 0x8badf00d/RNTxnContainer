import Foundation

public protocol BootIdentityProvider: Sendable {
    /// Stable identifier for the current OS boot session
    /// (Darwin: `kern.bootsessionuuid`; Linux: `/proc/sys/kernel/random/boot_id`).
    var bootSessionId: String { get }
}

public protocol MonotonicClock: BootIdentityProvider, Sendable {
    /// Monotonic milliseconds since boot (never shifts on wall-clock / NTP changes).
    /// On iOS, backed by `ProcessInfo.processInfo.systemUptime`.
    var nowMonotonicMs: Int64 { get }

    /// Sleep-inclusive monotonic milliseconds since boot (advances even while device sleeps;
    /// Darwin: `CLOCK_MONOTONIC_RAW` / `mach_continuous_time()`; Linux: `CLOCK_BOOTTIME`).
    /// Used for sleep-spanning security boundaries (15m offline fail-closed, token TTL, drain cap).
    var nowContinuousMonotonicMs: Int64 { get }

    /// Suspends the current task for `milliseconds` on the monotonic clock.
    /// If `milliseconds <= 0`, checks cancellation and returns immediately.
    func sleep(milliseconds: Int64) async throws

    /// Suspends the current task until `nowMonotonicMs >= deadlineMs`.
    /// If `deadlineMs <= nowMonotonicMs`, checks cancellation and returns immediately.
    ///
    /// Prefer this over computing `deadline - nowMonotonicMs` followed by `sleep(milliseconds:)`
    /// when scheduling anchored timers from unstructured tasks, avoiding TOCTOU overshoot if
    /// the clock advances between reading `nowMonotonicMs` and registering the sleeper.
    func sleep(untilMonotonicMs deadlineMs: Int64) async throws
}

public extension MonotonicClock {
    var nowContinuousMonotonicMs: Int64 { nowMonotonicMs }

    func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
        let remaining = deadlineMs - nowMonotonicMs
        if remaining > 0 {
            try await sleep(milliseconds: remaining)
        } else {
            try Task.checkCancellation()
        }
    }
}
