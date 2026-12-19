import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskLifecycle
import E2ETestSupport

final class FEAT02_RevocationAndShiftHandoffTier1Tests: XCTestCase {

    func test_T1_FEAT02_01_OnlineLogoutRevokesRefreshTokenAtPFedEndpoint() async throws {
        let clock = FakeMonotonicClock()
        let initialTokens = E2EConfigFactory.makeOAuthTokens(
            refreshToken: "e2e-refresh-online-01",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.enqueueResponse(
            forPathContaining: "/as/revoke_token.oauth2",
            statusCode: 200,
            body: Data()
        )

        let controller = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        await controller.logoutAndRevoke(reason: "manual")

        let revokeRequests = transport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeRequests.count, 1)
        XCTAssertEqual(revokeRequests[0].method.uppercased(), "POST")
        let body = String(data: revokeRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("e2e-refresh-online-01"))
        XCTAssertTrue(body.contains(config.pfed.clientId))
        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertNil(tokenStore.currentPendingRevocationToken)
    }

    func test_T1_FEAT02_02_OfflineLogoutQueuesSinglePendingRevocationTokenAndWipesActiveTokens() async throws {
        let clock = FakeMonotonicClock()
        let initialTokens = E2EConfigFactory.makeOAuthTokens(
            refreshToken: "e2e-refresh-token-v1",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.enqueueError(
            ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline"),
            matching: { $0.url.path.contains("/as/revoke_token.oauth2") }
        )

        let controller = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        await controller.logoutAndRevoke(reason: "offline_logout")

        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertEqual(tokenStore.currentPendingRevocationToken, "e2e-refresh-token-v1")
        XCTAssertEqual(airship.resetAssociateCallCount, 1)
    }

    func test_T1_FEAT02_03_PendingRevocationQueueFlushesOnReconnectAndClearsSlot() async throws {
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()
        let queue = PendingRevocationQueue(tokenStore: tokenStore)

        transport.enqueueResponse(
            forPathContaining: "/as/revoke_token.oauth2",
            statusCode: 200,
            body: Data()
        )

        queue.enqueue("offline-rt-1")
        XCTAssertEqual(tokenStore.currentPendingRevocationToken, "offline-rt-1")

        let flushed = await queue.flushIfPresent(config: config.pfed, transport: transport)
        XCTAssertTrue(flushed)

        let revokeRequests = transport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeRequests.count, 1)
        let body = String(data: revokeRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("offline-rt-1"))
        XCTAssertNil(tokenStore.currentPendingRevocationToken)
    }

    func test_T1_FEAT02_04_PendingRevocationQueueStrictlyEnforcesMaxOneSlot() {
        let tokenStore = InMemoryTokenStore()
        let queue = PendingRevocationQueue(tokenStore: tokenStore)

        queue.enqueue("rt-1")
        queue.enqueue("rt-2")

        XCTAssertEqual(tokenStore.currentPendingRevocationToken, "rt-2")
        XCTAssertEqual(
            tokenStore.snapshotAuthNamespaceKeys(),
            [InMemoryTokenStore.pendingRevocationKey]
        )
    }

    func test_T1_FEAT02_05_InvalidGrantOnRefreshForcesLogoutAndWipesTokens() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 5_000_000)
        let expiredTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "expired-access-token",
            refreshToken: "revoked-refresh-token",
            expiresAtMonotonicMs: clock.nowMonotonicMs - 1_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: expiredTokens)
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.enqueue(matching: { $0.url.path.contains("/as/token.oauth2") }) { req in
            ScriptedHTTPTransport.invalidGrantResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )

        do {
            _ = try await tokenManager.validAccessToken()
            XCTFail("Expected invalid_grant refresh failure to throw")
        } catch {
            // Expected invalid_grant error
        }

        XCTAssertEqual(transport.requests(withPathContaining: "/as/token.oauth2").count, 1)
        XCTAssertNil(tokenStore.currentTokens)
    }

    func test_T1_FEAT02_06_ZeroLeakShiftHandoffUnbindsAirshipWipesTokensTearsDownHostAndSanitizesOS() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-handoff-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "handoff-refresh-token",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "handoff-code")
        transport.enqueueResponse(forPathContaining: "/as/token.oauth2", statusCode: 200, body: tokenPayload)
        transport.enqueueResponse(forPathContaining: "/as/revoke_token.oauth2", statusCode: 200, body: Data())

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        XCTAssertEqual(airship.currentAssociateId, profile.associateId)
        XCTAssertEqual(runtimeHost.mountedSessionIds.count, 1)

        await lifecycle.requestAssociateLogout()

        XCTAssertNil(airship.currentAssociateId)
        XCTAssertGreaterThanOrEqual(airship.resetAssociateCallCount, 1)
        XCTAssertNil(tokenStore.currentTokens)
        XCTAssertGreaterThanOrEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertGreaterThanOrEqual(sanitizer.clearClipboardCount, 1)
        XCTAssertGreaterThanOrEqual(sanitizer.stopSpeechSynthesisCount, 1)
        let showedLogin = runtimeHost.events.contains {
            if case .showLoginScreen = $0 { return true }
            return false
        }
        XCTAssertTrue(showedLogin)
    }
}
