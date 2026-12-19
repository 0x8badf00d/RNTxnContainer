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

private final class RecordingShiftDelegate: LifecycleShiftDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _clockedOutCount = 0
    private var _offlineFailClosedCount = 0
    private var _unrecoverableAuthFailureCount = 0

    var clockedOutCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _clockedOutCount
    }

    var offlineFailClosedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _offlineFailClosedCount
    }

    var unrecoverableAuthFailureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _unrecoverableAuthFailureCount
    }

    private func incrementClockedOut() {
        lock.lock()
        _clockedOutCount += 1
        lock.unlock()
    }

    private func incrementOfflineFailClosed() {
        lock.lock()
        _offlineFailClosedCount += 1
        lock.unlock()
    }

    private func incrementUnrecoverableAuthFailure() {
        lock.lock()
        _unrecoverableAuthFailureCount += 1
        lock.unlock()
    }

    func handleShiftClockedOut() async {
        incrementClockedOut()
    }

    func handleOfflineFailClosed() async {
        incrementOfflineFailClosed()
    }

    func handleUnrecoverableAuthFailure() async {
        incrementUnrecoverableAuthFailure()
    }
}

final class Tier2TimeclockDrainBVA_FEAT03_FEAT04Tests: XCTestCase {

    // MARK: - FEAT-03: Shift Sync Debounce, 5m Poll, 5s Retry, 15m Offline Fail-Closed

