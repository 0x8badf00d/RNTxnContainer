import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KioskCore
@testable import KioskLifecycle

// MARK: - Deterministic Test Doubles

private final class TestMonotonicClock: MonotonicClock, Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let deadlineMs: Int64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State: Sendable {
        var nowMs: Int64
        var bootSessionId: String
        var waiters: [Waiter] = []
        var absoluteDeadlinesMs: [Int64] = []
    }

    private let state: LockedBox<State>

    init(initialMs: Int64 = 1_000, bootSessionId: String = "boot-1") {
        self.state = LockedBox(State(nowMs: initialMs, bootSessionId: bootSessionId))
    }

    var bootSessionId: String { state.read { $0.bootSessionId } }
    var nowMonotonicMs: Int64 { state.read { $0.nowMs } }
    var nowContinuousMonotonicMs: Int64 { state.read { $0.nowMs } }
    var pendingWaiterCount: Int { state.read { $0.waiters.count } }
    var recordedAbsoluteDeadlinesMs: [Int64] { state.read { $0.absoluteDeadlinesMs } }

    func sleep(milliseconds: Int64) async throws {
        if milliseconds <= 0 { return }
        let waiterId = UUID()
        enum Outcome {
            case alreadyCancelled
            case resumeImmediately
            case suspended
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let outcome: Outcome = state.withLock { box in
                    if Task.isCancelled {
                        return .alreadyCancelled
                    }
                    let deadline = box.nowMs + milliseconds
                    if deadline <= box.nowMs {
                        return .resumeImmediately
                    }
                    box.waiters.append(Waiter(id: waiterId, deadlineMs: deadline, continuation: cont))
                    return .suspended
                }
                switch outcome {
                case .alreadyCancelled:
                    cont.resume(throwing: CancellationError())
                case .resumeImmediately:
                    cont.resume()
                case .suspended:
                    break
                }
            }
        } onCancel: {
            let cancelled = state.withLock { box -> Waiter? in
                guard let idx = box.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return box.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
        try Task.checkCancellation()
        let waiterId = UUID()
        enum Outcome {
            case alreadyCancelled
            case resumeImmediately
            case suspended
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let outcome: Outcome = state.withLock { box in
                    box.absoluteDeadlinesMs.append(deadlineMs)
                    if Task.isCancelled {
                        return .alreadyCancelled
                    }
                    if deadlineMs <= box.nowMs {
                        return .resumeImmediately
                    }
                    box.waiters.append(Waiter(id: waiterId, deadlineMs: deadlineMs, continuation: cont))
                    return .suspended
                }
                switch outcome {
                case .alreadyCancelled:
                    cont.resume(throwing: CancellationError())
                case .resumeImmediately:
                    cont.resume()
                case .suspended:
                    break
                }
            }
        } onCancel: {
            let cancelled = state.withLock { box -> Waiter? in
                guard let idx = box.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return box.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(byMs delta: Int64) {
        let ready: [Waiter] = state.withLock { box in
            box.nowMs += delta
            let now = box.nowMs
            let expired = box.waiters.filter { $0.deadlineMs <= now }
            box.waiters.removeAll { $0.deadlineMs <= now }
            return expired
        }
        for waiter in ready {
            waiter.continuation.resume()
        }
    }

    func reboot(newBootSessionId: String, initialMs: Int64) {
        let orphaned: [Waiter] = state.withLock { box in
            box.bootSessionId = newBootSessionId
            box.nowMs = initialMs
            let all = box.waiters
            box.waiters.removeAll()
            return all
        }
        for waiter in orphaned {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}

private final class InMemoryCrashStore: CrashRecordStore, Sendable {
    private let recordsBox = LockedBox<[CrashRecord]>([])

    var records: [CrashRecord] { recordsBox.read() }

    func loadCrashRecords() throws -> [CrashRecord] { recordsBox.read() }
    func saveCrashRecords(_ records: [CrashRecord]) throws { recordsBox.write(records) }
    func clearCrashRecords() throws { recordsBox.write([]) }
}

private final class InMemoryTokenStore: SecureTokenStore, Sendable {
    private struct State: Sendable {
        var tokens: OAuthTokens?
        var pendingRevocation: String?
    }

    private let state = LockedBox(State())

    func saveTokens(_ tokens: OAuthTokens) throws { state.withLock { $0.tokens = tokens } }
    func loadTokens() throws -> OAuthTokens? { state.read { $0.tokens } }
    func deleteTokens() throws { state.withLock { $0.tokens = nil } }
    func savePendingRevocationToken(_ refreshToken: String) throws { state.withLock { $0.pendingRevocation = refreshToken } }
    func loadPendingRevocationToken() throws -> String? { state.read { $0.pendingRevocation } }
    func deletePendingRevocationToken() throws { state.withLock { $0.pendingRevocation = nil } }
    func snapshotAuthNamespaceKeys() throws -> Set<String> {
        state.read { box in
            var keys: Set<String> = []
            if box.tokens != nil { keys.insert("oauth_tokens") }
            if box.pendingRevocation != nil { keys.insert("pending_revocation_token") }
            return keys
        }
    }
    func wipeAuthNamespace() throws { state.write(State()) }
}

private final class MockAuthController: AssociateAuthControlling, Sendable {
    private struct State: Sendable {
        var profile: AssociateProfile
        var logoutReasons: [String] = []
        var drainPendingCalls: Int = 0
    }

    private let state: LockedBox<State>
    private let logoutDelayNs: UInt64

    init(
        profile: AssociateProfile = AssociateProfile(
            associateId: "assoc-42",
            displayName: "Jane Doe",
            roles: ["cashier"],
            permissions: ["checkout"],
            storeId: "store-1"
        ),
        logoutDelayNs: UInt64 = 0
    ) {
        self.state = LockedBox(State(profile: profile))
        self.logoutDelayNs = logoutDelayNs
    }

    var logoutReasons: [String] { state.read { $0.logoutReasons } }
    var drainPendingCalls: Int { state.read { $0.drainPendingCalls } }

    func validAccessToken() async throws -> String { "access-token" }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "refreshed-token" }
    func beginInteractiveLogin() async throws -> AssociateProfile { state.read { $0.profile } }
    func logoutAndRevoke(reason: String) async {
        state.withLock { $0.logoutReasons.append(reason) }
        if logoutDelayNs > 0 {
            try? await Task.sleep(nanoseconds: logoutDelayNs)
        }
    }
    func performBootTokenSweep() async {}
    func drainPendingRevocationIfOnline() async { state.withLock { $0.drainPendingCalls += 1 } }
}

private final class MockNetworkController: CustomerSessionNetworkController, Sendable {
    private struct State: Sendable {
        var activeSessionId: String?
        var associateStateHeader: AssociateStateHeader = .active
        var cancelledSessionIds: [String] = []
    }

    private let state = LockedBox(State())

    var activeSessionId: String? { state.read { $0.activeSessionId } }
    var associateStateHeader: AssociateStateHeader { state.read { $0.associateStateHeader } }
    var cancelledSessionIds: [String] { state.read { $0.cancelledSessionIds } }

    func updateActiveCustomerSessionId(_ sessionId: String?) {
        state.withLock { $0.activeSessionId = sessionId }
    }

    func updateAssociateStateHeader(_ header: AssociateStateHeader) {
        state.withLock { $0.associateStateHeader = header }
    }

    func cancelAllCustomerRequests(forSessionId sessionId: String) {
        state.withLock { $0.cancelledSessionIds.append(sessionId) }
    }
}

private final class MockRuntimeHost: CustomerRuntimeHost, Sendable {
    private let eventsBox = LockedBox<[String]>([])

    var events: [String] { eventsBox.read() }

    @MainActor func preboot(sessionId: String) async throws {
        eventsBox.withLock { $0.append("preboot:\(sessionId)") }
    }

    @MainActor func mountReadySurface(sessionId: String) {
        eventsBox.withLock { $0.append("mountReady:\(sessionId)") }
    }

    @MainActor func maskCustomerView() {
        eventsBox.withLock { $0.append("maskCustomerView") }
    }

    @MainActor func teardownNonBlocking(sessionId: String, reason: String) {
        eventsBox.withLock { $0.append("teardown:\(sessionId):\(reason)") }
    }

    @MainActor func showLoginScreen(errorMessage: String?) {
        eventsBox.withLock { $0.append("showLogin") }
    }

    @MainActor func showLaneClosedScreen(reason: String) {
        eventsBox.withLock { $0.append("showLaneClosed:\(reason)") }
    }
}

private final class MockSanitizer: OSSanitizer, Sendable {
    private struct State: Sendable {
        var screenReaderActive: Bool = false
        var clearClipboardCount: Int = 0
        var stopSpeechCount: Int = 0
        var dismissKeyboardCount: Int = 0
        var observers: [UUID: @Sendable (Bool) -> Void] = [:]
    }

    private let state = LockedBox(State())

    var clearClipboardCount: Int { state.read { $0.clearClipboardCount } }
    var stopSpeechCount: Int { state.read { $0.stopSpeechCount } }

    func setScreenReader(_ active: Bool) {
        let handlers: [@Sendable (Bool) -> Void] = state.withLock {
            $0.screenReaderActive = active
            return Array($0.observers.values)
        }
        for handler in handlers {
            handler(active)
        }
    }

    @MainActor func installGlobalInputSanitization() {}
    @MainActor func dismissKeyboardAndSanitize() { state.withLock { $0.dismissKeyboardCount += 1 } }
    @MainActor func clearClipboard() { state.withLock { $0.clearClipboardCount += 1 } }
    @MainActor func stopSpeechSynthesis() { state.withLock { $0.stopSpeechCount += 1 } }
    @MainActor func showPrivacyShield() {}
    @MainActor func hidePrivacyShield() {}
    @MainActor var isScreenReaderActive: Bool { state.read { $0.screenReaderActive } }
    @MainActor func observeScreenReaderChanges(_ handler: @escaping @Sendable (Bool) -> Void) -> any KioskCancellable {
        let id = UUID()
        state.withLock { $0.observers[id] = handler }
        let stateBox = self.state
        return AnyKioskCancellable {
            stateBox.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
    }
}

private final class MockAirship: AirshipBridge, Sendable {
    private let resetCountBox = LockedBox(0)
    var resetCount: Int { resetCountBox.read() }
    var channelId: String? { get async { "ch-1" } }
    func identifyAssociate(_ associateId: String) async throws {}
    func resetAssociate() async throws { resetCountBox.withLock { $0 += 1 } }
    func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void) {}
}

private final class MockHTTPTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse
    init(handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) {
        self.handler = handler
    }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await handler(request)
    }
}

private final class LifecycleTelemetryRecorder: KioskTelemetrySink, Sendable {
    struct Metric: Sendable {
        let name: String
        let attributes: [String: KioskMetricValue]
    }
    private let box = LockedBox<[Metric]>([])
    var metrics: [Metric] { box.read() }
    func emit(name: String, attributes: [String: KioskMetricValue]) {
        box.withLock { $0.append(Metric(name: name, attributes: attributes)) }
    }
}

// MARK: - Tests

final class KioskLifecycleTests: XCTestCase {
    private func makeConfig() -> KioskHostConfig {
        KioskHostConfig(
            pfed: KioskHostConfig.PFedConfig(
                issuerUrl: URL(string: "https://sso.example.com")!,
                authorizationEndpoint: URL(string: "https://sso.example.com/as/authorization.oauth2")!,
                tokenEndpoint: URL(string: "https://sso.example.com/as/token.oauth2")!,
                revocationEndpoint: URL(string: "https://sso.example.com/as/revoke_token.oauth2")!,
                clientId: "kiosk-pos-client",
                redirectUri: URL(string: "kioskpos://oauth/callback")!,
                scopes: ["openid", "profile"]
            ),
            timeclock: KioskHostConfig.TimeclockConfig(
                statusEndpointUrl: URL(string: "https://timeclock.example.com/v1/status")!
            ),
            network: KioskHostConfig.NetworkConfig(
                allowedInternalDomains: ["api.internal.example.com"],
                allowedPublicAssetDomains: ["cdn.public.example.com"]
            ),
            customerSession: KioskHostConfig.CustomerSessionConfig(),
            device: KioskDeviceConfig(
                storeId: "store-1",
                kioskId: "kiosk-1",
                terminalId: "term-1",
                environment: .prod
            )
        )
    }

    private func settleAsyncTasks() async {
        for _ in 0..<5 {
            await Task.yield()
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        for _ in 0..<5 {
            await Task.yield()
        }
    }

    private func waitUntil(
        timeoutNs: UInt64 = 2_000_000_000,
        pollIntervalNs: UInt64 = 5_000_000,
        _ condition: () async -> Bool
    ) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            if await condition() {
                return true
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= start && (now - start) >= timeoutNs {
                return await condition()
            }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
    }

    // MARK: - KioskStateMachine

    func testStateMachineValidAndInvalidTransitions() throws {
        var sm = KioskStateMachine()
        let profile = AssociateProfile(associateId: "a1", displayName: "A", roles: [], permissions: [], storeId: "s1")

        try sm.transition(.beginAuthentication)
        try sm.transition(.authenticationSucceeded(profile))
        try sm.transition(.customerPrebootStarted(sessionId: "c1"))
        try sm.transition(.customerReady(sessionId: "c1"))
        try sm.transition(.customerActivated(startedMonotonicMs: 1000))

        // Clocked out during active -> draining; repeated clock-out preserves original deadline
        try sm.transition(.shiftClockedOut(drainDeadlineMonotonicMs: 301_000))
        try sm.transition(.shiftClockedOut(drainDeadlineMonotonicMs: 999_999))
        XCTAssertEqual(sm.associateState, .draining(profile, drainDeadlineMonotonicMs: 301_000))

        // Cannot preboot while draining
        XCTAssertThrowsError(try sm.transition(.customerPrebootStarted(sessionId: "c2")))
    }

    // MARK: - TeardownHoldController

    func testTeardownHoldControllerNonExtendableWatchdog() async {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let telemetry = LifecycleTelemetryRecorder()
        let expiredCount = LockedBox(0)

        let hold = TeardownHoldController(
            maxHoldDurationMs: 90_000,
            clock: clock,
            telemetry: telemetry
        ) {
            expiredCount.withLock { $0 += 1 }
        }

        hold.setHold(true)
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(hold.holdStartedMonotonicMs, 10_000)
        let watchdogArmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(watchdogArmed, "Expected hold watchdog timer to be armed")

        // Advance 50s and call setHold(true) again — MUST NOT extend!
        clock.advance(byMs: 50_000)
        hold.setHold(true)
        XCTAssertEqual(hold.holdStartedMonotonicMs, 10_000)

        // Advance to 89_999ms total — must NOT have expired yet
        clock.advance(byMs: 39_999)
        await settleAsyncTasks()
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(expiredCount.read(), 0)

        // Advance +1ms to exact 90_000ms — MUST expire unconditionally
        clock.advance(byMs: 1)
        let expired = await waitUntil {
            !hold.isHeld && expiredCount.read() == 1
        }
        XCTAssertTrue(expired, "Expected hold watchdog to expire at 90_000ms")
        XCTAssertFalse(hold.isHeld)
        XCTAssertNil(hold.holdStartedMonotonicMs)
        XCTAssertEqual(expiredCount.read(), 1)
        XCTAssertTrue(telemetry.metrics.contains { $0.name == KioskMetricName.sessionHoldWatchdogExpired.rawValue })
    }

    // MARK: - CrashCircuitBreaker

    func testCrashCircuitBreakerWindowBoundariesRebootSafetyAndHealthyReset() {
        let store = InMemoryCrashStore()
        let clock = TestMonotonicClock(initialMs: 1_000_000, bootSessionId: "boot-1")
        let telemetry = LifecycleTelemetryRecorder()
        let breaker = CrashCircuitBreaker(
            config: KioskHostConfig.CustomerSessionConfig(),
            store: store,
            clock: clock,
            telemetry: telemetry
        )

        // 2 crashes in boot-1 at 1_000_000
        XCTAssertFalse(breaker.recordCrash(reason: "c1"))
        XCTAssertFalse(breaker.recordCrash(reason: "c2"))
        XCTAssertFalse(breaker.isTripped())

        // Simulate OS reboot to boot-2 with uptime 2_000 (much smaller than 1_000_000 -> must NOT underflow!)
        clock.reboot(newBootSessionId: "boot-2", initialMs: 2_000)
        XCTAssertTrue(breaker.recordCrash(reason: "c3"))
        XCTAssertTrue(breaker.isTripped())

        // Manual reset clears immediately
        breaker.resetManually()
        XCTAssertFalse(breaker.isTripped())
        XCTAssertTrue(store.records.isEmpty)

        // Boundary: 30_001ms evicts strike 1
        XCTAssertFalse(breaker.recordCrash(reason: "w1"))
        clock.advance(byMs: 30_001)
        XCTAssertFalse(breaker.recordCrash(reason: "w2"))
        XCTAssertFalse(breaker.recordCrash(reason: "w3"))
        XCTAssertFalse(breaker.isTripped())

        // Healthy session reset boundary: 59_999ms does NOT clear, 60_000ms DOES clear
        clock.advance(byMs: 59_999)
        breaker.markHealthySessionCompleted()
        XCTAssertEqual(store.records.count, 2)

        clock.advance(byMs: 1)
        breaker.markHealthySessionCompleted()
        XCTAssertTrue(store.records.isEmpty)
    }

    // MARK: - BootSweepCoordinator

    func testBootSweepMovesOrphanedRefreshTokenOfflineAndOnlineAndPreservesCrashStore() async throws {
        let tokenStore = InMemoryTokenStore()
        let sanitizer = MockSanitizer()
        let airship = MockAirship()
        let config = makeConfig()

        try tokenStore.saveTokens(
            OAuthTokens(
                accessToken: "orphan-access",
                refreshToken: "orphan-refresh",
                idToken: nil,
                expiresAtMonotonicMs: 999_999
            )
        )

        // Offline failure keeps pendingRevocationToken queued
        let offlineTransport = MockHTTPTransport { _ in throw URLError(.notConnectedToInternet) }
        let offlineSweep = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: sanitizer,
            transport: offlineTransport,
            airship: airship
        )
        let offlineResult = await offlineSweep.performBootSweep()
        XCTAssertTrue(offlineResult.hadOrphanedSession)
        XCTAssertTrue(offlineResult.queuedPendingRevocation)
        XCTAssertFalse(offlineResult.revokedOnline)
        XCTAssertNil(try tokenStore.loadTokens())
        XCTAssertEqual(try tokenStore.loadPendingRevocationToken(), "orphan-refresh")
        XCTAssertEqual(sanitizer.clearClipboardCount, 1)
        XCTAssertEqual(sanitizer.stopSpeechCount, 1)
        XCTAssertEqual(airship.resetCount, 1)

        // Online sweep revokes pending token and clears slot
        let onlineTransport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }
        let onlineSweep = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: sanitizer,
            transport: onlineTransport,
            airship: airship
        )
        let onlineResult = await onlineSweep.performBootSweep()
        XCTAssertFalse(onlineResult.hadOrphanedSession)
        XCTAssertTrue(onlineResult.revokedOnline)
        XCTAssertNil(try tokenStore.loadPendingRevocationToken())
    }

    // MARK: - KioskLifecycleController

    func testLifecyclePrebootVoiceOverIdleDrainHoldAndTeardownOrdering() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        // Login pre-boots READY session and drains pending revocations
        try await controller.startAssociateLogin()
        XCTAssertEqual(auth.drainPendingCalls, 1)
        let stateAfterLogin = await controller.customerState
        guard case .ready(let s1) = stateAfterLogin else {
            return XCTFail("Expected ready state after login")
        }

        // Idle timer is PAUSED in READY
        clock.advance(byMs: 300_000)
        await settleAsyncTasks()
        let stillReady = await controller.customerState
        XCTAssertEqual(stillReady, .ready(sessionId: s1))

        // Enable VoiceOver (2.5x = 150_000ms), activate session
        sanitizer.setScreenReader(true)
        await controller.notifyActivity()
        let idleArmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(idleArmed, "Expected VoiceOver idle timer to be armed")

        // 149_999ms does NOT time out
        clock.advance(byMs: 149_999)
        await settleAsyncTasks()
        let stillActive = await controller.customerState
        XCTAssertEqual(stillActive.sessionId, s1)

        // Register listener that cancels itself re-entrantly + KioskHost static listener
        let orderBox = LockedBox<[String]>([])
        let tokenBox = LockedBox<(any KioskCancellable)?>(nil)
        let instanceToken = await controller.addTeardownListener {
            orderBox.withLock { $0.append("instance-listener") }
            tokenBox.read()?.cancel()
        }
        tokenBox.write(instanceToken)
        let staticToken = KioskHost.addTeardownListener {
            orderBox.withLock { $0.append("static-listener") }
        }
        defer { staticToken.cancel() }

        // +1ms triggers VoiceOver idle timeout -> teardown -> next READY + recovery_ms metric
        clock.advance(byMs: 1)
        let nextReady = await waitUntil {
            if case .ready(let nextId) = await controller.customerState {
                return nextId != s1
            }
            return false
        }
        XCTAssertTrue(nextReady, "Expected next READY session after VoiceOver idle timeout")

        let afterIdle = await controller.customerState
        guard case .ready(let s2) = afterIdle else {
            return XCTFail("Expected ready state with next session after idle timeout")
        }
        XCTAssertNotEqual(s1, s2)
        XCTAssertEqual(orderBox.read(), ["instance-listener", "static-listener"])
        XCTAssertTrue(net.cancelledSessionIds.contains(s1))
        XCTAssertTrue(telemetry.metrics.contains { $0.name == KioskMetricName.sessionRecoveryMs.rawValue })

        // Activate s2, clock out -> DRAINING, endSession logs out WITHOUT prebooting s3
        await controller.notifyActivity()
        await controller.handleShiftClockedOut()
        XCTAssertEqual(net.associateStateHeader, .draining)

        await controller.endSession(.completed, expectedSessionId: "stale-wrong-id")
        let stillS2 = await controller.customerState
        XCTAssertEqual(stillS2.sessionId, s2)

        await controller.endSession(.completed, expectedSessionId: s2)
        let assocAfterDrain = await controller.associateState
        let custAfterDrain = await controller.customerState
        XCTAssertEqual(assocAfterDrain, .loggedOut)
        XCTAssertEqual(custAfterDrain, .unmounted)
        XCTAssertEqual(clock.pendingWaiterCount, 0)
    }

    func testLifecycleCrashCircuitBreakerTripsLaneClosedAndRecovers() async throws {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        await controller.reportRuntimeCrash(reason: "js_fatal_1")
        await controller.reportRuntimeCrash(reason: "js_fatal_2")
        let beforeThird = await controller.associateState
        if case .laneClosed = beforeThird {
            XCTFail("Should not trip before 3rd crash")
        }

        await controller.reportRuntimeCrash(reason: "js_fatal_3")
        let afterThird = await controller.associateState
        XCTAssertEqual(afterThird, .laneClosed(reason: "js_fatal_3"))
        let custAfterThird = await controller.customerState
        XCTAssertEqual(custAfterThird, .unmounted)

        // Associate recovery restores active state and fresh READY session
        await controller.recoverFromLaneClosed()
        let afterRecovery = await controller.associateState
        if case .active = afterRecovery {
            // ok
        } else {
            XCTFail("Expected active associate after recoverFromLaneClosed, got \(afterRecovery)")
        }
        let custAfterRecovery = await controller.customerState
        if case .ready = custAfterRecovery {
            // ok
        } else {
            XCTFail("Expected ready customer session after recovery, got \(custAfterRecovery)")
        }
    }

    func testHoldDefersIdleAndLogoutUntilReleaseOrWatchdog() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        await controller.notifyActivity()
        let idleArmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(idleArmed, "Expected idle timer to be armed")

        let activeBeforeHold = await controller.customerState
        let sid = try XCTUnwrap(activeBeforeHold.sessionId)

        // Activate EMV hold, then advance past 60s idle timeout
        await controller.setHoldTeardown(true)
        let holdArmed = await waitUntil { clock.pendingWaiterCount == 2 }
        XCTAssertTrue(holdArmed, "Expected hold watchdog timer to be armed")

        clock.advance(byMs: 60_000)
        await settleAsyncTasks()

        // Must STILL be active on same session while held
        let stillHeld = await controller.customerState
        XCTAssertEqual(stillHeld.sessionId, sid)

        // Offline fail-closed during hold must also be deferred
        await controller.handleOfflineFailClosed()
        let stillLoggedIn = await controller.associateState
        if case .active = stillLoggedIn {
            // ok
        } else {
            XCTFail("Expected associate to remain active while EMV hold is engaged")
        }

        // Release hold -> deferred offline fail-closed executes immediately
        await controller.setHoldTeardown(false)
        let loggedOut = await waitUntil {
            await controller.associateState == .loggedOut && clock.pendingWaiterCount == 0
        }
        XCTAssertTrue(loggedOut, "Expected deferred offline fail-closed logout to complete after hold release")

        let afterRelease = await controller.associateState
        XCTAssertEqual(afterRelease, .loggedOut)
        XCTAssertTrue(telemetry.metrics.contains { $0.name == KioskMetricName.timeclockOfflineLogout.rawValue })
        XCTAssertEqual(clock.pendingWaiterCount, 0)
    }

    func testDrain5MinuteCapForcesAssociateLogout() async throws {
        let clock = TestMonotonicClock(initialMs: 5_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        await controller.notifyActivity()
        await controller.handleShiftClockedOut()
        let timersArmed = await waitUntil { clock.pendingWaiterCount == 2 }
        XCTAssertTrue(timersArmed, "Expected idle and drain cap timers to be armed")

        // Keep resetting idle timer while advancing up to 299_999ms
        for _ in 0..<5 {
            clock.advance(byMs: 50_000)
            await controller.notifyActivity()
            let rearmed = await waitUntil { clock.pendingWaiterCount == 2 }
            XCTAssertTrue(rearmed, "Expected idle timer to rearm while drain cap timer remains active")
        }
        clock.advance(byMs: 49_999)
        await settleAsyncTasks()
        let stillDraining = await controller.associateState
        if case .draining = stillDraining {
            // ok
        } else {
            XCTFail("Expected draining at 299_999ms, got \(stillDraining)")
        }

        // +1ms hits exact 300_000ms drain cap -> forced logout
        clock.advance(byMs: 1)
        let loggedOut = await waitUntil {
            await controller.associateState == .loggedOut && clock.pendingWaiterCount == 0
        }
        XCTAssertTrue(loggedOut, "Expected forced logout at 300_000ms drain cap")
        let afterCap = await controller.associateState
        XCTAssertEqual(afterCap, .loggedOut)
        XCTAssertTrue(telemetry.metrics.contains { $0.name == KioskMetricName.timeclockDrainExpired.rawValue })
        XCTAssertEqual(clock.pendingWaiterCount, 0)
    }

    func testHold90SecondWatchdogForcesTeardownAndKioskHostStaticBinding() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )
        KioskHost.bind(controller)
        defer { KioskHost.bind(nil) }

        try await controller.startAssociateLogin()
        let initialCustomerState = await controller.customerState
        let s1 = try XCTUnwrap(initialCustomerState.sessionId)

        // Activate via static KioskHost API
        KioskHost.notifyActivity()
        let activated = await waitUntil {
            if case .active(let activeId, _) = await controller.customerState {
                return activeId == s1 && clock.pendingWaiterCount == 1
            }
            return false
        }
        XCTAssertTrue(activated, "Expected active session via KioskHost.notifyActivity()")
        if case .active(let activeId, _) = await controller.customerState {
            XCTAssertEqual(activeId, s1)
        } else {
            XCTFail("Expected active session via KioskHost.notifyActivity()")
        }

        KioskHost.setHoldTeardown(true)
        let holdArmed = await waitUntil { clock.pendingWaiterCount == 2 }
        XCTAssertTrue(holdArmed, "Expected hold watchdog to be armed via KioskHost.setHoldTeardown(true)")

        // 90_000ms watchdog fires and forces teardown even without hold release
        clock.advance(byMs: 90_000)
        let recovered = await waitUntil {
            if case .ready(let nextId) = await controller.customerState {
                return nextId != s1
            }
            return false
        }
        XCTAssertTrue(recovered, "Expected next READY session after 90s hold watchdog")

        let afterWatchdog = await controller.customerState
        guard case .ready(let s2) = afterWatchdog else {
            return XCTFail("Expected next READY session after 90s hold watchdog, got \(afterWatchdog)")
        }
        XCTAssertNotEqual(s1, s2)
    }

    func testHundredCycleSoakLeavesZeroLeakedClockWaiters() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        for _ in 0..<100 {
            await controller.notifyActivity()
            await controller.endSession(.completed)
        }
        await controller.requestAssociateLogout()
        let drained = await waitUntil {
            let assoc = await controller.associateState
            let cust = await controller.customerState
            return clock.pendingWaiterCount == 0
                && assoc == .loggedOut
                && cust == .unmounted
        }
        XCTAssertTrue(drained, "Expected zero leaked clock waiters after 100-cycle soak and logout")

        XCTAssertEqual(clock.pendingWaiterCount, 0)
        let finalAssoc = await controller.associateState
        let finalCust = await controller.customerState
        XCTAssertEqual(finalAssoc, .loggedOut)
        XCTAssertEqual(finalCust, .unmounted)
    }

    // MARK: - Concurrency & Actor-Reentrancy Regression Tests

    func testOverlappingNotifyActivityDoesNotLeakIdleTimerTasks() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        let initialState = await controller.customerState
        let s1 = try XCTUnwrap(initialState.sessionId)

        // Fire 10 overlapping notifyActivity() calls across @MainActor sanitizer hops.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await controller.notifyActivity()
                }
            }
        }
        let singleWaiter = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(singleWaiter, "Expected overlapping notifyActivity() calls to converge to 1 idle timer waiter")

        // Strictly 1 idle timer waiter must exist (zero leaked timer tasks).
        XCTAssertEqual(clock.pendingWaiterCount, 1)

        // Advance to 59_999 ms: must still be active on s1 (no stale earlier timer fired).
        clock.advance(byMs: 59_999)
        await settleAsyncTasks()
        if case .active(let activeId, _) = await controller.customerState {
            XCTAssertEqual(activeId, s1)
        } else {
            XCTFail("Expected s1 to remain active at 59_999 ms")
        }

        // Advance final 1 ms to 60_000 ms: idle timeout fires cleanly and transitions to s2 READY.
        clock.advance(byMs: 1)
        let timedOut = await waitUntil {
            if case .ready(let nextId) = await controller.customerState {
                return nextId != s1 && clock.pendingWaiterCount == 0
            }
            return false
        }
        XCTAssertTrue(timedOut, "Expected READY after idle timeout with zero pending waiters")
        let afterTimeout = await controller.customerState
        guard case .ready(let s2) = afterTimeout else {
            return XCTFail("Expected READY after idle timeout, got \(afterTimeout)")
        }
        XCTAssertNotEqual(s1, s2)
        XCTAssertEqual(clock.pendingWaiterCount, 0)
    }

    func testConcurrentEndSessionAndAssociateLogoutSingleTeardown() async throws {
        for _ in 0..<5 {
            let clock = TestMonotonicClock(initialMs: 1_000)
            let auth = MockAuthController()
            let net = MockNetworkController()
            let host = GatedTeardownRuntimeHost()
            let sanitizer = MockSanitizer()
            let crashStore = InMemoryCrashStore()

            let controller = KioskLifecycleController(
                config: makeConfig(),
                authController: auth,
                networkController: net,
                runtimeHost: host,
                sanitizer: sanitizer,
                crashStore: crashStore,
                clock: clock
            )

            try await controller.startAssociateLogin()
            let initialState = await controller.customerState
            let s1 = try XCTUnwrap(initialState.sessionId)
            await controller.notifyActivity()

            let listenerHits = LockedBox(0)
            _ = await controller.addTeardownListener {
                listenerHits.withLock { $0 += 1 }
            }

            // Arm the teardown gate so s1 suspends mid-teardown while requestAssociateLogout()
            // enters the actor and coalesces onto inFlightTeardown.
            host.armTeardownGate()
            defer { host.releaseTeardownGate() }

            let endTask = Task {
                await controller.endSession(.completed)
            }
            let blockedSessionId = await host.waitUntilTeardownBlocked()
            XCTAssertEqual(blockedSessionId, s1)

            let logoutTask = Task {
                await controller.requestAssociateLogout()
            }
            // Wait deterministically until requestAssociateLogout() has entered the actor,
            // transitioned associateState to .loggingOut, and suspended on inFlightTeardown.
            while await controller.associateState != .loggingOut {
                await Task.yield()
            }

            host.releaseTeardownGate()
            await endTask.value
            await logoutTask.value
            let drained = await waitUntil {
                let assoc = await controller.associateState
                let cust = await controller.customerState
                return assoc == .loggedOut
                    && cust == .unmounted
                    && clock.pendingWaiterCount == 0
            }
            XCTAssertTrue(drained, "Expected loggedOut/unmounted with zero waiters after concurrent endSession + logout")

            let s1Teardowns = host.events.filter { $0.hasPrefix("teardown:\(s1):") }
            XCTAssertEqual(s1Teardowns.count, 1, "Expected single teardown for \(s1), got \(s1Teardowns)")
            XCTAssertEqual(listenerHits.read(), 1, "Expected teardown listener to fire exactly once")

            let finalAssoc = await controller.associateState
            let finalCust = await controller.customerState
            XCTAssertEqual(finalAssoc, .loggedOut)
            XCTAssertEqual(finalCust, .unmounted)
            XCTAssertEqual(clock.pendingWaiterCount, 0)
        }
    }

    func testConcurrentEndSessionAndNonTrippingCrashSingleTeardownAndSinglePreboot() async throws {
        for _ in 0..<5 {
            let clock = TestMonotonicClock(initialMs: 1_000)
            let auth = MockAuthController()
            let net = MockNetworkController()
            let host = GatedTeardownRuntimeHost()
            let sanitizer = MockSanitizer()
            let crashStore = InMemoryCrashStore()

            let controller = KioskLifecycleController(
                config: makeConfig(),
                authController: auth,
                networkController: net,
                runtimeHost: host,
                sanitizer: sanitizer,
                crashStore: crashStore,
                clock: clock
            )

            try await controller.startAssociateLogin()
            let initialState = await controller.customerState
            let s1 = try XCTUnwrap(initialState.sessionId)
            await controller.notifyActivity()

            // Arm the teardown gate so s1 suspends mid-teardown while reportRuntimeCrash()
            // enters the actor and coalesces onto inFlightTeardown.
            host.armTeardownGate()
            defer { host.releaseTeardownGate() }

            let endTask = Task {
                await controller.endSession(.completed)
            }
            let blockedSessionId = await host.waitUntilTeardownBlocked()
            XCTAssertEqual(blockedSessionId, s1)

            let crashStarted = LockedBox(false)
            let crashTask = Task {
                crashStarted.write(true)
                await controller.reportRuntimeCrash(reason: "js_fatal_1")
            }
            while !crashStarted.read() {
                await Task.yield()
            }
            // Allow crashTask to hop onto the idle controller actor and suspend on inFlightTeardown
            // while s1's teardown remains gated.
            await settleAsyncTasks()
            let midState = await controller.customerState
            XCTAssertEqual(midState, .tearingDown(sessionId: s1))

            host.releaseTeardownGate()
            await endTask.value
            await crashTask.value
            await settleAsyncTasks()

            let s1Teardowns = host.events.filter { $0.hasPrefix("teardown:\(s1):") }
            XCTAssertEqual(s1Teardowns.count, 1, "Expected single teardown for \(s1), got \(s1Teardowns)")

            let preboots = host.events.filter { $0.hasPrefix("preboot:") }
            XCTAssertEqual(preboots.count, 2, "Expected exactly 2 preboots (initial + single recovery), got \(preboots)")

            let finalCust = await controller.customerState
            guard case .ready(let s2) = finalCust else {
                return XCTFail("Expected READY after concurrent endSession + non-tripping crash, got \(finalCust)")
            }
            XCTAssertNotEqual(s1, s2)
        }
    }

    func testLogoutDuringPrebootTearsDownSupersededHostAndNeverResurrectsReady() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = GatedPrebootRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        await controller.notifyActivity()

        // Arm the gate so the next preboot (s2) suspends mid-flight.
        host.armPrebootGate()

        let endTask = Task {
            await controller.endSession(.completed)
        }

        // Wait until s2 enters preboot.
        let s2 = await host.waitUntilPrebootBlocked()

        // While s2 is mid-preboot, log out the associate.
        await controller.requestAssociateLogout()

        // Release s2's preboot and wait for endSession to unwind.
        host.releasePrebootGate()
        await endTask.value
        await settleAsyncTasks()

        let finalAssoc = await controller.associateState
        let finalCust = await controller.customerState
        XCTAssertEqual(finalAssoc, .loggedOut)
        XCTAssertEqual(finalCust, .unmounted, "Superseded preboot must never resurrect customerState to .ready")
        XCTAssertTrue(
            host.events.contains("teardown:\(s2):preboot_superseded"),
            "Superseded preboot must tear down orphan host \(s2); events: \(host.events)"
        )
        XCTAssertFalse(
            telemetry.metrics.contains { $0.name == KioskMetricName.sessionRecoveryMs.rawValue },
            "Must not emit kiosk.session.recovery_ms when preboot was superseded by logout"
        )
    }

    func testLaneClosedTripDuringLogoutPreventsLoggedOutOverwrite() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = GatedLogoutAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        // Record 2 non-tripping strikes so the 3rd crash will trip LANE_CLOSED.
        await controller.reportRuntimeCrash(reason: "crash_1")
        await controller.reportRuntimeCrash(reason: "crash_2")

        auth.armLogoutGate()
        let logoutTask = Task {
            await controller.requestAssociateLogout()
        }
        await auth.waitUntilLogoutBlocked()

        // 3rd crash trips LANE_CLOSED while logoutAndRevoke is suspended.
        await controller.reportRuntimeCrash(reason: "crash_3")

        // Release logoutAndRevoke and let logoutTask finish.
        auth.releaseLogoutGate()
        await logoutTask.value
        await settleAsyncTasks()

        let finalAssoc = await controller.associateState
        XCTAssertEqual(finalAssoc, .laneClosed(reason: "crash_3"))
        XCTAssertFalse(host.events.contains("showLogin"))
    }

    func testLaneClosedTripDuringLogoutTeardownStillRevokesTokensAndNeverResurrectsAssociate() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController(logoutDelayNs: 10_000_000)
        let net = MockNetworkController()
        let host = GatedTeardownRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        // Record 2 non-tripping strikes so the 3rd crash will trip LANE_CLOSED.
        await controller.reportRuntimeCrash(reason: "crash_1")
        await controller.reportRuntimeCrash(reason: "crash_2")

        let readyState = await controller.customerState
        let activeSessionId = try XCTUnwrap(readyState.sessionId)
        await controller.notifyActivity()

        // Gate teardownNonBlocking during requestAssociateLogout().
        host.armTeardownGate()
        defer { host.releaseTeardownGate() }

        let logoutTask = Task {
            await controller.requestAssociateLogout()
        }
        let blockedSessionId = await host.waitUntilTeardownBlocked()
        XCTAssertEqual(blockedSessionId, activeSessionId)

        let enteredLoggingOut = await waitUntil {
            await controller.associateState == .loggingOut
        }
        XCTAssertTrue(enteredLoggingOut, "Expected controller to enter .loggingOut while teardown is gated")

        // Trip 3rd-strike crash while logout teardown is in flight.
        let crashStarted = LockedBox(false)
        let crashTask = Task {
            crashStarted.write(true)
            await controller.reportRuntimeCrash(reason: "crash_3")
        }
        let crashDispatched = await waitUntil { crashStarted.read() }
        XCTAssertTrue(crashDispatched)
        await settleAsyncTasks()

        // Release teardown gate and wait for both tasks to unwind.
        host.releaseTeardownGate()
        await logoutTask.value
        await crashTask.value

        let settled = await waitUntil {
            let assoc = await controller.associateState
            return assoc == .laneClosed(reason: "crash_3") && auth.logoutReasons.count == 1
        }
        XCTAssertTrue(settled, "Expected .laneClosed and single logoutAndRevoke invocation")

        let assocAfterTrip = await controller.associateState
        XCTAssertEqual(assocAfterTrip, .laneClosed(reason: "crash_3"))
        XCTAssertEqual(auth.logoutReasons.count, 1, "logoutAndRevoke must still be called once when .laneClosed trips during teardown")
        XCTAssertFalse(host.events.contains("showLogin"), ".laneClosed must not be overwritten by showLoginScreen")

        // Subsequent recoverFromLaneClosed() MUST transition to .loggedOut + showLoginScreen (NEVER .active).
        await controller.recoverFromLaneClosed()
        let assocAfterRecovery = await controller.associateState
        let custAfterRecovery = await controller.customerState
        XCTAssertEqual(assocAfterRecovery, .loggedOut, "Logged-out associate must never be resurrected into .active after lane-closed recovery")
        XCTAssertEqual(custAfterRecovery, .unmounted)
        XCTAssertTrue(host.events.contains("showLogin"), "Expected showLoginScreen after recovering from lane-closed with no active associate")
    }

    func testHoldTeardownDoesNotLeakAcrossExplicitEndSessionIntoNextSession() async throws {
        let clock = TestMonotonicClock(initialMs: 1_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        let initialState = await controller.customerState
        let s1 = try XCTUnwrap(initialState.sessionId)

        // Session 1 activates and engages teardown hold (90s watchdog).
        await controller.notifyActivity()
        let s1IdleArmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(s1IdleArmed, "Expected idle timer armed for Session 1")

        await controller.setHoldTeardown(true)
        let s1HoldArmed = await waitUntil {
            clock.pendingWaiterCount == 2 && controller.currentSnapshot.isHoldActive
        }
        XCTAssertTrue(s1HoldArmed, "Expected hold watchdog armed for Session 1")

        // Session 1 completes via explicit endSession(.completed) WITHOUT clearing hold.
        await controller.endSession(.completed)
        let s2Ready = await waitUntil {
            if case .ready(let nextId) = await controller.customerState {
                return nextId != s1 && !controller.currentSnapshot.isHoldActive && clock.pendingWaiterCount == 0
            }
            return false
        }
        XCTAssertTrue(s2Ready, "Expected Session 2 READY with hold cleared and zero leaked clock waiters")

        let afterS1End = await controller.customerState
        guard case .ready(let s2) = afterS1End else {
            return XCTFail("Expected READY state for Session 2, got \(afterS1End)")
        }
        XCTAssertNotEqual(s1, s2)
        XCTAssertFalse(controller.currentSnapshot.isHoldActive)

        // Activate Session 2, advance 45s + notifyActivity() + 45s (90s from Session 1's hold).
        await controller.notifyActivity()
        let s2IdleArmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(s2IdleArmed, "Expected idle timer armed for Session 2")

        clock.advance(byMs: 45_000)
        await controller.notifyActivity()
        let s2IdleRearmed = await waitUntil { clock.pendingWaiterCount == 1 }
        XCTAssertTrue(s2IdleRearmed, "Expected idle timer rearmed for Session 2 at 45s")

        clock.advance(byMs: 45_000)
        await settleAsyncTasks()

        // Session 2 MUST remain active (Session 1's stale 90s hold watchdog must NOT fire).
        let s2At90s = await controller.customerState
        if case .active(let activeId, _) = s2At90s {
            XCTAssertEqual(activeId, s2, "Session 2 must remain active at 90s from Session 1's hold")
        } else {
            XCTFail("Expected Session 2 to remain active, got \(s2At90s)")
        }

        // Also verify that if an associate logout was deferred while hold was active,
        // explicit endSession(.completed) consumes the deferred logout instead of prebooting Session 3.
        await controller.setHoldTeardown(true)
        let s2HoldArmed = await waitUntil {
            clock.pendingWaiterCount == 2 && controller.currentSnapshot.isHoldActive
        }
        XCTAssertTrue(s2HoldArmed)

        await controller.requestAssociateLogout()
        if case .active = await controller.associateState {
            // Deferred while held.
        } else {
            XCTFail("Expected associate logout to be deferred while hold is active")
        }

        await controller.endSession(.completed)
        let loggedOut = await waitUntil {
            let assoc = await controller.associateState
            let cust = await controller.customerState
            return assoc == .loggedOut && cust == .unmounted && clock.pendingWaiterCount == 0
        }
        XCTAssertTrue(loggedOut, "Expected deferred logout to execute upon explicit endSession without prebooting Session 3")
        XCTAssertEqual(auth.logoutReasons, ["manual_logout"])
        XCTAssertFalse(controller.currentSnapshot.isHoldActive)
    }

    func testThirdStrikeCrashWhileDrainingRevokesTokensAndNeverResurrects() async throws {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        await controller.reportRuntimeCrash(reason: "crash_1")
        await controller.reportRuntimeCrash(reason: "crash_2")

        // Activate customer session, then clock out associate mid-checkout -> `.draining`.
        await controller.notifyActivity()
        await controller.handleShiftClockedOut()
        let drainingState = await controller.associateState
        if case .draining = drainingState {
            // ok
        } else {
            return XCTFail("Expected .draining after mid-checkout clock-out, got \(drainingState)")
        }

        // 3rd-strike crash trips `.laneClosed` while `.draining`.
        await controller.reportRuntimeCrash(reason: "crash_3_while_draining")

        let afterCrashAssoc = await controller.associateState
        let afterCrashCust = await controller.customerState
        XCTAssertEqual(afterCrashAssoc, .laneClosed(reason: "crash_3_while_draining"))
        XCTAssertEqual(afterCrashCust, .unmounted)
        XCTAssertEqual(auth.logoutReasons, ["shift_clocked_out_after_crash"])
        XCTAssertTrue(host.events.contains("showLaneClosed:crash_3_while_draining"))
        XCTAssertFalse(host.events.contains("showLogin"))
        XCTAssertEqual(clock.pendingWaiterCount, 0)

        // Recovering from `.laneClosed` must transition to `.loggedOut` + login screen (never resurrect `.active`).
        await controller.recoverFromLaneClosed()
        let afterRecoveryAssoc = await controller.associateState
        let afterRecoveryCust = await controller.customerState
        XCTAssertEqual(afterRecoveryAssoc, .loggedOut)
        XCTAssertEqual(afterRecoveryCust, .unmounted)
        XCTAssertTrue(host.events.contains("showLogin"))
    }

    func testThirdStrikeCrashWithPendingDeferredLogoutRevokesTokensAndNeverResurrects() async throws {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        await controller.reportRuntimeCrash(reason: "crash_1")
        await controller.reportRuntimeCrash(reason: "crash_2")

        // Activate customer session, engage EMV hold, and defer offline fail-closed logout.
        await controller.notifyActivity()
        await controller.setHoldTeardown(true)
        let holdArmed = await waitUntil {
            clock.pendingWaiterCount == 2 && controller.currentSnapshot.isHoldActive
        }
        XCTAssertTrue(holdArmed, "Expected idle timer and hold watchdog to be armed")

        await controller.handleOfflineFailClosed()
        if case .active = await controller.associateState {
            // Deferred in pendingDeferredLogout while hold is active.
        } else {
            return XCTFail("Expected associate to remain .active while hold is engaged")
        }

        // 3rd-strike crash trips `.laneClosed` while `pendingDeferredLogout` is set.
        await controller.reportRuntimeCrash(reason: "crash_3_with_deferred_logout")

        let afterCrashAssoc = await controller.associateState
        let afterCrashCust = await controller.customerState
        XCTAssertEqual(afterCrashAssoc, .laneClosed(reason: "crash_3_with_deferred_logout"))
        XCTAssertEqual(afterCrashCust, .unmounted)
        XCTAssertEqual(auth.logoutReasons, ["offline_fail_closed"])
        XCTAssertTrue(telemetry.metrics.contains { $0.name == KioskMetricName.timeclockOfflineLogout.rawValue })
        XCTAssertTrue(host.events.contains("showLaneClosed:crash_3_with_deferred_logout"))
        XCTAssertFalse(host.events.contains("showLogin"))
        XCTAssertEqual(clock.pendingWaiterCount, 0)

        // Recovering from `.laneClosed` must transition to `.loggedOut` + login screen (never resurrect `.active`).
        await controller.recoverFromLaneClosed()
        let afterRecoveryAssoc = await controller.associateState
        let afterRecoveryCust = await controller.customerState
        XCTAssertEqual(afterRecoveryAssoc, .loggedOut)
        XCTAssertEqual(afterRecoveryCust, .unmounted)
        XCTAssertTrue(host.events.contains("showLogin"))
    }

    func testLogoutTriggerWhileAlreadyLaneClosedRevokesTokensOnceAndNeverResurrects() async throws {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        await controller.reportRuntimeCrash(reason: "crash_1")
        await controller.reportRuntimeCrash(reason: "crash_2")
        await controller.reportRuntimeCrash(reason: "crash_3")

        let laneClosedState = await controller.associateState
        XCTAssertEqual(laneClosedState, .laneClosed(reason: "crash_3"))
        XCTAssertTrue(auth.logoutReasons.isEmpty)

        // Associate clocks out while lane is already closed -> revoke once, preserve `.laneClosed`.
        await controller.handleShiftClockedOut()
        await controller.handleOfflineFailClosed()
        let stillLaneClosed = await controller.associateState
        XCTAssertEqual(stillLaneClosed, .laneClosed(reason: "crash_3"))
        XCTAssertEqual(auth.logoutReasons, ["shift_clocked_out"])
        XCTAssertFalse(host.events.contains("showLogin"))

        // Recovering from `.laneClosed` must transition to `.loggedOut` + login screen.
        await controller.recoverFromLaneClosed()
        let afterRecoveryAssoc = await controller.associateState
        let afterRecoveryCust = await controller.customerState
        XCTAssertEqual(afterRecoveryAssoc, .loggedOut)
        XCTAssertEqual(afterRecoveryCust, .unmounted)
        XCTAssertTrue(host.events.contains("showLogin"))
    }

    // MARK: - Anchored Absolute-Deadline Timer TOCTOU Tests

    func testTeardownHoldWatchdogUsesAbsoluteDeadlineAndDoesNotOvershootOnImmediateAdvance() async {
        let clock = TestMonotonicClock(initialMs: 290_000)
        let telemetry = LifecycleTelemetryRecorder()
        let expiredCount = LockedBox<Int>(0)

        let hold = TeardownHoldController(
            maxHoldDurationMs: 90_000,
            clock: clock,
            telemetry: telemetry,
            onWatchdogExpired: {
                expiredCount.withLock { $0 += 1 }
            }
        )

        // Activate hold and advance immediately BEFORE the unstructured watchdog Task registers
        // its sleeper on `clock`, reproducing the exact TOCTOU interleaving window.
        hold.setHold(true)
        clock.advance(byMs: 89_999) // now = 379_999 (1 ms before exact deadline 380_000)

        let registered = await waitUntil { clock.pendingWaiterCount >= 1 }
        XCTAssertTrue(registered, "Watchdog sleeper must register at exact deadline 380_000 even after pre-registration clock advance")
        XCTAssertTrue(clock.recordedAbsoluteDeadlinesMs.contains(380_000))
        XCTAssertTrue(hold.isHeld, "Watchdog must not fire 1 ms before deadline")
        XCTAssertEqual(expiredCount.read(), 0)

        // Advancing the final 1 ms must fire the watchdog without any overshoot.
        clock.advance(byMs: 1) // now = 380_000
        let fired = await waitUntil { expiredCount.read() == 1 && !hold.isHeld }
        XCTAssertTrue(fired, "Watchdog must fire at exact anchored deadline 380_000")
        XCTAssertEqual(expiredCount.read(), 1)
    }

    func testIdleAndDrainTimersUseAbsoluteDeadlinesWithoutTOCTOUOvershoot() async throws {
        let clock = TestMonotonicClock(initialMs: 10_000)
        let auth = MockAuthController()
        let net = MockNetworkController()
        let host = MockRuntimeHost()
        let sanitizer = MockSanitizer()
        let crashStore = InMemoryCrashStore()
        let telemetry = LifecycleTelemetryRecorder()

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: net,
            runtimeHost: host,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        await controller.notifyActivity()

        // 1. Verify idle timer uses absolute deadline (10_000 + 60_000 = 70_000) and does not
        // overshoot when clock advances immediately before sleeper registration.
        clock.advance(byMs: 59_999) // now = 69_999
        let idleRegistered = await waitUntil { clock.recordedAbsoluteDeadlinesMs.contains(70_000) }
        XCTAssertTrue(idleRegistered)
        let customerBeforeIdle = await controller.customerState
        if case .active = customerBeforeIdle {
            // expected
        } else {
            XCTFail("Customer session should still be active 1 ms before idle deadline, got \(customerBeforeIdle)")
        }

        clock.advance(byMs: 1) // now = 70_000
        let idleMetricEmitted = await waitUntil {
            telemetry.metrics.contains { $0.name == KioskMetricName.sessionIdleTimeout.rawValue }
        }
        XCTAssertTrue(idleMetricEmitted, "Idle timer should fire at exact deadline 70_000")

        let nextReady = await waitUntil {
            if case .ready = await controller.customerState { return true }
            return false
        }
        XCTAssertTrue(nextReady, "Next customer session should become ready after idle teardown")

        // 2. Start a fresh customer session and verify drain timer uses absolute deadline
        // (70_000 + 300_000 = 370_000) without TOCTOU overshoot on immediate advance.
        await controller.notifyActivity()
        await controller.handleShiftClockedOut()
        // Keep idle timer from firing while testing drain cap boundary.
        clock.advance(byMs: 49_999) // now = 119_999
        let drainRegistered = await waitUntil { clock.recordedAbsoluteDeadlinesMs.contains(370_000) }
        XCTAssertTrue(drainRegistered, "Drain timer must register at exact anchored deadline 370_000")
        for _ in 0..<5 {
            await controller.notifyActivity()
            clock.advance(byMs: 50_000)
        }
        // Now at 369_999 ms (1 ms before exact 370_000 ms drain deadline).
        await settleAsyncTasks()
        let associateBeforeCap = await controller.associateState
        if case .draining = associateBeforeCap {
            // expected
        } else {
            XCTFail("Associate should still be draining 1 ms before drain deadline, got \(associateBeforeCap)")
        }

        clock.advance(byMs: 1) // now = 370_000
        let drainedOut = await waitUntil {
            await controller.associateState == .loggedOut
        }
        XCTAssertTrue(drainedOut, "Drain timer must expire at exact anchored deadline 370_000")
    }
}

