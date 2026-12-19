import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KioskCore
import KioskTimeclock

/// Virtual monotonic clock supporting exact deterministic waiter wakeups on `advance(byMs:)`.
final class VirtualMonotonicClock: MonotonicClock, @unchecked Sendable {
    private struct Waiter: Sendable {
        let id: UInt64
        let wakeAtMs: Int64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State: Sendable {
        var monotonicMs: Int64
        var continuousMs: Int64
        var nextWaiterId: UInt64 = 1
        var waiters: [Waiter] = []
    }

    private let state: LockedBox<State>
    let bootSessionId: String

    init(
        initialMonotonicMs: Int64 = 0,
        initialContinuousMs: Int64? = nil,
        bootSessionId: String = "timeclock-test-boot"
    ) {
        self.state = LockedBox(State(
            monotonicMs: initialMonotonicMs,
            continuousMs: initialContinuousMs ?? initialMonotonicMs
        ))
        self.bootSessionId = bootSessionId
    }

    var nowMonotonicMs: Int64 {
        state.read { $0.monotonicMs }
    }

    var nowContinuousMonotonicMs: Int64 {
        state.read { $0.continuousMs }
    }

    var pendingWaiterCount: Int {
        state.read { $0.waiters.count }
    }

    func advance(byMs delta: Int64, sleepInclusiveOnly: Bool = false) {
        let toWake: [Waiter] = state.withLock { s in
            if !sleepInclusiveOnly {
                s.monotonicMs += delta
            }
            s.continuousMs += delta
            let due = s.waiters.filter { $0.wakeAtMs <= s.continuousMs }
            s.waiters.removeAll { $0.wakeAtMs <= s.continuousMs }
            return due
        }
        for waiter in toWake {
            waiter.continuation.resume()
        }
    }

    func sleep(milliseconds: Int64) async throws {
        if milliseconds <= 0 {
            try Task.checkCancellation()
            return
        }

        let waiterId = state.withLock { s -> UInt64 in
            let id = s.nextWaiterId
            s.nextWaiterId += 1
            return id
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled = state.withLock { s -> Bool in
                    if Task.isCancelled {
                        return true
                    }
                    let wakeAt = s.continuousMs + milliseconds
                    s.waiters.append(Waiter(id: waiterId, wakeAtMs: wakeAt, continuation: continuation))
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelled: Waiter? = self.state.withLock { s in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterId }) else {
                    return nil
                }
                return s.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
        try Task.checkCancellation()

        let waiterId = state.withLock { s -> UInt64 in
            let id = s.nextWaiterId
            s.nextWaiterId += 1
            return id
        }

        enum Outcome {
            case cancelled
            case resumeImmediately
            case registered
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Outcome = state.withLock { s in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if deadlineMs <= s.continuousMs {
                        return .resumeImmediately
                    }
                    s.waiters.append(Waiter(id: waiterId, wakeAtMs: deadlineMs, continuation: continuation))
                    return .registered
                }
                switch outcome {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .resumeImmediately:
                    continuation.resume()
                case .registered:
                    break
                }
            }
        } onCancel: {
            let cancelled: Waiter? = self.state.withLock { s in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterId }) else {
                    return nil
                }
                return s.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Scriptable `HTTPTransport` test double for `KioskTimeclockTests`.
final class TimeclockMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private let recorded = LockedBox<[HTTPRequest]>([])
    private let handlerBox: LockedBox<Handler>

    init(handler: @escaping Handler) {
        self.handlerBox = LockedBox(handler)
    }

    func setHandler(_ handler: @escaping Handler) {
        handlerBox.write(handler)
    }

    var requests: [HTTPRequest] {
        recorded.read()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recorded.withLock { $0.append(request) }
        let handler = handlerBox.read()
        return try await handler(request)
    }
}

/// Mock `AccessTokenProvider` supporting scripted valid tokens and 401 refresh behavior.
final class MockAccessTokenProvider: AccessTokenProvider, @unchecked Sendable {
    private struct State: Sendable {
        var currentToken: String
        var refreshedToken: String
        var refreshError: Error?
        var refreshCallCount: Int = 0
    }

    private let state: LockedBox<State>

    init(
        currentToken: String = "at-initial-secret",
        refreshedToken: String = "at-refreshed-secret",
        refreshError: Error? = nil
    ) {
        self.state = LockedBox(State(
            currentToken: currentToken,
            refreshedToken: refreshedToken,
            refreshError: refreshError
        ))
    }

