import Foundation
import XCTest
@testable import KioskCore
@testable import KioskLifecycle

/// Tier-5 White-Box Adversarial Regression & Coverage Tests for `KioskLifecycle`:
/// - BUG-3: In-flight customer HTTP cancellation on logout & crash during `.booting`
/// - BUG-4: Mid-session VoiceOver toggle dynamically reschedules active idle timer
/// - IOS-4: `evaluateBootCrashBreaker()` transitions lifecycle state to `.laneClosed`
/// - Re-entrant cancellation inside `KioskHost.addTeardownListener` callbacks
final class Tier5AdversarialLifecycleTests: XCTestCase {

    // MARK: - Local Test Doubles

    private final class DeterministicClock: MonotonicClock, Sendable {
        private struct Waiter: Sendable {
            let id: UUID
            let deadlineMs: Int64
            let continuation: CheckedContinuation<Void, Error>
        }

        private struct State: Sendable {
            var nowMs: Int64
            var bootSessionId: String
            var waiters: [Waiter] = []
            var deadlinesMs: [Int64] = []
        }

        private let state: LockedBox<State>

        init(initialMs: Int64 = 1_000, bootSessionId: String = "tier5-boot") {
            self.state = LockedBox(State(nowMs: initialMs, bootSessionId: bootSessionId))
        }

        var bootSessionId: String { state.read(\.bootSessionId) }
        var nowMonotonicMs: Int64 { state.read(\.nowMs) }
        var nowContinuousMonotonicMs: Int64 { state.read(\.nowMs) }
        var recordedDeadlinesMs: [Int64] { state.read(\.deadlinesMs) }

        func sleep(milliseconds: Int64) async throws {
            try await sleep(untilMonotonicMs: nowMonotonicMs + milliseconds)
        }