private final class ConditionGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen: Bool = false

    func reset() {
        condition.lock()
        isOpen = false
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeoutSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        condition.lock()
        defer { condition.unlock() }
        while !isOpen {
            if !condition.wait(until: deadline) {
                break
            }
        }
    }
}

private final class GatedTeardownRuntimeHost: CustomerRuntimeHost, Sendable {
    private struct State: Sendable {
        var events: [String] = []
        var gateArmed: Bool = false
        var blockedSessionId: String?
        var waitingForBlock: CheckedContinuation<String, Never>?
        var released: Bool = false
    }

    private let state = LockedBox(State())
    private let releaseGate = ConditionGate()

    var events: [String] { state.read { $0.events } }

    func armTeardownGate() {
        releaseGate.reset()
        state.withLock { box in
            box.gateArmed = true
            box.blockedSessionId = nil
            box.released = false
        }
    }

    func waitUntilTeardownBlocked() async -> String {
        await withCheckedContinuation { cont in
            let alreadyBlocked: String? = state.withLock { box in
                if let sessionId = box.blockedSessionId {
                    return sessionId
                }
                box.waitingForBlock = cont
                return nil
            }
            if let alreadyBlocked {
                cont.resume(returning: alreadyBlocked)
            }
        }
    }

    func releaseTeardownGate() {
        state.withLock { box in
            box.gateArmed = false
            box.released = true
        }
        releaseGate.open()
    }

