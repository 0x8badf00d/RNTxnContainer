import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskNetworking
import KioskLifecycle
import E2ETestSupport

private final class FixedTokenProvider: AccessTokenProvider, @unchecked Sendable {
    func validAccessToken() async throws -> String { "e2e-internal-access-token" }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "e2e-internal-access-token" }
}

final class FEAT04_GracefulMidCheckoutDrainTier1Tests: XCTestCase {

    private func makeLoggedInLifecycle(
        clock: FakeMonotonicClock,
        telemetry: RecordingTelemetrySink,
        runtimeHost: FakeCustomerRuntimeHost,
        airship: FakeAirshipBridge,
        tokenStore: InMemoryTokenStore,
        transport: ScriptedHTTPTransport
    ) async throws -> KioskLifecycleController {
        let presenter = FakeOAuthWebViewPresenter()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-drain-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "drain-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "drain-code")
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
        return controller
    }

    func test_T1_FEAT04_01_ClockedOutDuringReadyLogsAssociateOutImmediately() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let telemetry = RecordingTelemetrySink()
        let runtimeHost = FakeCustomerRuntimeHost()
        let airship = FakeAirshipBridge()
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()

        let lifecycle = try await makeLoggedInLifecycle(
            clock: clock,
            telemetry: telemetry,
            runtimeHost: runtimeHost,
            airship: airship,
            tokenStore: tokenStore,
            transport: transport
        )

        await lifecycle.handleShiftClockedOut()

        let assocState = await lifecycle.associateState
        XCTAssertEqual(assocState, .loggedOut)
        XCTAssertGreaterThanOrEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertFalse(telemetry.containsEvent(named: "kiosk.timeclock.drain_started"))
        let showedLogin = runtimeHost.events.contains {
            if case .showLoginScreen = $0 { return true }
            return false
        }
        XCTAssertTrue(showedLogin)
    }

    func test_T1_FEAT04_02_ClockedOutDuringActiveCheckoutEntersDrainingWith5mDeadline() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 2_000_000)
        let telemetry = RecordingTelemetrySink()
        let runtimeHost = FakeCustomerRuntimeHost()
        let airship = FakeAirshipBridge()
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()

        let lifecycle = try await makeLoggedInLifecycle(
            clock: clock,
            telemetry: telemetry,
            runtimeHost: runtimeHost,
            airship: airship,
            tokenStore: tokenStore,
            transport: transport
        )

        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()

        let assocState = await lifecycle.associateState
        let custState = await lifecycle.customerState

        guard case let .draining(_, deadlineMs) = assocState else {
            return XCTFail("Expected associateState to be .draining, got \(assocState)")
        }
        XCTAssertEqual(deadlineMs, clock.nowMonotonicMs + 300_000)

        guard case .active = custState else {
            return XCTFail("Expected customerState to remain .active during drain, got \(custState)")
        }
        XCTAssertTrue(telemetry.containsEvent(named: "kiosk.timeclock.drain_started"))
    }

    func test_T1_FEAT04_03_InternalAPICallsStampActiveAssociateStateHeaderDuringNormalCheckout() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: FixedTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/cart"))
        let req = HTTPRequest(url: url, method: "GET")
        let response = try await engine.execute(req, sessionId: "sess-active-hdr")
        XCTAssertEqual(response.statusCode, 200)

        let recorded = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").first)
        XCTAssertEqual(
            ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: recorded.headers),
            "ACTIVE"
        )
    }

    func test_T1_FEAT04_04_InternalAPICallsStampDrainingAssociateStateHeaderDuringDrain() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: FixedTokenProvider(),
            associateStateHeaderProvider: { .draining },
            telemetry: telemetry
        )

        let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/checkout"))
        let req = HTTPRequest(url: url, method: "POST", body: Data("{}".utf8))
        let response = try await engine.execute(req, sessionId: "sess-drain-hdr")
        XCTAssertEqual(response.statusCode, 200)

        let recorded = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").first)
        XCTAssertEqual(
            ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: recorded.headers),
            "DRAINING"
        )
    }

    func test_T1_FEAT04_05_CustomerResetDuringDrainingLogsAssociateOutWithoutPrebootingNextHost() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 3_000_000)
        let telemetry = RecordingTelemetrySink()
        let runtimeHost = FakeCustomerRuntimeHost()
        let airship = FakeAirshipBridge()
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()

        let lifecycle = try await makeLoggedInLifecycle(
            clock: clock,
            telemetry: telemetry,
            runtimeHost: runtimeHost,
            airship: airship,
            tokenStore: tokenStore,
            transport: transport
        )

        let prebootCountBeforeDrain = runtimeHost.prebootedSessionIds.count
        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()
        await lifecycle.endSession(.completed)

        let assocState = await lifecycle.associateState
        XCTAssertEqual(assocState, .loggedOut)
        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertEqual(airship.resetAssociateCallCount, 1)
        XCTAssertEqual(runtimeHost.prebootedSessionIds.count, prebootCountBeforeDrain)
        let showedLogin = runtimeHost.events.contains {
            if case .showLoginScreen = $0 { return true }
            return false
        }
        XCTAssertTrue(showedLogin)
    }

    func test_T1_FEAT04_06_MaxDrainDurationCapForcesLogoutAfterFiveMinutes() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 4_000_000)
        let telemetry = RecordingTelemetrySink()
        let runtimeHost = FakeCustomerRuntimeHost()
        let airship = FakeAirshipBridge()
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()

        let lifecycle = try await makeLoggedInLifecycle(
            clock: clock,
            telemetry: telemetry,
            runtimeHost: runtimeHost,
            airship: airship,
            tokenStore: tokenStore,
            transport: transport
        )

        await lifecycle.notifyActivity()
        await lifecycle.handleShiftClockedOut()

        _ = await clock.waitForPendingWaiters(atLeast: 2)
        for _ in 0..<5 {
            await clock.advanceAndYield(byMs: 50_000, yields: 12)
            await lifecycle.notifyActivity()
        }
        await clock.advanceAndYield(byMs: 50_000, yields: 32)

        let assocState = await lifecycle.associateState
        XCTAssertEqual(assocState, .loggedOut)
        XCTAssertGreaterThanOrEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertTrue(telemetry.containsEvent(named: "kiosk.timeclock.drain_expired"))
    }
}