    var refreshCallCount: Int {
        state.read { $0.refreshCallCount }
    }

    func validAccessToken() async throws -> String {
        state.read { $0.currentToken }
    }

    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
        let result: Result<String, Error> = state.withLock { s in
            s.refreshCallCount += 1
            if let error = s.refreshError {
                return .failure(error)
            }
            s.currentToken = s.refreshedToken
            return .success(s.refreshedToken)
        }
        return try result.get()
    }
}

/// Mock `AirshipBridge` allowing tests to fire silent push tickles.
final class TimeclockMockAirship: AirshipBridge, @unchecked Sendable {
    private struct State: Sendable {
        var channelId: String? = "ch-timeclock-1"
        var handler: (@Sendable () -> Void)?
    }

    private let state = LockedBox(State())

    var channelId: String? {
        get async { state.read { $0.channelId } }
    }

    func identifyAssociate(_ associateId: String) async throws {}
    func resetAssociate() async throws {}

    func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.handler = handler }
    }

    var currentSilentPushTickleHandler: (@Sendable () -> Void)? {
        state.read { $0.handler }
    }

    func fireSilentPushTickle() {
        let handler = state.read { $0.handler }
        handler?()
    }
}

/// Mock `LifecycleShiftDelegate` recording callbacks.
final class MockLifecycleShiftDelegate: LifecycleShiftDelegate, @unchecked Sendable {
    private struct State: Sendable {
        var clockedOutCount = 0
        var offlineFailClosedCount = 0
        var unrecoverableAuthFailureCount = 0
    }

    private let state = LockedBox(State())

    var clockedOutCount: Int { state.read { $0.clockedOutCount } }
    var offlineFailClosedCount: Int { state.read { $0.offlineFailClosedCount } }
    var unrecoverableAuthFailureCount: Int { state.read { $0.unrecoverableAuthFailureCount } }

    func handleShiftClockedOut() async {
        state.withLock { $0.clockedOutCount += 1 }
    }

    func handleOfflineFailClosed() async {
        state.withLock { $0.offlineFailClosedCount += 1 }
    }

    func handleUnrecoverableAuthFailure() async {
        state.withLock { $0.unrecoverableAuthFailureCount += 1 }
    }
}

/// Recording telemetry sink for `KioskTimeclockTests`.
final class TimeclockTelemetryRecorder: KioskTelemetrySink, @unchecked Sendable {
    struct Event: Sendable, Equatable {
        let name: String
        let attributes: [String: KioskMetricValue]
    }

    private let eventsBox = LockedBox<[Event]>([])

    var events: [Event] { eventsBox.read() }

    func emit(name: String, attributes: [String: KioskMetricValue]) {
        eventsBox.withLock { $0.append(Event(name: name, attributes: attributes)) }
    }
}

actor TimeclockAsyncGate {
    private var arrivedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasArrived = false
    private var isReleased = false

    func arriveAndWait() async {
        hasArrived = true
        arrivedContinuation?.resume()
        arrivedContinuation = nil
        if isReleased { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilArrived() async {
        if hasArrived { return }
        await withCheckedContinuation { continuation in
            arrivedContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

struct TimeclockTransportFailure: Error {}

enum TimeclockTestFixtures {
    static let statusURL = URL(string: "https://timeclock.kiosk.example.com/shift/status")!
    static let bindURL = URL(string: "https://timeclock.kiosk.example.com/device/bind")!

    static func makeConfig(
        deviceBindEndpointUrl: URL? = nil,
        pollIntervalMs: Int64 = 300_000,
        offlineLogoutThresholdMs: Int64 = 900_000,
        debounceWindowMs: Int64 = 2_000,
        networkRetryDelayMs: Int64 = 5_000
    ) -> KioskHostConfig.TimeclockConfig {
        KioskHostConfig.TimeclockConfig(
            statusEndpointUrl: statusURL,
            deviceBindEndpointUrl: deviceBindEndpointUrl,
            pollIntervalMs: pollIntervalMs,
            offlineLogoutThresholdMs: offlineLogoutThresholdMs,
            debounceWindowMs: debounceWindowMs,
            networkRetryDelayMs: networkRetryDelayMs
        )
    }

    static let associate = AssociateProfile(
        associateId: "assoc-42",
        displayName: "Sensitive Display Name",
        roles: ["cashier"],
        permissions: ["pos.checkout"],
        storeId: "STORE-042"
    )
}
