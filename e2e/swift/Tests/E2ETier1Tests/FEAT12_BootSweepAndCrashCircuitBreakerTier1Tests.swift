import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskLifecycle
import E2ETestSupport

final class FEAT12_BootSweepAndCrashCircuitBreakerTier1Tests: XCTestCase {

    func test_T1_FEAT12_01_BootSweepMovesOrphanedRefreshTokenToPendingRevocationAndClearsClipboard() async throws {
        let clock = FakeMonotonicClock()
        let orphanedTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "orphan-access-token",
            refreshToken: "orphan-rt-1",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: orphanedTokens)
        let sanitizer = FakeOSSanitizer()
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        let bootSweep = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: sanitizer,
            transport: transport
        )

        let result = await bootSweep.performBootSweep()

        XCTAssertTrue(result.hadOrphanedSession)
        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertEqual(tokenStore.currentPendingRevocationToken, "orphan-rt-1")
        XCTAssertGreaterThanOrEqual(sanitizer.clearClipboardCount, 1)
    }

    func test_T1_FEAT12_02_CrashCircuitBreakerTripsAtThreeCrashesIn30sAndPersistsToStore() {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000, bootSessionId: "boot-1")
        let crashStore = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeCustomerSessionConfig()

        let breaker = CrashCircuitBreaker(
            config: config,
            store: crashStore,
            clock: clock
        )

        XCTAssertFalse(breaker.recordCrash(reason: "js_fatal_1"))
        XCTAssertFalse(breaker.isTripped())

        clock.advance(byMs: 10_000)
        XCTAssertFalse(breaker.recordCrash(reason: "js_fatal_2"))
        XCTAssertFalse(breaker.isTripped())

        clock.advance(byMs: 10_000)
        XCTAssertTrue(breaker.recordCrash(reason: "js_fatal_3"))
        XCTAssertTrue(breaker.isTripped())
        XCTAssertEqual(crashStore.storedRecords.count, 3)

        // New instance sharing persisted store still sees tripped state across relaunch
        let relaunchedBreaker = CrashCircuitBreaker(
            config: config,
            store: crashStore,
            clock: clock
        )
        XCTAssertTrue(relaunchedBreaker.isTripped())

        relaunchedBreaker.resetManually()
        XCTAssertFalse(relaunchedBreaker.isTripped())
        XCTAssertTrue(crashStore.storedRecords.isEmpty)
    }

    func test_T1_FEAT12_03_CrashCircuitBreakerAutoClearsAfter60sHealthySessionAndShowsLaneClosedOnTrip() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000, bootSessionId: "boot-2")
        let crashStore = InMemoryCrashRecordStore()
        let sessionConfig = E2EConfigFactory.makeCustomerSessionConfig()

        let breaker = CrashCircuitBreaker(
            config: sessionConfig,
            store: crashStore,
            clock: clock
        )

        _ = breaker.recordCrash(reason: "transient_1")
        _ = breaker.recordCrash(reason: "transient_2")
        XCTAssertEqual(crashStore.storedRecords.count, 2)

        clock.advance(byMs: sessionConfig.healthyResetDurationMs)
        breaker.markHealthySessionCompleted()
        XCTAssertTrue(crashStore.storedRecords.isEmpty)
        XCTAssertFalse(breaker.isTripped())

        // Now trigger 3 crashes within 30s on KioskLifecycleController -> .laneClosed + showLaneClosedScreen
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-cb-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "cb-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "cb-code")
        transport.enqueueResponse(forPathContaining: "/as/token.oauth2", statusCode: 200, body: tokenPayload)
        transport.registerRoute(pathContains: "/as/revoke_token.oauth2") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let auth = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        let controller = KioskLifecycleController(
            config: config,
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()

        for strike in 1...3 {
            await controller.reportRuntimeCrash(reason: "fatal_js_strike_\(strike)")
            clock.advance(byMs: 5_000)
        }

        let assocState = await controller.associateState
        guard case .laneClosed = assocState else {
            return XCTFail("Expected associateState to be .laneClosed after 3 crashes in 30s, got \(assocState)")
        }
        XCTAssertNotNil(runtimeHost.lastLaneClosedReason)
        XCTAssertTrue(telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_tripped"))
    }
}