    @MainActor func preboot(sessionId: String) async throws {
        state.withLock { $0.events.append("preboot:\(sessionId)") }
    }

    @MainActor func mountReadySurface(sessionId: String) {
        state.withLock { $0.events.append("mountReady:\(sessionId)") }
    }

    @MainActor func maskCustomerView() {
        state.withLock { $0.events.append("maskCustomerView") }
    }

    @MainActor func teardownNonBlocking(sessionId: String, reason: String) {
        let shouldBlock: Bool = state.withLock { box in
            box.events.append("teardown:\(sessionId):\(reason)")
            guard box.gateArmed else { return false }
            box.gateArmed = false
            return true
        }
        if shouldBlock {
            let waiter: CheckedContinuation<String, Never>? = state.withLock { box in
                box.blockedSessionId = sessionId
                let w = box.waitingForBlock
                box.waitingForBlock = nil
                return w
            }
            waiter?.resume(returning: sessionId)
            releaseGate.wait(timeoutSeconds: 10)
        }
    }

    @MainActor func showLoginScreen(errorMessage: String?) {
        state.withLock { $0.events.append("showLogin") }
    }

    @MainActor func showLaneClosedScreen(reason: String) {
        state.withLock { $0.events.append("showLaneClosed:\(reason)") }
    }
}