    func test_T2_FEAT03_01_ShiftSyncDebounceWindowCoalescesAt1999msAndAllowsAt2000ms() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: tokenManager,
            airship: airship,
            clock: clock
        )

        // First trigger fires immediately
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests(withPathContaining: "shift/status").count, 1)

        // At +1_999ms (strictly inside 2_000ms debounce window): coalesced, zero new HTTP calls
        clock.advance(byMs: 1_999)
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            1,
            "Trigger at 1_999ms must be coalesced inside 2_000ms debounce window"
        )

        // At +1ms more (exact 2_000ms boundary): allowed, fires second HTTP call
        clock.advance(byMs: 1)
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            2,
            "Trigger at exact 2_000ms boundary must execute a new shift status check"
        )
    }

    func test_T2_FEAT03_02_PeriodicPollBoundaryDoesNotFireAt299999msAndFiresAt300000ms() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: tokenManager,
            airship: airship,
            clock: clock
        )

        await coordinator.start(for: E2EConfigFactory.makeAssociateProfile())
        _ = await clock.waitForPendingWaiters(atLeast: 1)
        let initialCount = transport.requests(withPathContaining: "shift/status").count

        // At 299_999ms: periodic 5m poll must NOT have fired yet
        await clock.advanceAndYield(byMs: 299_999)
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            initialCount,
            "5-minute poll must not fire at 299_999ms"
        )

        // At +1ms (300_000ms): periodic poll fires
        await clock.advanceAndYield(byMs: 1)
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            initialCount + 1,
            "5-minute poll must fire at exact 300_000ms boundary"
        )

        await coordinator.stop()
    }

    func test_T2_FEAT03_03_NetworkErrorRetriesOnceAt5000msAndNotAt4999ms() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let config = E2EConfigFactory.makeConfig()

        // First call fails with network error; second (retry) succeeds
        transport.enqueueError(
            ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("transient"),
            matching: { $0.url.path.contains("shift/status") }
        )
        transport.enqueue(matching: { $0.url.path.contains("shift/status") }) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: tokenManager,
            airship: airship,
            clock: clock
        )

        let checkTask = Task {
            await coordinator.triggerCheck(.airshipPush)
        }

        // Wait for the 5_000ms retry sleep to be scheduled
        let waited = await clock.waitForPendingWaiters(atLeast: 1)
        XCTAssertTrue(waited)
        XCTAssertEqual(transport.requests(withPathContaining: "shift/status").count, 1)

        // At 4_999ms: retry must NOT have fired yet
        await clock.advanceAndYield(byMs: 4_999)
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            1,
            "Network error retry must not fire at 4_999ms"
        )

        // At +1ms (5_000ms): single retry fires
        await clock.advanceAndYield(byMs: 1)
        await checkTask.value
        XCTAssertEqual(
            transport.requests(withPathContaining: "shift/status").count,
            2,
            "Network error must retry exactly once at 5_000ms"
        )
    }

    func test_T2_FEAT03_04_OfflineFailClosedDoesNotTriggerAt899999msAndTriggersAt900000ms() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let delegate = RecordingShiftDelegate()
        let config = E2EConfigFactory.makeConfig(
            timeclock: E2EConfigFactory.makeTimeclockConfig(
                debounceWindowMs: 0,
                networkRetryDelayMs: 0
            )
        )

        // First call succeeds to anchor lastVerifiedMonotonicMs = 1_000_000
        transport.enqueue(matching: { $0.url.path.contains("shift/status") }) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        // Subsequent calls fail offline
        transport.registerRoute(pathContains: "shift/status") { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("store_offline")
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: tokenManager,
            airship: airship,
            clock: clock,
            delegate: delegate
        )

        await coordinator.triggerCheck(.postLogin)
        XCTAssertEqual(delegate.offlineFailClosedCount, 0)

        // Advance to 899_999ms (1ms before 15m offline threshold)
        clock.advance(byMs: 899_999)
        await coordinator.triggerCheck(.periodicPoll)
        XCTAssertEqual(
            delegate.offlineFailClosedCount,
            0,
            "Offline fail-closed must NOT trigger at 899_999ms"
        )

        // Advance strictly +1ms to exact 900_000ms offline boundary
        clock.advance(byMs: 1)
        await coordinator.triggerCheck(.periodicPoll)
        XCTAssertEqual(
            delegate.offlineFailClosedCount,
            1,
            "Offline fail-closed MUST trigger at exact 900_000ms monotonic offline duration"
        )
    }

    func test_T2_FEAT03_05_MalformedTimeclockPayloadTreatedAsSyncFailureNotClockedIn() async {
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeTimeclockConfig()
        let client = TimeclockHTTPClient(config: config, transport: transport)

        let malformedBodies = [
            #"{"status":"ON_BREAK_UNKNOWN"}"#,
            #"{"associateId":"assoc-10042"}"#,
            #"{}"#,
            #""#,
            #"{"status":"CLOCKED_IN""#,
        ]

        for raw in malformedBodies {
            transport.enqueue(matching: { $0.url.path.contains("shift/status") }) { req in
                ScriptedHTTPTransport.response(
                    for: req,
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(raw.utf8)
                )
            }

            do {
                _ = try await client.fetchShiftStatus(accessToken: "valid-token")
                XCTFail("Malformed timeclock payload must throw, not decode as CLOCKED_IN: \(raw)")
            } catch {
                XCTAssertFalse(
                    error is ScriptedHTTPTransport.ScriptedTransportError,
                    "Expected decode/validation error for malformed payload \(raw), got transport error: \(error)"
                )
                XCTAssertFalse(String(describing: error).isEmpty)
            }
        }
    }

    // MARK: - FEAT-04: Graceful Mid-Checkout Drain & X-Kiosk-Associate-State

    private func makeLifecycleHarness(
        clock: FakeMonotonicClock,
        transport: ScriptedHTTPTransport,
        store: InMemoryTokenStore = InMemoryTokenStore(),
        presenter: FakeOAuthWebViewPresenter = FakeOAuthWebViewPresenter(),
        airship: FakeAirshipBridge = FakeAirshipBridge(),
        runtimeHost: FakeCustomerRuntimeHost = FakeCustomerRuntimeHost(),
        sanitizer: FakeOSSanitizer = FakeOSSanitizer(),
        crashStore: InMemoryCrashRecordStore = InMemoryCrashRecordStore(),
        telemetry: RecordingTelemetrySink = RecordingTelemetrySink()
    ) -> (KioskLifecycleController, CustomerNetworkPolicyEngine, KioskHostConfig) {
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())
        let idToken = E2EConfigFactory.makeAssociateIDToken()
        presenter.scriptSuccess(authorizationCode: "auth-code-drain")

        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: E2EConfigFactory.makeAccessTokenJWT(),
                refreshToken: "rt-drain-001",
                idToken: idToken,
                expiresInSec: 3600
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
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
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        return (lifecycle, networkEngine, config)
    }

    func test_T2_FEAT04_01_DrainCapDoesNotForceLogoutAt299999msAndForcesLogoutAt300000ms() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        let (lifecycle, _, _) = makeLifecycleHarness(clock: clock, transport: transport)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity() // READY -> ACTIVE

        await lifecycle.handleShiftClockedOut() // Enters DRAINING with 300_000ms cap

        // Keep customer active (prevent 60s idle kill switch) up to 299_999ms
        for _ in 0..<5 {
            await clock.advanceAndYield(byMs: 50_000)
            await lifecycle.notifyActivity()
        }
        // Now at 250_000ms elapsed; advance 49_999ms -> 299_999ms total
        await clock.advanceAndYield(byMs: 49_999)

        let stateAt299999 = await lifecycle.associateState
        if case .draining = stateAt299999 {
            // Still draining at 299_999ms
        } else {
            XCTFail("Expected .draining at 299_999ms, got \(stateAt299999)")
        }

        // Advance +1ms -> exact 300_000ms drain cap forces logout
        await clock.advanceAndYield(byMs: 1)
        let stateAt300000 = await lifecycle.associateState
        XCTAssertEqual(stateAt300000, .loggedOut, "Drain cap must force associate logout at 300_000ms")
    }

    func test_T2_FEAT04_02_ClockedOutDuringReadyLogsOutImmediatelyWithoutDraining() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        let store = InMemoryTokenStore()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        let (lifecycle, _, _) = makeLifecycleHarness(clock: clock, transport: transport, store: store)

        try await lifecycle.startAssociateLogin()
        // Remain in READY (no customer interaction)
        await lifecycle.handleShiftClockedOut()
        await clock.advanceAndYield(byMs: 10)

        let assocState = await lifecycle.associateState
        XCTAssertEqual(assocState, .loggedOut, "CLOCKED_OUT in READY must log out immediately without draining")
        XCTAssertNil(store.currentTokens)
    }

    func test_T2_FEAT04_03_DrainingLogoutOnCustomerResetDoesNotPrebootNextRuntime() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        let runtimeHost = FakeCustomerRuntimeHost()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        let (lifecycle, _, _) = makeLifecycleHarness(
            clock: clock,
            transport: transport,
            runtimeHost: runtimeHost
        )

        try await lifecycle.startAssociateLogin()
        let prebootsBeforeEnd = runtimeHost.prebootedSessionIds.count
        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()

        // Customer finishes checkout -> associate logs out; must NOT pre-boot a next customer runtime
        await lifecycle.endSession(.completed)
        await clock.advanceAndYield(byMs: 50)

        let assocState = await lifecycle.associateState
        XCTAssertEqual(assocState, .loggedOut)
        XCTAssertEqual(
            runtimeHost.prebootedSessionIds.count,
            prebootsBeforeEnd,
            "Draining logout on customer reset must NOT pre-boot another RCTHost"
        )
    }

    func test_T2_FEAT04_04_RepeatedClockedOutDuringDrainDoesNotResetDrainDeadline() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        let (lifecycle, _, _) = makeLifecycleHarness(clock: clock, transport: transport)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        await lifecycle.handleShiftClockedOut()
        guard case .draining(_, let initialDeadline) = await lifecycle.associateState else {
            return XCTFail("Expected .draining state after first CLOCKED_OUT")
        }

        // Advance 40_000ms, keep customer active, send another CLOCKED_OUT
        await clock.advanceAndYield(byMs: 40_000)
        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()

        guard case .draining(_, let secondDeadline) = await lifecycle.associateState else {
            return XCTFail("Expected .draining state after repeated CLOCKED_OUT")
        }
        XCTAssertEqual(
            secondDeadline,
            initialDeadline,
            "Repeated CLOCKED_OUT during drain must NOT extend or reset the original drain deadline"
        )
    }

    func test_T2_FEAT04_05_AssociateStateHeaderFlipsActiveToDrainingOnlyOnInternalDomains() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"ok":true}"#)
        }
        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, headers: ["Content-Type": "image/png"], body: Data([0x89, 0x50]))
        }

        let (lifecycle, networkEngine, _) = makeLifecycleHarness(clock: clock, transport: transport)
        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        let internalURL = URL(string: "https://api.internal.kiosk.example.com/v1/cart")!
        let cdnURL = URL(string: "https://cdn.public.kiosk.example.com/img/sku.png")!

        // While ACTIVE: internal gets ACTIVE, public CDN gets neither Auth nor Associate-State
        _ = try await networkEngine.execute(HTTPRequest(url: internalURL, method: "GET"))
        _ = try await networkEngine.execute(HTTPRequest(url: cdnURL, method: "GET"))

        let firstInternal = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").last)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: firstInternal.headers), "ACTIVE")

        let firstCdn = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").last)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: firstCdn.headers))

        // Flip to DRAINING
        await lifecycle.handleShiftClockedOut()
        _ = try await networkEngine.execute(HTTPRequest(url: internalURL, method: "GET"))
        _ = try await networkEngine.execute(HTTPRequest(url: cdnURL, method: "GET"))

        let secondInternal = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").last)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: secondInternal.headers), "DRAINING")

        let secondCdn = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").last)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: secondCdn.headers))
    }

    func test_T2_FEAT04_06_DrainExpiryDeferredByActiveEMVHoldUntilHoldEndsOrWatchdogFires() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let transport = ScriptedHTTPTransport()
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        let (lifecycle, _, _) = makeLifecycleHarness(clock: clock, transport: transport)

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()

        // Advance to 290_000ms (10s before drain cap), then engage EMV PIN pad hold
        for _ in 0..<5 {
            await clock.advanceAndYield(byMs: 50_000)
            await lifecycle.notifyActivity()
        }
        await clock.advanceAndYield(byMs: 40_000) // 290_000ms total
        await lifecycle.setHoldTeardown(true)

        // Advance past the 300_000ms drain deadline (by +20_000ms -> 310_000ms total, 20s into 90s hold)
        await clock.advanceAndYield(byMs: 20_000)
        let stateDuringHold = await lifecycle.associateState
        if case .loggedOut = stateDuringHold {
            XCTFail("Drain expiry must be deferred while EMV hold is active")
        }

        // Release hold -> deferred drain logout fires immediately
        await lifecycle.setHoldTeardown(false)
        await clock.advanceAndYield(byMs: 50)
        let stateAfterRelease = await lifecycle.associateState
        XCTAssertEqual(stateAfterRelease, .loggedOut)
    }
}