        func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
            try Task.checkCancellation()
            let waiterId = UUID()
            enum Outcome { case cancelled, immediate, suspended }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let outcome: Outcome = state.withLock { s in
                        s.deadlinesMs.append(deadlineMs)
                        if Task.isCancelled { return .cancelled }
                        if deadlineMs <= s.nowMs { return .immediate }
                        s.waiters.append(Waiter(id: waiterId, deadlineMs: deadlineMs, continuation: cont))
                        return .suspended
                    }
                    switch outcome {
                    case .cancelled:
                        cont.resume(throwing: CancellationError())
                    case .immediate:
                        cont.resume()
                    case .suspended:
                        break
                    }
                }
            } onCancel: {
                let removed = state.withLock { s -> Waiter? in
                    guard let idx = s.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                    return s.waiters.remove(at: idx)
                }
                removed?.continuation.resume(throwing: CancellationError())
            }
        }

        func advance(byMs delta: Int64) {
            let expired: [Waiter] = state.withLock { s in
                s.nowMs += delta
                let now = s.nowMs
                let ready = s.waiters.filter { $0.deadlineMs <= now }
                s.waiters.removeAll { $0.deadlineMs <= now }
                return ready
            }
            for w in expired {
                w.continuation.resume()
            }
        }
    }

    private final class InMemoryCrashStore: CrashRecordStore, Sendable {
        private let recordsBox = LockedBox<[CrashRecord]>([])

        func loadCrashRecords() throws -> [CrashRecord] { recordsBox.read() }
        func saveCrashRecords(_ records: [CrashRecord]) throws { recordsBox.write(records) }
        func clearCrashRecords() throws { recordsBox.write([]) }
    }

    private actor StubAuthController: AssociateAuthControlling {
        private(set) var logoutReasons: [String] = []
        private let profile: AssociateProfile

        init(profile: AssociateProfile = AssociateProfile(
            associateId: "assoc-t5",
            displayName: "Tier Five",
            roles: ["cashier"],
            permissions: ["pos.checkout"],
            storeId: "S500"
        )) {
            self.profile = profile
        }

        func beginInteractiveLogin() async throws -> AssociateProfile { profile }
        func logoutAndRevoke(reason: String) async { logoutReasons.append(reason) }
        func performBootTokenSweep() async {}
        func drainPendingRevocationIfOnline() async {}
        func validAccessToken() async throws -> String { "access-t5" }
        func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "access-t5-2" }
    }

    private actor AsyncBarrier {
        private var arrivedCont: CheckedContinuation<Void, Never>?
        private var releaseCont: CheckedContinuation<Void, Never>?
        private var arrived = false
        private var released = false

        func arriveAndWait() async {
            arrived = true
            arrivedCont?.resume()
            arrivedCont = nil
            if released { return }
            await withCheckedContinuation { releaseCont = $0 }
        }

        func waitUntilArrived() async {
            if arrived { return }
            await withCheckedContinuation { arrivedCont = $0 }
        }

        func release() {
            released = true
            releaseCont?.resume()
            releaseCont = nil
        }
    }

    @MainActor
    private final class ScriptedRuntimeHost: CustomerRuntimeHost {
        var prebootBarrier: AsyncBarrier?
        var prebootedSessionIds: [String] = []
        var laneClosedReasons: [String] = []
        var loginScreenShownCount = 0

        func preboot(sessionId: String) async throws {
            prebootedSessionIds.append(sessionId)
            if let barrier = prebootBarrier {
                await barrier.arriveAndWait()
            }
        }

        func mountReadySurface(sessionId: String) {}
        func maskCustomerView() {}
        func teardownNonBlocking(sessionId: String, reason: String) {}
        func showLoginScreen(errorMessage: String?) { loginScreenShownCount += 1 }
        func showLaneClosedScreen(reason: String) { laneClosedReasons.append(reason) }
    }

    @MainActor
    private final class ToggleableOSSanitizer: OSSanitizer {
        var isScreenReaderActive: Bool = false
        private var observer: (@Sendable (Bool) -> Void)?

        func installGlobalInputSanitization() {}
        func dismissKeyboardAndSanitize() {}
        func clearClipboard() {}
        func stopSpeechSynthesis() {}
        func showPrivacyShield() {}
        func hidePrivacyShield() {}

        func observeScreenReaderChanges(
            _ handler: @escaping @Sendable (Bool) -> Void
        ) -> any KioskCancellable {
            observer = handler
            return AnyKioskCancellable { }
        }

        func simulateScreenReaderToggle(_ active: Bool) {
            isScreenReaderActive = active
            observer?(active)
        }
    }

    private final class RecordingNetworkController: CustomerSessionNetworkController, Sendable {
        private struct State: Sendable {
            var activeSessionIds: [String?] = []
            var cancelledSessionIds: [String] = []
            var associateHeaders: [AssociateStateHeader] = []
        }

        private let state = LockedBox(State())

        var cancelledSessionIds: [String] { state.read(\.cancelledSessionIds) }
        var activeSessionIds: [String?] { state.read(\.activeSessionIds) }

        func updateActiveCustomerSessionId(_ sessionId: String?) {
            state.withLock { $0.activeSessionIds.append(sessionId) }
        }

        func cancelAllCustomerRequests(forSessionId sessionId: String) {
            state.withLock { $0.cancelledSessionIds.append(sessionId) }
        }

        func updateAssociateStateHeader(_ stateValue: AssociateStateHeader) {
            state.withLock { $0.associateHeaders.append(stateValue) }
        }
    }

    private func makeConfig(
        hardIdleTimeoutMs: Int64 = 10_000,
        screenReaderMultiplier: Double = 2.5
    ) -> KioskHostConfig {
        KioskHostConfig(
            pfed: KioskHostConfig.PFedConfig(
                issuerUrl: URL(string: "https://idp.example.com")!,
                authorizationEndpoint: URL(string: "https://idp.example.com/as/authorization.oauth2")!,
                tokenEndpoint: URL(string: "https://idp.example.com/as/token.oauth2")!,
                revocationEndpoint: URL(string: "https://idp.example.com/as/revoke_token.oauth2")!,
                clientId: "kiosk-client",
                redirectUri: URL(string: "kioskapp://callback")!,
                scopes: ["openid", "profile"]
            ),
            timeclock: KioskHostConfig.TimeclockConfig(
                statusEndpointUrl: URL(string: "https://timeclock.example.com/v1/status")!
            ),
            network: KioskHostConfig.NetworkConfig(
                allowedInternalDomains: ["api.internal.example.com"],
                allowedPublicAssetDomains: ["cdn.example.com"]
            ),
            customerSession: KioskHostConfig.CustomerSessionConfig(
                hardIdleTimeoutMs: hardIdleTimeoutMs,
                screenReaderMultiplier: screenReaderMultiplier,
                maxHoldDurationMs: 90_000
            ),
            device: KioskDeviceConfig(
                storeId: "S500",
                kioskId: "K1",
                terminalId: "T1",
                environment: .prod
            )
        )
    }

    // MARK: - BUG-3: Cancel In-Flight HTTP Requests on Logout & Crash During `.booting`

    func testAssociateLogoutDuringBootingCancelsInFlightCustomerHTTPRequests() async throws {
        let clock = DeterministicClock()
        let crashStore = InMemoryCrashStore()
        let auth = StubAuthController()
        let network = RecordingNetworkController()
        let barrier = AsyncBarrier()

        let (runtimeHost, sanitizer) = await MainActor.run {
            let host = ScriptedRuntimeHost()
            host.prebootBarrier = barrier
            return (host, ToggleableOSSanitizer())
        }

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: network,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        let loginTask = Task {
            try await controller.startAssociateLogin()
        }

        await barrier.waitUntilArrived()

        let snapshotDuringBoot = controller.currentSnapshot
        guard case .booting(let bootingSessionId) = snapshotDuringBoot.customerState else {
            XCTFail("Expected customerState to be .booting, got \(snapshotDuringBoot.customerState)")
            await barrier.release()
            return
        }

        await controller.requestAssociateLogout()
        await barrier.release()
        _ = try? await loginTask.value

        XCTAssertTrue(
            network.cancelledSessionIds.contains(bootingSessionId),
            "Logout during .booting must cancel in-flight HTTP requests for \(bootingSessionId)"
        )
        XCTAssertEqual(controller.currentSnapshot.associateState, .loggedOut)
    }

    func testRuntimeCrashDuringBootingCancelsInFlightCustomerHTTPRequests() async throws {
        let clock = DeterministicClock()
        let crashStore = InMemoryCrashStore()
        let auth = StubAuthController()
        let network = RecordingNetworkController()
        let barrier = AsyncBarrier()

        let (runtimeHost, sanitizer) = await MainActor.run {
            let host = ScriptedRuntimeHost()
            host.prebootBarrier = barrier
            return (host, ToggleableOSSanitizer())
        }

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            networkController: network,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        let loginTask = Task {
            try await controller.startAssociateLogin()
        }

        await barrier.waitUntilArrived()

        guard case .booting(let bootingSessionId) = controller.currentSnapshot.customerState else {
            XCTFail("Expected customerState to be .booting")
            await barrier.release()
            return
        }

        await MainActor.run { runtimeHost.prebootBarrier = nil }
        await controller.reportRuntimeCrash(reason: "js_bundle_crash_during_boot")
        await barrier.release()
        _ = try? await loginTask.value

        XCTAssertTrue(
            network.cancelledSessionIds.contains(bootingSessionId),
            "Runtime crash during .booting must cancel in-flight HTTP requests for \(bootingSessionId)"
        )
    }

    // MARK: - BUG-4: Mid-Session VoiceOver Toggle Reschedules Active Idle Timer

    func testMidSessionVoiceOverToggleOnAndOffReschedulesActiveIdleTimerWithoutNotifyActivity() async throws {
        let clock = DeterministicClock(initialMs: 1_000)
        let crashStore = InMemoryCrashStore()
        let auth = StubAuthController()

        let (runtimeHost, sanitizer) = await MainActor.run {
            (ScriptedRuntimeHost(), ToggleableOSSanitizer())
        }

        let controller = KioskLifecycleController(
            config: makeConfig(hardIdleTimeoutMs: 10_000, screenReaderMultiplier: 2.5),
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await controller.startAssociateLogin()
        guard case .ready(let firstSessionId) = controller.currentSnapshot.customerState else {
            return XCTFail("Expected .ready state after login")
        }

        // Activate session at T=1_000 with VoiceOver OFF -> initial deadline 11_000.
        await controller.notifyActivity()
        guard case .active(let activeId, _) = controller.currentSnapshot.customerState else {
            return XCTFail("Expected .active state")
        }
        XCTAssertEqual(activeId, firstSessionId)

        // Advance to T=6_000 (5s elapsed), then toggle VoiceOver ON with NO notifyActivity().
        clock.advance(byMs: 5_000)
        await MainActor.run {
            sanitizer.simulateScreenReaderToggle(true)
        }

        // Wait for async rescheduling task on actor to register the new 2.5x deadline (6_000 + 25_000 = 31_000).
        for _ in 0..<50 {
            if clock.recordedDeadlinesMs.contains(31_000) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(
            clock.recordedDeadlinesMs.contains(31_000),
            "Expected rescheduled 2.5x deadline 31_000, recorded: \(clock.recordedDeadlinesMs)"
        )

        // Advance past original 11_000 deadline to T=20_000 -> session MUST still be active!
        clock.advance(byMs: 14_000)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(
            controller.currentSnapshot.activeCustomerSessionId,
            firstSessionId,
            "Session must NOT expire at original 1x timeout after VoiceOver was toggled ON mid-session"
        )

        // Now toggle VoiceOver OFF at T=20_000 -> reschedules to 1x (20_000 + 10_000 = 30_000).
        await MainActor.run {
            sanitizer.simulateScreenReaderToggle(false)
        }
        for _ in 0..<50 {
            if clock.recordedDeadlinesMs.contains(30_000) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(
            clock.recordedDeadlinesMs.contains(30_000),
            "Expected rescheduled 1x deadline 30_000 after VoiceOver toggled OFF, recorded: \(clock.recordedDeadlinesMs)"
        )

        // Advance to T=30_000 -> session MUST now expire and recover to a new READY session.
        clock.advance(byMs: 10_000)
        for _ in 0..<50 {
            if case .ready(let nextId) = controller.currentSnapshot.customerState, nextId != firstSessionId {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        if case .ready(let nextId) = controller.currentSnapshot.customerState {
            XCTAssertNotEqual(nextId, firstSessionId)
        } else {
            XCTFail("Expected session to time out at rescheduled 1x deadline 30_000, got \(controller.currentSnapshot.customerState)")
        }
    }

    // MARK: - IOS-4: Boot Crash Circuit Breaker Evaluation Transitions Lifecycle State to `.laneClosed`

    func testEvaluateBootCrashBreakerTransitionsToLaneClosedBlocksLoginAndEnablesSignOut() async throws {
        let clock = DeterministicClock(initialMs: 10_000)
        let crashStore = InMemoryCrashStore()
        // Pre-populate 3 crashes within the 30s window to simulate persisted crash loop across relaunch.
        let persistedBreaker = CrashCircuitBreaker(
            config: makeConfig().customerSession,
            store: crashStore,
            clock: clock
        )
        _ = persistedBreaker.recordCrash(reason: "crash-1")
        _ = persistedBreaker.recordCrash(reason: "crash-2")
        let tripped = persistedBreaker.recordCrash(reason: "crash-3")
        XCTAssertTrue(tripped)

        let auth = StubAuthController()
        let (runtimeHost, sanitizer) = await MainActor.run {
            (ScriptedRuntimeHost(), ToggleableOSSanitizer())
        }

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        let enteredLaneClosed = await controller.evaluateBootCrashBreaker(
            reason: "crash_circuit_breaker_tripped"
        )
        XCTAssertTrue(enteredLaneClosed)
        XCTAssertEqual(
            controller.currentSnapshot.associateState,
            .laneClosed(reason: "crash_circuit_breaker_tripped")
        )
        let shownReasons = await MainActor.run { runtimeHost.laneClosedReasons }
        XCTAssertEqual(shownReasons, ["crash_circuit_breaker_tripped"])

        // Login must be blocked by the .laneClosed guard.
        do {
            try await controller.startAssociateLogin()
            XCTFail("Expected startAssociateLogin() to throw KioskLifecycleError.laneClosed")
        } catch let error as KioskLifecycleError {
            XCTAssertEqual(error, .laneClosed(reason: "crash_circuit_breaker_tripped"))
        }

        // Associate recovery from cold-boot LANE_CLOSED resets the breaker and routes to the login screen.
        await controller.recoverFromLaneClosed()
        XCTAssertEqual(controller.currentSnapshot.associateState, .loggedOut)
        let loginCount = await MainActor.run { runtimeHost.loginScreenShownCount }
        XCTAssertEqual(loginCount, 1)

        // Subsequent associate login now succeeds cleanly.
        try await controller.startAssociateLogin()
        if case .active(let profile) = controller.currentSnapshot.associateState {
            XCTAssertEqual(profile.associateId, "assoc-t5")
        } else {
            XCTFail("Expected .active state after recovery + login")
        }
    }

    func testEvaluateBootCrashBreakerReturnsFalseWhenNotTripped() async {
        let clock = DeterministicClock(initialMs: 10_000)
        let crashStore = InMemoryCrashStore()
        let auth = StubAuthController()
        let (runtimeHost, sanitizer) = await MainActor.run {
            (ScriptedRuntimeHost(), ToggleableOSSanitizer())
        }

        let controller = KioskLifecycleController(
            config: makeConfig(),
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        let enteredLaneClosed = await controller.evaluateBootCrashBreaker()
        XCTAssertFalse(enteredLaneClosed)
        XCTAssertEqual(controller.currentSnapshot.associateState, .loggedOut)
    }

    // MARK: - KioskHost.addTeardownListener Re-Entrant Cancellation

    func testKioskHostTeardownListenerReentrantSelfAndPeerCancellationDoesNotDeadlockOrSkipSnapshot() {
        KioskHost.shared.removeAllTeardownListeners()
        defer { KioskHost.shared.removeAllTeardownListeners() }

        let invokedBox = LockedBox<[String]>([])
        let token1Box = LockedBox<(any KioskCancellable)?>(nil)
        let token2Box = LockedBox<(any KioskCancellable)?>(nil)

        let token1 = KioskHost.addTeardownListener {
            invokedBox.withLock { $0.append("listener-1") }
            // Re-entrantly cancel self AND peer listener2 from inside teardown callback.
            token1Box.read()?.cancel()
            token2Box.read()?.cancel()
        }
        let token2 = KioskHost.addTeardownListener {
            invokedBox.withLock { $0.append("listener-2") }
        }
        let token3 = KioskHost.addTeardownListener {
            invokedBox.withLock { $0.append("listener-3") }
        }
        token1Box.write(token1)
        token2Box.write(token2)

        // First dispatch: snapshot already captured all 3 listeners, so all 3 execute without deadlocking.
        KioskHost.shared.invokeTeardownListenersSnapshot()
        XCTAssertEqual(invokedBox.read(), ["listener-1", "listener-2", "listener-3"])

        // Second dispatch: listener-1 and listener-2 were cancelled; only listener-3 runs.
        invokedBox.write([])
        KioskHost.shared.invokeTeardownListenersSnapshot()
        XCTAssertEqual(invokedBox.read(), ["listener-3"])

        token3.cancel()
        invokedBox.write([])
        KioskHost.shared.invokeTeardownListenersSnapshot()
        XCTAssertTrue(invokedBox.read().isEmpty)
    }
}
