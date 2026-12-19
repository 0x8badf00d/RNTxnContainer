import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskTimeclock
import KioskNetworking
import KioskLifecycle
import E2ETestSupport

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }
    func increment() {
        lock.lock()
        _count += 1
        lock.unlock()
    }
}

private final class LockedCancellableBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: (any KioskCancellable)?
    func set(_ value: any KioskCancellable) {
        lock.lock()
        handle = value
        lock.unlock()
    }
    func cancel() {
        lock.lock()
        let h = handle
        lock.unlock()
        h?.cancel()
    }
}

final class Tier2LifecycleHardwareCrashBVA_FEAT09_FEAT11_FEAT12Tests: XCTestCase {

    private func makeLifecycleStack(
        clock: FakeMonotonicClock,
        sanitizer: FakeOSSanitizer = FakeOSSanitizer(),
        runtimeHost: FakeCustomerRuntimeHost = FakeCustomerRuntimeHost(),
        crashStore: InMemoryCrashRecordStore = InMemoryCrashRecordStore(),
        telemetry: RecordingTelemetrySink = RecordingTelemetrySink()
    ) -> KioskLifecycleController {
        let store = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        presenter.scriptSuccess(authorizationCode: "code-lifecycle-bva")
        let idToken = E2EConfigFactory.makeAssociateIDToken()
        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: E2EConfigFactory.makeAccessTokenJWT(),
                refreshToken: "rt-lifecycle-bva",
                idToken: idToken,
                expiresInSec: 3600
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        transport.registerRoute(pathContains: "revoke_token") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            telemetry: telemetry
        )
        return KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )
    }

    // MARK: - FEAT-09: Monotonic Idle Kill Switch (60s / VoiceOver 150s / READY paused / Reset)

    func test_T2_FEAT09_01_IdleTimerDoesNotFireAt59999msAndFiresAt60000ms() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let runtimeHost = FakeCustomerRuntimeHost()
        let lifecycle = makeLifecycleStack(clock: clock, runtimeHost: runtimeHost)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity() // READY -> ACTIVE

        guard case .active(let firstSessionId, _) = await lifecycle.customerState else {
            return XCTFail("Expected ACTIVE customer state after notifyActivity()")
        }

        // At 59_999ms: still ACTIVE, zero teardowns
        await clock.advanceAndYield(byMs: 59_999)
        if case .active(let sid, _) = await lifecycle.customerState {
            XCTAssertEqual(sid, firstSessionId)
        } else {
            XCTFail("Idle timer must NOT fire at 59_999ms")
        }
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 0)

        // At +1ms (exact 60_000ms): idle kill switch fires and tears down retiring session
        await clock.advanceAndYield(byMs: 1)
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertEqual(runtimeHost.tornDownSessions.first?.sessionId, firstSessionId)
    }

    func test_T2_FEAT09_02_VoiceOverExtendedIdleTimerDoesNotFireAt149999msAndFiresAt150000ms() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let sanitizer = FakeOSSanitizer(isScreenReaderActive: true)
        let runtimeHost = FakeCustomerRuntimeHost()
        let lifecycle = makeLifecycleStack(clock: clock, sanitizer: sanitizer, runtimeHost: runtimeHost)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        guard case .active(let firstSessionId, _) = await lifecycle.customerState else {
            return XCTFail("Expected ACTIVE customer state")
        }

        // At 149_999ms (2.5x * 60_000 - 1ms): still ACTIVE
        await clock.advanceAndYield(byMs: 149_999)
        if case .active(let sid, _) = await lifecycle.customerState {
            XCTAssertEqual(sid, firstSessionId)
        } else {
            XCTFail("VoiceOver extended idle timer must NOT fire at 149_999ms")
        }
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 0)

        // At +1ms (exact 150_000ms): fires
        await clock.advanceAndYield(byMs: 1)
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertEqual(runtimeHost.tornDownSessions.first?.sessionId, firstSessionId)
    }

    func test_T2_FEAT09_03_ReadyStateIdleTimerStaysPausedBeyond60000ms() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let runtimeHost = FakeCustomerRuntimeHost()
        let lifecycle = makeLifecycleStack(clock: clock, runtimeHost: runtimeHost)

        try await lifecycle.startAssociateLogin()
        guard case .ready(let readySessionId) = await lifecycle.customerState else {
            return XCTFail("Expected READY state after login")
        }

        // Advance well beyond 60_000ms (e.g., 180_000ms) while in READY -> must stay READY with zero teardowns
        await clock.advanceAndYield(byMs: 180_000)
        XCTAssertEqual(await lifecycle.customerState, .ready(sessionId: readySessionId))
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 0)
    }

    func test_T2_FEAT09_04_NotifyActivityAt59999msResetsFull60000msIdleWindow() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let runtimeHost = FakeCustomerRuntimeHost()
        let lifecycle = makeLifecycleStack(clock: clock, runtimeHost: runtimeHost)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()
        guard case .active(let sessionId, _) = await lifecycle.customerState else {
            return XCTFail("Expected ACTIVE state")
        }

        // Advance 59_999ms, then touch/scan -> resets full 60_000ms window
        await clock.advanceAndYield(byMs: 59_999)
        await lifecycle.notifyActivity()

        // Advance another 59_999ms -> still ACTIVE
        await clock.advanceAndYield(byMs: 59_999)
        if case .active(let sid, _) = await lifecycle.customerState {
            XCTAssertEqual(sid, sessionId)
        } else {
            XCTFail("Session must remain ACTIVE 59_999ms after notifyActivity() reset")
        }
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 0)

        // +1ms -> now fires at 60_000ms after the last activity
        await clock.advanceAndYield(byMs: 1)
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 1)
    }

    // MARK: - FEAT-11: TeardownHoldController 90s Watchdog & TeardownListener Snapshot Safety

    func test_T2_FEAT11_01_HoldWatchdogDoesNotExpireAt89999msAndExpiresAt90000ms() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let expiredCount = AtomicCounter()
        let hold = TeardownHoldController(
            maxHoldDurationMs: 90_000,
            clock: clock,
            onWatchdogExpired: { expiredCount.increment() }
        )

        await hold.setHold(true)
        XCTAssertTrue(await hold.isHeld)

        // At 89_999ms: still held, watchdog not expired
        await clock.advanceAndYield(byMs: 89_999)
        XCTAssertTrue(await hold.isHeld, "Hold watchdog must NOT expire at 89_999ms")
        XCTAssertEqual(expiredCount.count, 0)

        // At +1ms (exact 90_000ms): watchdog expires unconditionally
        await clock.advanceAndYield(byMs: 1)
        XCTAssertFalse(await hold.isHeld, "Hold watchdog MUST expire at 90_000ms")
        XCTAssertEqual(expiredCount.count, 1)
    }

    func test_T2_FEAT11_02_RepeatedSetHoldTeardownTrueIsIdempotentAndNonExtendable() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let expiredCount = AtomicCounter()
        let hold = TeardownHoldController(
            maxHoldDurationMs: 90_000,
            clock: clock,
            onWatchdogExpired: { expiredCount.increment() }
        )

        await hold.setHold(true)
        let initialStart = await hold.holdStartedMonotonicMs
        XCTAssertEqual(initialStart, 1_000_000)

        // Advance 50_000ms and call setHold(true) again -> must NOT reset start time or extend deadline
        await clock.advanceAndYield(byMs: 50_000)
        await hold.setHold(true)
        XCTAssertEqual(await hold.holdStartedMonotonicMs, initialStart, "Repeated setHold(true) must preserve holdStartedMonotonicMs")

        // Advance remaining 39_999ms (89_999ms total) -> still held
        await clock.advanceAndYield(byMs: 39_999)
        XCTAssertTrue(await hold.isHeld)
        XCTAssertEqual(expiredCount.count, 0)

        // +1ms (exact 90_000ms from FIRST setHold(true)) -> expires
        await clock.advanceAndYield(byMs: 1)
        XCTAssertFalse(await hold.isHeld)
        XCTAssertEqual(expiredCount.count, 1)
    }

    func test_T2_FEAT11_03_SetHoldTeardownFalseWhenNotHeldIsSafeNoOp() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let expiredCount = AtomicCounter()
        let hold = TeardownHoldController(
            maxHoldDurationMs: 90_000,
            clock: clock,
            onWatchdogExpired: { expiredCount.increment() }
        )

        XCTAssertFalse(await hold.isHeld)
        await hold.setHold(false)
        await hold.setHold(false)
        XCTAssertFalse(await hold.isHeld)
        XCTAssertNil(await hold.holdStartedMonotonicMs)
        XCTAssertEqual(expiredCount.count, 0)
    }

    func test_T2_FEAT11_04_CancelledTeardownListenerIsNotInvokedOnReset() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let lifecycle = makeLifecycleStack(clock: clock)
        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        let cancelledListenerCalls = AtomicCounter()
        let activeListenerCalls = AtomicCounter()

        let handleToCancel = await lifecycle.addTeardownListener {
            cancelledListenerCalls.increment()
        }
        let activeHandle = await lifecycle.addTeardownListener {
            activeListenerCalls.increment()
        }
        defer { activeHandle.cancel() }

        handleToCancel.cancel()
        handleToCancel.cancel() // Idempotent cancel

        await lifecycle.endSession(.completed)
        XCTAssertEqual(cancelledListenerCalls.count, 0, "Cancelled teardown listener must not be invoked on reset")
        XCTAssertEqual(activeListenerCalls.count, 1, "Active teardown listener must be invoked exactly once on reset")
    }

    func test_T2_FEAT11_05_TeardownListenerReentrancyMutationDuringCallbackIsSnapshotSafe() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let lifecycle = makeLifecycleStack(clock: clock)
        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        let listener1Calls = AtomicCounter()
        let listener2Calls = AtomicCounter()
        let handle2Box = LockedCancellableBox()

        let handle1 = await lifecycle.addTeardownListener {
            listener1Calls.increment()
            // Re-entrantly cancel listener2 while teardown listeners are being invoked
            handle2Box.cancel()
        }
        let handle2 = await lifecycle.addTeardownListener {
            listener2Calls.increment()
        }
        handle2Box.set(handle2)
        defer { handle1.cancel() }

        // Must complete cleanly without deadlock or crash under snapshot iteration
        await lifecycle.endSession(.canceled)
        XCTAssertEqual(listener1Calls.count, 1)
        XCTAssertEqual(
            listener2Calls.count,
            1,
            "Snapshot-safe fan-out must invoke existing listener 2 exactly once"
        )
    }

    // MARK: - FEAT-12: Reboot-Safe Crash Circuit Breaker (3-in-30s & 60s Healthy Auto-Clear)

    func test_T2_FEAT12_01_CrashCircuitBreakerTripsAtThirdCrashWithin30000msNotAtSecond() {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeCustomerSessionConfig()
        let breaker = CrashCircuitBreaker(config: config, store: store, clock: clock)

        XCTAssertFalse(breaker.recordCrash(reason: "js_fatal_1"))
        XCTAssertFalse(breaker.isTripped())

        clock.advance(byMs: 10_000)
        XCTAssertFalse(breaker.recordCrash(reason: "js_fatal_2"))
        XCTAssertFalse(breaker.isTripped(), "Circuit breaker must NOT trip on 2nd crash")

        // 3rd crash at +20_000ms (total span 30_000ms inclusive) -> trips!
        clock.advance(byMs: 20_000)
        XCTAssertTrue(breaker.recordCrash(reason: "js_fatal_3"), "Circuit breaker MUST trip on 3rd crash within 30_000ms")
        XCTAssertTrue(breaker.isTripped())
    }

    func test_T2_FEAT12_02_CrashOutside30001msWindowEvictsOldStrikeAndDoesNotTrip() {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeCustomerSessionConfig()
        let breaker = CrashCircuitBreaker(config: config, store: store, clock: clock)

        XCTAssertFalse(breaker.recordCrash(reason: "strike_1"))
        clock.advance(byMs: 10_000)
        XCTAssertFalse(breaker.recordCrash(reason: "strike_2"))

        // Advance so strike_1 is 30_001ms old (outside 30_000ms sliding window)
        clock.advance(byMs: 20_001)
        XCTAssertFalse(
            breaker.recordCrash(reason: "strike_3_after_eviction"),
            "Strike older than 30_000ms must be evicted so 3rd crash does NOT trip breaker"
        )
        XCTAssertFalse(breaker.isTripped())
    }

    func test_T2_FEAT12_03_CrashBreakerPersistsAcrossRebootAndAutoClearsAt60000msNot59999ms() {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000, bootSessionId: "boot-1")
        let store = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeCustomerSessionConfig()

        // First boot records 2 crashes
        let breakerBoot1 = CrashCircuitBreaker(config: config, store: store, clock: clock)
        XCTAssertFalse(breakerBoot1.recordCrash(reason: "crash_1"))
        clock.advance(byMs: 5_000)
        XCTAssertFalse(breakerBoot1.recordCrash(reason: "crash_2"))

        // Simulate OS reboot (new bootSessionId and lower monotonic uptime)
        clock.simulateReboot(newBootSessionId: "boot-2", resetUptimeTo: 2_000)

        // New breaker instance reads persisted records across reboot; 3rd crash trips immediately
        let breakerBoot2 = CrashCircuitBreaker(config: config, store: store, clock: clock)
        XCTAssertTrue(
            breakerBoot2.recordCrash(reason: "crash_3_post_reboot"),
            "Persisted crash history must survive reboot and trip on 3rd strike"
        )
        XCTAssertTrue(breakerBoot2.isTripped())

        // Reset manually by associate, record 1 crash, verify healthy auto-clear boundary (59_999ms vs 60_000ms)
        breakerBoot2.resetManually()
        XCTAssertFalse(breakerBoot2.isTripped())
        XCTAssertFalse(breakerBoot2.recordCrash(reason: "post_recovery_strike_1"))

        // 59_999ms healthy session is NOT enough to auto-clear
        clock.advance(byMs: 59_999)
        breakerBoot2.markHealthySessionCompleted()
        XCTAssertEqual(store.storedRecords.count, 1, "Crash record must not clear before 60_000ms healthy duration")

        // At 60_000ms healthy session -> markHealthySessionCompleted clears crash records
        clock.advance(byMs: 1)
        breakerBoot2.markHealthySessionCompleted()
        XCTAssertTrue(store.storedRecords.isEmpty, "Crash breaker must auto-clear after 60_000ms healthy session")
    }
}
