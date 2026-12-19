import Foundation
import KioskCore

internal extension NSLock {
    /// Synchronous critical section helper for Swift 6 + Linux portability.
    /// Never call directly from an `async` function body (delegate to a private
    /// synchronous helper method to satisfy Swift 6 `noasync` lock safety).
    @inline(__always)
    func withCriticalSection<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// Deterministic virtual monotonic clock conforming to `KioskCore.MonotonicClock`.
///
/// Guarantees exact-once continuation resumption strictly outside `NSLock`,
/// saturating `Int64` time arithmetic, zero leaked waiter entries under
/// concurrent cancellation, and simulated device reboots.
public final class FakeMonotonicClock: MonotonicClock, @unchecked Sendable {
    private enum WaiterState {
        case registering
        case pending(deadlineMs: Int64, continuation: CheckedContinuation<Void, Error>)
        case cancelledBeforeRegistration
    }

    private enum RegistrationOutcome {
        case registered
        case resumeImmediately
        case resumeCancelled
    }

    private let lock = NSLock()
    private var currentMonotonicMs: Int64
    private var currentBootSessionId: String
    private var rebootCounter: Int = 1
    private var nextWaiterId: UInt64 = 1
    private var waiters: [UInt64: WaiterState] = [:]
    private var sleepHistoryMs: [Int64] = []
    private var immediateWakeCounter: UInt64 = 0

    public init(
        initialMonotonicMs: Int64 = 1_000_000,
        bootSessionId: String = "e2e-boot-session-1"
    ) {
        self.currentMonotonicMs = initialMonotonicMs
        self.currentBootSessionId = bootSessionId
    }

    // MARK: - MonotonicClock Conformance

    public var nowMonotonicMs: Int64 {
        lock.withCriticalSection { currentMonotonicMs }
    }

    public var bootSessionId: String {
        lock.withCriticalSection { currentBootSessionId }
    }

    public func sleep(milliseconds: Int64) async throws {
        try Task.checkCancellation()

        if milliseconds <= 0 {
            recordZeroDurationSleep(milliseconds)
            return
        }

        let waiterId = reserveWaiter(durationMs: milliseconds)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome = registerContinuation(
                    waiterId: waiterId,
                    milliseconds: milliseconds,
                    continuation: continuation
                )
                if case .resumeCancelled = outcome {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            if let cancelledContinuation = cancelWaiter(waiterId: waiterId) {
                cancelledContinuation.resume(throwing: CancellationError())
            }
        }
    }

    public func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
        try Task.checkCancellation()

        guard let waiterId = reserveWaiterIfFuture(deadlineMs: deadlineMs) else {
            return
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome = registerAbsoluteContinuation(
                    waiterId: waiterId,
                    deadlineMs: deadlineMs,
                    continuation: continuation
                )
                switch outcome {
                case .registered:
                    break
                case .resumeImmediately:
                    continuation.resume(returning: ())
                case .resumeCancelled:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            if let cancelledContinuation = cancelWaiter(waiterId: waiterId) {
                cancelledContinuation.resume(throwing: CancellationError())
            }
        }
    }

    // MARK: - Deterministic Time Control

    public func advance(byMs delta: Int64) {
        _ = advanceReturningResumedCount(byMs: delta)
    }