private final class GatedPrebootRuntimeHost: CustomerRuntimeHost, Sendable {
    private struct State: Sendable {
        var events: [String] = []
        var gateArmed: Bool = false
        var blockedSessionId: String?
        var waitingForBlock: CheckedContinuation<String, Never>?
        var releaseContinuation: CheckedContinuation<Void, Never>?
    }

    private let state = LockedBox(State())

    var events: [String] { state.read { $0.events } }

    func armPrebootGate() {
        state.withLock { $0.gateArmed = true }
    }

    func waitUntilPrebootBlocked() async -> String {
        await withCheckedContinuation { cont in
            let alreadyBlocked: String? = state.withLock { box in
                if let sessionId = box.blockedSessionId {
                    return sessionId
                }
                box.waitingForBlock = cont
                return nil
            }
            if let alreadyBlocked {
                cont.resume(returning: alreadyBlocked)
            }
        }
    }

    func releasePrebootGate() {
        let cont: CheckedContinuation<Void, Never>? = state.withLock { box in
            box.gateArmed = false
            let c = box.releaseContinuation
            box.releaseContinuation = nil
            return c
        }
        cont?.resume()
    }

    @MainActor func preboot(sessionId: String) async throws {
        let shouldBlock: Bool = state.withLock { box in
            box.events.append("preboot:\(sessionId)")
            return box.gateArmed
        }
        if shouldBlock {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let waiter: CheckedContinuation<String, Never>? = state.withLock { box in
                    box.blockedSessionId = sessionId
                    box.releaseContinuation = cont
                    let w = box.waitingForBlock
                    box.waitingForBlock = nil
                    return w
                }
                waiter?.resume(returning: sessionId)
            }
        }
    }

    @MainActor func mountReadySurface(sessionId: String) {
        state.withLock { $0.events.append("mountReady:\(sessionId)") }
    }

    @MainActor func maskCustomerView() {
        state.withLock { $0.events.append("maskCustomerView") }
    }

    @MainActor func teardownNonBlocking(sessionId: String, reason: String) {
        state.withLock { $0.events.append("teardown:\(sessionId):\(reason)") }
    }

    @MainActor func showLoginScreen(errorMessage: String?) {
        state.withLock { $0.events.append("showLogin") }
    }

    @MainActor func showLaneClosedScreen(reason: String) {
        state.withLock { $0.events.append("showLaneClosed:\(reason)") }
    }
}

