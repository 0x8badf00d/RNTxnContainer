import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Enforces the non-extendable monotonic teardown hold watchdog (default 90 s, PRD §4 FR-8 & §6).
///
/// Implemented as a `LockedBox`-backed `Sendable` class (not an `actor`) so both synchronous
/// peripheral hooks (`KioskHost.setHoldTeardown`) and async lifecycle callers can query and update
/// hold state without actor hops or deadlocks.
///
/// Key invariants:
/// - Repeated `setHold(true)` calls while already held are strictly idempotent and NEVER overwrite
///   `holdStartedMonotonicMs` or extend the watchdog deadline.
/// - Watchdog unconditionally fires at `holdStartedMonotonicMs + maxHoldDurationMs`, clears hold state,
///   emits `kiosk.session.hold_watchdog_expired`, and invokes `onWatchdogExpired` outside the lock.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class TeardownHoldController: Sendable {
    private struct State: Sendable {
        var isHeld: Bool = false
        var holdStartedMonotonicMs: Int64?
        var generation: UInt64 = 0
        var watchdogTask: Task<Void, Never>?
        var onWatchdogExpired: (@Sendable () -> Void)?
    }

    public let maxHoldDurationMs: Int64
    private let clock: any MonotonicClock
    private let telemetry: (any KioskTelemetrySink)?
    private let state: LockedBox<State>

    public init(
        maxHoldDurationMs: Int64,
        clock: any MonotonicClock,
        telemetry: (any KioskTelemetrySink)? = nil,
        onWatchdogExpired: (@Sendable () -> Void)? = nil
    ) {
        self.maxHoldDurationMs = maxHoldDurationMs
        self.clock = clock
        self.telemetry = telemetry
        self.state = LockedBox(State(onWatchdogExpired: onWatchdogExpired))
    }

    deinit {
        let task = state.withLock { box -> Task<Void, Never>? in
            let current = box.watchdogTask
            box.watchdogTask = nil
            box.isHeld = false
            box.holdStartedMonotonicMs = nil
            box.generation &+= 1
            return current
        }
        task?.cancel()
    }

    /// Whether a peripheral teardown hold is currently active.
    public var isHeld: Bool {
        state.read { $0.isHeld }
    }

    /// Monotonic timestamp (ms) when the current hold began, or `nil` if not held.
    public var holdStartedMonotonicMs: Int64? {
        state.read { $0.holdStartedMonotonicMs }
    }

    /// Updates the watchdog expiry callback.
    public func setOnWatchdogExpired(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onWatchdogExpired = handler }
    }

    /// Activates or releases the teardown hold.
    ///
    /// Calling `setHold(true)` while already held is a strict no-op: the original start timestamp
    /// and watchdog deadline are preserved without extension.
    public func setHold(_ active: Bool) {
        if active {
            let now = clock.nowMonotonicMs
            let startedGeneration: UInt64? = state.withLock { box in
                if box.isHeld {
                    // Non-extendable: preserve original holdStartedMonotonicMs and watchdogTask.
                    return nil
                }
                box.isHeld = true
                box.holdStartedMonotonicMs = now
                box.generation &+= 1
                return box.generation
            }

            guard let generation = startedGeneration else {
                return
            }

            let deadline = now + maxHoldDurationMs
            let clock = self.clock
            let task = Task<Void, Never> { [weak self] in
                do {
                    try await clock.sleep(untilMonotonicMs: deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.handleWatchdogTimerFired(expectedGeneration: generation)
            }

            let shouldCancelTask: Bool = state.withLock { box in
                if box.generation == generation && box.isHeld {
                    box.watchdogTask = task
                    return false
                }
                return true
            }
            if shouldCancelTask {
                task.cancel()
            }
        } else {
            let taskToCancel = state.withLock { box -> Task<Void, Never>? in
                guard box.isHeld || box.watchdogTask != nil else {
                    return nil
                }
                box.isHeld = false
                box.holdStartedMonotonicMs = nil
                box.generation &+= 1
                let task = box.watchdogTask
                box.watchdogTask = nil
                return task
            }
            taskToCancel?.cancel()
        }
    }

    /// Cancels any active hold and watchdog timer without invoking `onWatchdogExpired`.
    public func cancel() {
        setHold(false)
    }

    // MARK: - Private

    private func handleWatchdogTimerFired(expectedGeneration: UInt64) {
        let outcome: (expired: Bool, callback: (@Sendable () -> Void)?) = state.withLock { box in
            guard box.generation == expectedGeneration, box.isHeld else {
                return (false, nil)
            }
            box.isHeld = false
            box.holdStartedMonotonicMs = nil
            box.watchdogTask = nil
            box.generation &+= 1
            return (true, box.onWatchdogExpired)
        }

        guard outcome.expired else {
            return
        }

        telemetry?.emit(
            metric: .sessionHoldWatchdogExpired,
            attributes: [
                "max_hold_duration_ms": .int64(maxHoldDurationMs),
            ]
        )
        outcome.callback?()
    }
}
