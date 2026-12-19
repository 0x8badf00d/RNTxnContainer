import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Reboot-safe persisted crash circuit breaker (PRD §4 FR-8 & §5.5).
///
/// Trips when `>= crashCircuitBreakerCount` (default 3) crashes occur within `crashCircuitBreakerWindowMs`
/// (default 30 s) on the monotonic clock. Prior-boot records are retained safely across OS relaunches
/// without monotonic subtraction underflow while the current boot uptime is within the circuit-breaker window.
/// Counter clears automatically via `markHealthySessionCompleted()` once `healthyResetDurationMs` (default 60 s)
/// have elapsed since the latest crash, or immediately on associate `resetManually()`.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class CrashCircuitBreaker: Sendable {
    private let config: KioskHostConfig.CustomerSessionConfig
    private let store: any CrashRecordStore
    private let clock: any MonotonicClock
    private let telemetry: (any KioskTelemetrySink)?
    private let lock = LockedBox(())

    public init(
        config: KioskHostConfig.CustomerSessionConfig,
        store: any CrashRecordStore,
        clock: any MonotonicClock,
        telemetry: (any KioskTelemetrySink)? = nil
    ) {
        self.config = config
        self.store = store
        self.clock = clock
        self.telemetry = telemetry
    }

    /// Persists a new crash strike, prunes expired strikes, and returns `true` if the circuit breaker has tripped.
    @discardableResult
    public func recordCrash(reason: String) -> Bool {
        let now = clock.nowMonotonicMs
        let bootId = clock.bootSessionId

        let result: (count: Int, tripped: Bool) = lock.withLock { _ in
            let existing = (try? store.loadCrashRecords()) ?? []
            var pruned = pruneRecords(existing, now: now, currentBootId: bootId)
            pruned.append(CrashRecord(monotonicMs: now, bootSessionId: bootId, reason: reason))
            try? store.saveCrashRecords(pruned)
            let tripped = pruned.count >= config.crashCircuitBreakerCount
            return (pruned.count, tripped)
        }

        telemetry?.emit(
            metric: .crashRecorded,
            attributes: [
                "count": .int(result.count),
                "tripped": .bool(result.tripped),
            ]
        )

        if result.tripped {
            telemetry?.emit(
                metric: .crashCircuitBreakerTripped,
                attributes: [
                    "count": .int(result.count),
                    "window_ms": .int64(config.crashCircuitBreakerWindowMs),
                ]
            )
        }

        return result.tripped
    }

    /// Returns `true` if the current non-expired crash strike count meets or exceeds `crashCircuitBreakerCount`.
    public func isTripped() -> Bool {
        let now = clock.nowMonotonicMs
        let bootId = clock.bootSessionId
        return lock.withLock { _ in
            let existing = (try? store.loadCrashRecords()) ?? []
            let pruned = pruneRecords(existing, now: now, currentBootId: bootId)
            return pruned.count >= config.crashCircuitBreakerCount
        }
    }

    /// Clears persisted crash strikes if at least `healthyResetDurationMs` (default 60 s) of monotonic time
    /// have elapsed since the latest recorded crash.
    public func markHealthySessionCompleted() {
        let now = clock.nowMonotonicMs
        let bootId = clock.bootSessionId

        let didClear: Bool = lock.withLock { _ in
            let existing = (try? store.loadCrashRecords()) ?? []
            guard !existing.isEmpty else {
                return false
            }

            let sameBootRecords = existing.filter { $0.bootSessionId == bootId }
            let healthyElapsedSatisfied: Bool
            if let latestSameBoot = sameBootRecords.max(by: { $0.monotonicMs < $1.monotonicMs }) {
                healthyElapsedSatisfied = now >= latestSameBoot.monotonicMs
                    && (now - latestSameBoot.monotonicMs) >= config.healthyResetDurationMs
            } else {
                // Only prior-boot records exist: clear once this boot has been up for >= healthyResetDurationMs.
                healthyElapsedSatisfied = now >= config.healthyResetDurationMs
            }

            guard healthyElapsedSatisfied else {
                return false
            }

            try? store.clearCrashRecords()
            return true
        }

        if didClear {
            telemetry?.emit(metric: .crashCircuitBreakerCleared, attributes: [:])
        }
    }

    /// Unconditionally clears all persisted crash strikes (associate recovery from `LANE_CLOSED`).
    public func resetManually() {
        lock.withLock { _ in
            try? store.clearCrashRecords()
        }
        telemetry?.emit(metric: .crashCircuitBreakerManualReset, attributes: [:])
    }

    // MARK: - Private Pruning

    private func pruneRecords(
        _ records: [CrashRecord],
        now: Int64,
        currentBootId: String
    ) -> [CrashRecord] {
        let windowMs = config.crashCircuitBreakerWindowMs
        return records.filter { record in
            if record.bootSessionId == currentBootId {
                guard record.monotonicMs <= now else { return false }
                return (now - record.monotonicMs) <= windowMs
            } else {
                // Cross-boot safety: NEVER subtract monotonic timestamps from a different boot.
                // Retain prior-boot crashes while the new boot is within the circuit-breaker window.
                return now >= 0 && now <= windowMs
            }
        }
    }
}
