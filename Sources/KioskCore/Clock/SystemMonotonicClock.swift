import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Production monotonic clock backed by OS kernel uptime and sleep-inclusive continuous monotonic clocks.
/// Never queries wall-clock time, making all idle, drain, hold-watchdog, poll, token-TTL,
/// and offline fail-closed timers immune to NTP or manual clock adjustments.
public struct SystemMonotonicClock: MonotonicClock, Sendable {
    /// Selects which monotonic source backs `nowMonotonicMs`.
    public enum ClockMode: String, Sendable, Equatable, CaseIterable {
        /// Uses `ProcessInfo.processInfo.systemUptime` (PRD §4 default; pauses during iOS deep sleep).
        case systemUptime
        /// Uses sleep-inclusive continuous monotonic time (`CLOCK_MONOTONIC_RAW` on Darwin,
        /// `CLOCK_BOOTTIME` on Linux).
        case continuous
    }

    /// Maximum single sleep duration (100 years in milliseconds) to prevent `UInt64` nanosecond
    /// multiplication overflow or `ContinuousClock.Instant` arithmetic overflow on extreme inputs
    /// such as `Int64.max`.
    public static let maxSleepMilliseconds: Int64 = 3_153_600_000_000

    private static let fallbackProcessBootId: String = UUID().uuidString
    private static let cachedBootSessionId: String = Self.readBootSessionId()

    public let mode: ClockMode

    public init(mode: ClockMode = .systemUptime) {
        self.mode = mode
    }

    /// Monotonic timestamp in milliseconds according to `mode`.
    public var nowMonotonicMs: Int64 {
        switch mode {
        case .systemUptime:
            return Self.readSystemUptimeMs()
        case .continuous:
            return Self.readContinuousMonotonicMs()
        }
    }

    /// Always reads `ProcessInfo.processInfo.systemUptime` in milliseconds.
    public var nowSystemUptimeMs: Int64 {
        Self.readSystemUptimeMs()
    }

    /// Always reads sleep-inclusive continuous monotonic time in milliseconds.
    public var nowContinuousMonotonicMs: Int64 {
        Self.readContinuousMonotonicMs()
    }

    /// Stable kernel boot session UUID (changes across OS reboots, persists across app relaunches).
    public var bootSessionId: String {
        Self.cachedBootSessionId
    }

    /// Cooperatively suspends for `milliseconds` using a monotonic timer.
    /// - Returns immediately for `milliseconds <= 0` (after checking Task cancellation).
    /// - Safely clamps huge positive durations before nanosecond conversion.
    public func sleep(milliseconds: Int64) async throws {
        try Task.checkCancellation()
        guard milliseconds > 0 else { return }

        let clampedMs = min(milliseconds, Self.maxSleepMilliseconds)
        switch mode {
        case .systemUptime:
            let nanos = UInt64(clampedMs) &* 1_000_000
            try await Task.sleep(nanoseconds: nanos)
        case .continuous:
            if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *) {
                try await ContinuousClock().sleep(for: .milliseconds(clampedMs))
            } else {
                let nanos = UInt64(clampedMs) &* 1_000_000
                try await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    // MARK: - Platform Readers

    private static func readSystemUptimeMs() -> Int64 {
        let uptimeSeconds = ProcessInfo.processInfo.systemUptime
        guard uptimeSeconds.isFinite, uptimeSeconds > 0 else { return 0 }
        let ms = uptimeSeconds * 1_000.0
        if ms >= Double(Int64.max) {
            return Int64.max
        }
        return Int64(ms)
    }

    private static func readContinuousMonotonicMs() -> Int64 {
        #if canImport(Darwin)
        // On Darwin (XNU), CLOCK_MONOTONIC_RAW maps to mach_continuous_time() and advances during sleep.
        let nanos = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        if nanos > 0 {
            let ms = nanos / 1_000_000
            return ms <= UInt64(Int64.max) ? Int64(ms) : Int64.max
        }
        return readSystemUptimeMs()
        #elseif canImport(Glibc) || canImport(Musl)
        var ts = timespec()
        // On Linux, CLOCK_BOOTTIME includes suspend/sleep time (exact parity with Darwin continuous clock).
        if clock_gettime(clockid_t(CLOCK_BOOTTIME), &ts) == 0 {
            return timespecToMilliseconds(ts)
        }
        if clock_gettime(clockid_t(CLOCK_MONOTONIC_RAW), &ts) == 0 {
            return timespecToMilliseconds(ts)
        }
        return readSystemUptimeMs()
        #else
        return readSystemUptimeMs()
        #endif
    }

    #if canImport(Glibc) || canImport(Musl)
    private static func timespecToMilliseconds(_ ts: timespec) -> Int64 {
        let seconds = Int64(ts.tv_sec)
        let nanos = Int64(ts.tv_nsec)
        guard seconds >= 0 else { return 0 }
        let (secMs, mulOverflow) = seconds.multipliedReportingOverflow(by: 1_000)
        guard !mulOverflow else { return Int64.max }
        let subMs = max(0, nanos / 1_000_000)
        let (total, addOverflow) = secMs.addingReportingOverflow(subMs)
        return addOverflow ? Int64.max : total
    }
    #endif

    private static func readBootSessionId() -> String {
        #if canImport(Darwin)
        var size: Int = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 {
                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let raw = String(decoding: bytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    return raw
                }
            }
        }
        return fallbackProcessBootId
        #elseif os(Linux)
        if let raw = try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallbackProcessBootId
        #else
        return fallbackProcessBootId
        #endif
    }
}