    @discardableResult
    private func advanceReturningResumedCount(byMs delta: Int64) -> Int {
        precondition(delta >= 0, "FakeMonotonicClock.advance(byMs:) requires delta >= 0")

        let readyContinuations: [CheckedContinuation<Void, Error>] = lock.withCriticalSection {
            currentMonotonicMs = Self.saturatingAdd(currentMonotonicMs, delta)

            var due: [(deadline: Int64, id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
            for (id, state) in waiters {
                if case .pending(let deadlineMs, let continuation) = state,
                   deadlineMs <= currentMonotonicMs {
                    due.append((deadlineMs, id, continuation))
                }
            }

            due.sort { lhs, rhs in
                if lhs.deadline != rhs.deadline {
                    return lhs.deadline < rhs.deadline
                }
                return lhs.id < rhs.id
            }

            for item in due {
                waiters.removeValue(forKey: item.id)
            }
            return due.map(\.continuation)
        }

        for continuation in readyContinuations {
            continuation.resume(returning: ())
        }
        return readyContinuations.count
    }

    public func advanceAndYield(byMs delta: Int64, yields: Int = 8) async {
        let wakesBefore = currentImmediateWakeCount()
        let resumed = advanceReturningResumedCount(byMs: delta)
        let iterations = max(0, yields)
        for _ in 0..<iterations {
            await Task.yield()
        }
        guard iterations > 0 else {
            return
        }

        let wokeImmediately = currentImmediateWakeCount() > wakesBefore
        if resumed > 0 || wokeImmediately {
            // A timer fired; perform interleaved real-time settle + yield passes so multi-hop
            // async chains (watchdog/drain -> teardown -> revoke -> loggedOut) settle reliably
            // even under CPU contention on Linux's cooperative thread pool.
            // Real-time Task.sleep does NOT advance `currentMonotonicMs`, preserving exact
            // virtual timing boundaries (`deadline - 1 ms` vs `deadline`).
            let wakeCountBeforeSettle = currentImmediateWakeCount()
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                for _ in 0..<4 {
                    await Task.yield()
                }
            }
            if currentImmediateWakeCount() > wakeCountBeforeSettle {
                for _ in 0..<4 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    for _ in 0..<4 {
                        await Task.yield()
                    }
                }
            }
        } else if iterations >= 12 {
            // No clock waiter woke, but the caller requested a generous yield budget (e.g.
            // awaiting an externally-spawned unstructured Task such as an Airship silent push
            // tickle or late-starting timer registration).
            let passes = iterations >= 20 ? 4 : 2
            let sleepNs: UInt64 = iterations >= 20 ? 5_000_000 : 3_000_000
            for _ in 0..<passes {
                try? await Task.sleep(nanoseconds: sleepNs)
                for _ in 0..<4 {
                    await Task.yield()
                }
            }
            if currentImmediateWakeCount() > wakesBefore {
                for _ in 0..<4 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    for _ in 0..<4 {
                        await Task.yield()
                    }
                }
            }
        } else {
            // Brief settle for default yields when no timer fired so late-starting unstructured
            // tasks reliably reach `sleep(untilMonotonicMs:)`.
            try? await Task.sleep(nanoseconds: 2_000_000)
            for _ in 0..<4 {
                await Task.yield()
            }
            if currentImmediateWakeCount() > wakesBefore {
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    for _ in 0..<4 {
                        await Task.yield()
                    }
                }
            }
        }
    }

    public func simulateReboot(
        newBootSessionId: String? = nil,
        resetUptimeTo uptimeMs: Int64 = 1_000,
        cancelPendingWaiters: Bool = false
    ) {
        let cancelledContinuations: [CheckedContinuation<Void, Error>] = lock.withCriticalSection {
            rebootCounter += 1
            currentBootSessionId = newBootSessionId ?? "e2e-boot-session-\(rebootCounter)"
            currentMonotonicMs = uptimeMs

            guard cancelPendingWaiters else {
                return []
            }
            return drainPendingContinuationsLocked()
        }

        for continuation in cancelledContinuations {
            continuation.resume(throwing: CancellationError())
        }
    }

    public func cancelAllWaiters() {
        let cancelledContinuations: [CheckedContinuation<Void, Error>] = lock.withCriticalSection {
            drainPendingContinuationsLocked()
        }

        for continuation in cancelledContinuations {
            continuation.resume(throwing: CancellationError())
        }
    }

    // MARK: - Test Inspection Helpers

    public var pendingWaiterCount: Int {
        lock.withCriticalSection {
            waiters.values.reduce(into: 0) { count, state in
                if case .pending = state {
                    count += 1
                }
            }
        }
    }

    public var nextWaiterDeadlineMs: Int64? {
        lock.withCriticalSection {
            var earliest: Int64?
            for state in waiters.values {
                if case .pending(let deadlineMs, _) = state {
                    if let current = earliest {
                        earliest = min(current, deadlineMs)
                    } else {
                        earliest = deadlineMs
                    }
                }
            }
            return earliest
        }
    }

    public var recordedSleepDurationsMs: [Int64] {
        lock.withCriticalSection { sleepHistoryMs }
    }

    public func clearSleepHistory(keepingCapacity: Bool = true) {
        lock.withCriticalSection {
            sleepHistoryMs.removeAll(keepingCapacity: keepingCapacity)
        }
    }

    public func hasPendingWaiter(withDeadlineMs deadlineMs: Int64) -> Bool {
        lock.withCriticalSection {
            for state in waiters.values {
                if case .pending(let pendingDeadlineMs, _) = state, pendingDeadlineMs == deadlineMs {
                    return true
                }
            }
            return false
        }
    }

    @discardableResult
    public func waitForCondition(
        timeoutMs: Int64 = 5_000,
        _ condition: @Sendable () -> Bool
    ) async -> Bool {
        if condition() {
            return true
        }
        let clampedTimeoutMs = max(Int64(1), timeoutMs)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ (UInt64(clampedTimeoutMs) * 1_000_000)
        var attempt = 0
        while true {
            attempt += 1
            await Task.yield()
            if condition() {
                return true
            }
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                return condition()
            }
            if attempt >= 4 {
                try? await Task.sleep(nanoseconds: 1_000_000)
                if condition() {
                    return true
                }
            }
        }
    }

    @discardableResult
    public func waitForPendingWaiters(atLeast count: Int, maxYields: Int = 200) async -> Bool {
        if pendingWaiterCount >= count {
            return true
        }
        if maxYields >= 200 {
            return await waitForCondition(timeoutMs: 5_000) {
                self.pendingWaiterCount >= count
            }
        }
        let iterations = max(1, maxYields)
        for attempt in 1...iterations {
            await Task.yield()
            if pendingWaiterCount >= count {
                return true
            }
            if attempt % 20 == 0 {
                try? await Task.sleep(nanoseconds: 1_000_000)
                if pendingWaiterCount >= count {
                    return true
                }
            }
        }
        return pendingWaiterCount >= count
    }

    // MARK: - Private Synchronous Lock Helpers (noasync-safe)

    private func recordZeroDurationSleep(_ milliseconds: Int64) {
        lock.withCriticalSection {
            sleepHistoryMs.append(milliseconds)
        }
    }

    private func reserveWaiter(durationMs: Int64) -> UInt64 {
        lock.withCriticalSection {
            sleepHistoryMs.append(durationMs)
            let id = nextWaiterId
            nextWaiterId &+= 1
            waiters[id] = .registering
            return id
        }
    }

    private func registerContinuation(
        waiterId: UInt64,
        milliseconds: Int64,
        continuation: CheckedContinuation<Void, Error>
    ) -> RegistrationOutcome {
        lock.withCriticalSection {
            guard let state = waiters[waiterId] else {
                return .resumeCancelled
            }
            switch state {
            case .cancelledBeforeRegistration:
                waiters.removeValue(forKey: waiterId)
                return .resumeCancelled
            case .registering:
                if Task.isCancelled {
                    waiters.removeValue(forKey: waiterId)
                    return .resumeCancelled
                }
                let deadline = Self.saturatingAdd(currentMonotonicMs, milliseconds)
                waiters[waiterId] = .pending(deadlineMs: deadline, continuation: continuation)
                return .registered
            case .pending:
                return .registered
            }
        }
    }

    private func currentImmediateWakeCount() -> UInt64 {
        lock.withCriticalSection { immediateWakeCounter }
    }

    private func reserveWaiterIfFuture(deadlineMs: Int64) -> UInt64? {
        lock.withCriticalSection {
            if deadlineMs <= currentMonotonicMs {
                sleepHistoryMs.append(0)
                immediateWakeCounter &+= 1
                return nil
            }
            let (diff, overflow) = deadlineMs.subtractingReportingOverflow(currentMonotonicMs)
            sleepHistoryMs.append(overflow ? Int64.max : diff)
            let id = nextWaiterId
            nextWaiterId &+= 1
            waiters[id] = .registering
            return id
        }
    }

    private func registerAbsoluteContinuation(
        waiterId: UInt64,
        deadlineMs: Int64,
        continuation: CheckedContinuation<Void, Error>
    ) -> RegistrationOutcome {
        lock.withCriticalSection {
            guard let state = waiters[waiterId] else {
                return .resumeCancelled
            }
            switch state {
            case .cancelledBeforeRegistration:
                waiters.removeValue(forKey: waiterId)
                return .resumeCancelled
            case .registering:
                if Task.isCancelled {
                    waiters.removeValue(forKey: waiterId)
                    return .resumeCancelled
                }
                if deadlineMs <= currentMonotonicMs {
                    waiters.removeValue(forKey: waiterId)
                    immediateWakeCounter &+= 1
                    return .resumeImmediately
                }
                waiters[waiterId] = .pending(deadlineMs: deadlineMs, continuation: continuation)
                return .registered
            case .pending:
                return .registered
            }
        }
    }

    private func cancelWaiter(waiterId: UInt64) -> CheckedContinuation<Void, Error>? {
        lock.withCriticalSection {
            guard let state = waiters[waiterId] else {
                return nil
            }
            switch state {
            case .registering:
                waiters[waiterId] = .cancelledBeforeRegistration
                return nil
            case .pending(_, let continuation):
                waiters.removeValue(forKey: waiterId)
                return continuation
            case .cancelledBeforeRegistration:
                return nil
            }
        }
    }

    private func drainPendingContinuationsLocked() -> [CheckedContinuation<Void, Error>] {
        var collected: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
        var keysToRemove: [UInt64] = []

        for (id, state) in waiters {
            switch state {
            case .pending(_, let continuation):
                collected.append((id, continuation))
                keysToRemove.append(id)
            case .registering:
                waiters[id] = .cancelledBeforeRegistration
            case .cancelledBeforeRegistration:
                break
            }
        }

        for id in keysToRemove {
            waiters.removeValue(forKey: id)
        }
        collected.sort { $0.id < $1.id }
        return collected.map(\.continuation)
    }

    private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        if overflow {
            return rhs >= 0 ? Int64.max : Int64.min
        }
        return sum
    }
}