private final class GatedLogoutAuthController: AssociateAuthControlling, Sendable {
    private struct State: Sendable {
        var gateArmed: Bool = false
        var isBlocked: Bool = false
        var waitingForBlock: CheckedContinuation<Void, Never>?
        var releaseContinuation: CheckedContinuation<Void, Never>?
    }

    private let state = LockedBox(State())
    private let profile = AssociateProfile(
        associateId: "assoc-42",
        displayName: "Jane Doe",
        roles: ["cashier"],
        permissions: ["checkout"],
        storeId: "store-1"
    )

    func armLogoutGate() {
        state.withLock { $0.gateArmed = true }
    }

    func waitUntilLogoutBlocked() async {
        await withCheckedContinuation { cont in
            let alreadyBlocked: Bool = state.withLock { box in
                if box.isBlocked {
                    return true
                }
                box.waitingForBlock = cont
                return false
            }
            if alreadyBlocked {
                cont.resume()
            }
        }
    }

    func releaseLogoutGate() {
        let cont: CheckedContinuation<Void, Never>? = state.withLock { box in
            box.gateArmed = false
            let c = box.releaseContinuation
            box.releaseContinuation = nil
            return c
        }
        cont?.resume()
    }

    func validAccessToken() async throws -> String { "access-token" }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "refreshed-token" }
    func beginInteractiveLogin() async throws -> AssociateProfile { profile }
    func performBootTokenSweep() async {}
    func drainPendingRevocationIfOnline() async {}

    func logoutAndRevoke(reason: String) async {
        let shouldBlock = state.read { $0.gateArmed }
        if shouldBlock {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let waiter: CheckedContinuation<Void, Never>? = state.withLock { box in
                    box.isBlocked = true
                    box.releaseContinuation = cont
                    let w = box.waitingForBlock
                    box.waitingForBlock = nil
                    return w
                }
                waiter?.resume()
            }
        }
    }
}
