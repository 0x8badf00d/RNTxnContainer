import Foundation
import XCTest
import KioskCore
import KioskAuth

final class AssociateAuthControllerTests: XCTestCase {
    func testInteractiveLoginDeviceBindAndLogoutOnlineRevoke() async throws {
        let bindURL = URL(string: "https://timeclock.kiosk.example.com/device/bind")!
        let config = AuthTestFixtures.makeConfig(deviceBindEndpointUrl: bindURL)
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock(initialMonotonicMs: 50_000)
        let airship = MockAirshipBridge(channelId: "ch-123")
        let telemetry = RecordingTelemetrySink()

        let idToken = AuthTestFixtures.makeJWT(payload: [
            "sub": "assoc-777",
            "name": "Alice SensitiveName",
            "roles": ["associate"],
            "store_id": "STORE-042"
        ])

        let presenter = MockWebViewPresenter { authorizeURL, _, _ in
            let items = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let state = items.first(where: { $0.name == "state" })?.value ?? ""
            let prompt = items.first(where: { $0.name == "prompt" })?.value ?? ""
            XCTAssertEqual(prompt, "login")
            return URL(string: "kiosk-pos-ios://oauth/callback?code=code-777&state=\(state)")!
        }

        let transport = MockHTTPTransport { req in
            if req.url == config.pfed.tokenEndpoint {
                let json = """
                {"access_token":"at-secret-777","refresh_token":"rt-secret-777","id_token":"\(idToken)","expires_in":600}
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
            }
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        let profile = try await controller.beginInteractiveLogin()
        XCTAssertEqual(profile.associateId, "assoc-777")
        XCTAssertEqual(profile.displayName, "Alice SensitiveName")
        XCTAssertEqual(airship.identifiedIds, ["assoc-777"])
        XCTAssertEqual(try store.loadTokens()?.accessToken, "at-secret-777")

        // Verify device bind endpoint was called
        let bindRequests = transport.requests.filter { $0.url == bindURL }
        XCTAssertEqual(bindRequests.count, 1)

        // Logout revokes token online, unbinds device, resets Airship, wipes active tokens
        await controller.logoutAndRevoke(reason: "manual")
        XCTAssertNil(try store.loadTokens())
        XCTAssertNil(try store.loadPendingRevocationToken())
        XCTAssertEqual(airship.resetCount, 1)

        let revokeRequests = transport.requests.filter { $0.url == config.pfed.revocationEndpoint }
        XCTAssertEqual(revokeRequests.count, 1)
        let unbindRequests = transport.requests.filter { $0.url == bindURL }
        XCTAssertEqual(unbindRequests.count, 2)

        // PII-free telemetry check: zero raw tokens or displayName
        for event in telemetry.events {
            let rendered = "\(event.attributes)"
            XCTAssertFalse(rendered.contains("at-secret-777"))
            XCTAssertFalse(rendered.contains("rt-secret-777"))
            XCTAssertFalse(rendered.contains("Alice SensitiveName"))
        }
    }

    func testLogoutSkipsRevocationWhenNoRefreshTokenPresent() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let presenter = MockWebViewPresenter { _, _, _ in
            URL(string: "kiosk-pos-ios://oauth/callback")!
        }
        let transport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        try store.saveTokens(OAuthTokens(
            accessToken: "at-only",
            refreshToken: nil,
            expiresAtMonotonicMs: 999_999
        ))

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        await controller.logoutAndRevoke(reason: "shift_ended")
        XCTAssertNil(try store.loadTokens())
        XCTAssertNil(try store.loadPendingRevocationToken())
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testOfflineLogoutQueuesRevocationAndNextLoginAutoFlushes() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let idToken = AuthTestFixtures.makeJWT(payload: ["sub": "assoc-B", "name": "Bob"])

        let presenter = MockWebViewPresenter { authorizeURL, _, _ in
            let items = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let state = items.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "kiosk-pos-ios://oauth/callback?code=code-B&state=\(state)")!
        }

        let isOnline = LockedBox(false)
        let transport = MockHTTPTransport { req in
            if !isOnline.read() {
                throw MockTransportError()
            }
            if req.url == config.pfed.tokenEndpoint {
                let json = """
                {"access_token":"at-B","refresh_token":"rt-B","id_token":"\(idToken)","expires_in":600}
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
            }
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        try store.saveTokens(OAuthTokens(
            accessToken: "at-A",
            refreshToken: "rt-A",
            expiresAtMonotonicMs: 999_999
        ))

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        // Offline logout queues rt-A
        await controller.logoutAndRevoke(reason: "offline_fail_closed")
        XCTAssertNil(try store.loadTokens())
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-A")

        // Network returns; Associate B logs in -> rt-A is auto-flushed
        isOnline.write(true)
        let profileB = try await controller.beginInteractiveLogin()
        XCTAssertEqual(profileB.associateId, "assoc-B")
        XCTAssertNil(try store.loadPendingRevocationToken())

        let revokeCalls = transport.requests.filter { $0.url == config.pfed.revocationEndpoint }
        XCTAssertEqual(revokeCalls.count, 2) // 1 failed offline + 1 auto-flushed online
        let flushedBody = String(data: revokeCalls.last?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(flushedBody.contains("token=rt-A"))
    }

    func testPerformBootTokenSweepMovesOrphanedRefreshTokenAndFlushes() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let presenter = MockWebViewPresenter { _, _, _ in
            URL(string: "kiosk-pos-ios://oauth/callback")!
        }
        let transport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        try store.saveTokens(OAuthTokens(
            accessToken: "at-orphan",
            refreshToken: "rt-orphan",
            expiresAtMonotonicMs: 999_999
        ))

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        await controller.performBootTokenSweep()
        XCTAssertNil(try store.loadTokens())
        XCTAssertNil(try store.loadPendingRevocationToken())
        XCTAssertEqual(airship.resetCount, 1)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].url, config.pfed.revocationEndpoint)
    }

    func testLogoutPreventsLateInFlightRefreshResurrectionThroughController() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let gate = AsyncGate()
        let presenter = MockWebViewPresenter { _, _, _ in
            URL(string: "kiosk-pos-ios://oauth/callback")!
        }

        try store.saveTokens(OAuthTokens(
            accessToken: "at-stale",
            refreshToken: "rt-stale",
            expiresAtMonotonicMs: 999_999
        ))

        let transport = MockHTTPTransport { req in
            if req.url == config.pfed.tokenEndpoint {
                await gate.arriveAndWait()
                let json = #"{"access_token":"at-zombie","refresh_token":"rt-zombie","expires_in":600}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
            }
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        let refreshTask = Task<String, Error> {
            try await controller.refreshAfterUnauthorized(failedAccessToken: "at-stale")
        }

        await gate.waitUntilArrived()
        await controller.logoutAndRevoke(reason: "shift_ended")
        await gate.release()

        do {
            _ = try await refreshTask.value
            XCTFail("Expected staleAuthGeneration")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .staleAuthGeneration)
        }

        XCTAssertNil(try store.loadTokens())
    }
}
