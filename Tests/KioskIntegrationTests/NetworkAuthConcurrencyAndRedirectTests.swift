import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskAuth)
import KioskAuth
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif

/// PRD §7 Scenario 3: 10× Concurrent `401` Single-Flight Refresh (Exact 1 `/token` Call,
/// `isOneShotBody` No-Retry, `invalid_grant` Forced Logout) & `302` Cross-Host Redirect Auth Strip
/// / Unallowlisted External Host Block.
final class NetworkAuthConcurrencyAndRedirectTests: XCTestCase {
    func testTenConcurrent401sTriggerSingleFlightRefreshAndOneShotBodySkipsRetry() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(telemetry: telemetry)

        let idToken = makeTestJWT()
        let tokenRefreshCount = LockedBox(0)

        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                let bodyStr = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if bodyStr.contains("grant_type=refresh_token") {
                    tokenRefreshCount.withLock { $0 += 1 }
                    // Slight yield so all 10 concurrent 401 callers coalesce onto the single flight.
                    try await Task.sleep(nanoseconds: 25_000_000)
                    return makeJSONResponse(url: request.url, object: [
                        "access_token": "tok-access-refreshed",
                        "refresh_token": "tok-refresh-2",
                        "id_token": idToken,
                        "expires_in": 3600
                    ])
                }
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-expired",
                    "refresh_token": "tok-refresh-1",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.host?.lowercased() == "api.internal.example.com" {
                let auth = request.headers["Authorization"] ?? ""
                if auth == "Bearer tok-access-expired" {
                    return HTTPResponse(statusCode: 401, headers: [:], body: Data(), finalURL: request.url)
                }
                if auth == "Bearer tok-access-refreshed" {
                    return makeJSONResponse(url: request.url, object: ["ok": true])
                }
                return HTTPResponse(statusCode: 403, headers: [:], body: Data(), finalURL: request.url)
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
            airship: StubAirshipBridge(),
            clock: clock,
            telemetry: telemetry
        )
        _ = try await authController.beginInteractiveLogin()

        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            telemetry: telemetry
        )
        networkEngine.updateActiveCustomerSessionId("sess-concurrency-1")

        // 1. Fire 10 concurrent internal API requests that all hit HTTP 401 with the expired token.
        let statuses: [Int] = try await withThrowingTaskGroup(of: Int.self) { group in
            for idx in 0..<10 {
                group.addTask {
                    let req = HTTPRequest(
                        url: URL(string: "https://api.internal.example.com/items/\(idx)")!,
                        method: "POST",
                        body: Data("{\"sku\":\"\(idx)\"}".utf8),
                        isOneShotBody: false
                    )
                    let resp = try await networkEngine.execute(req, sessionId: "sess-concurrency-1")
                    return resp.statusCode
                }
            }
            var results: [Int] = []
            for try await status in group {
                results.append(status)
            }
            return results
        }

        XCTAssertEqual(statuses.count, 10)
        XCTAssertTrue(statuses.allSatisfy { $0 == 200 }, "All 10 concurrent 401s must replay cleanly to HTTP 200")
        XCTAssertEqual(tokenRefreshCount.read(), 1, "Single-flight refresh MUST issue exactly 1 PFed /token call")

        // 2. One-shot streaming body request MUST NOT be retried on 401.
        let oneShotAttempts = LockedBox(0)
        transport.setHandler { request in
            if request.url.path.contains("/upload-stream") {
                oneShotAttempts.withLock { $0 += 1 }
                return HTTPResponse(statusCode: 401, headers: [:], body: Data(), finalURL: request.url)
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let oneShotResp = try await networkEngine.execute(
            HTTPRequest(
                url: URL(string: "https://api.internal.example.com/upload-stream")!,
                method: "POST",
                body: nil,
                isOneShotBody: true
            ),
            sessionId: "sess-concurrency-1"
        )
        XCTAssertEqual(oneShotResp.statusCode, 401)
        XCTAssertEqual(oneShotAttempts.read(), 1, "isOneShotBody request must never be retried")
    }

    func testCrossHostRedirectStripsAuthHeadersAndBlocksExternalDomains() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(telemetry: telemetry)

        let idToken = makeTestJWT()
        let cdnRequestHeaders = LockedBox<[String: String]>([:])

        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-redir",
                    "refresh_token": "tok-refresh-redir",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.path == "/redirect-to-cdn" {
                return HTTPResponse(
                    statusCode: 302,
                    headers: ["Location": "https://cdn.assets.example.com/promo.png"],
                    body: Data(),
                    finalURL: request.url
                )
            }
            if request.url.host?.lowercased() == "cdn.assets.example.com" {
                cdnRequestHeaders.write(request.headers)
                return HTTPResponse(
                    statusCode: 200,
                    headers: ["Cache-Control": "public, max-age=86400"],
                    body: Data([0x89, 0x50, 0x4E, 0x47]),
                    finalURL: request.url
                )
            }
            if request.url.path == "/redirect-to-evil" {
                return HTTPResponse(
                    statusCode: 302,
                    headers: ["Location": "https://evil.untrusted.example.org/steal"],
                    body: Data(),
                    finalURL: request.url
                )
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
            airship: StubAirshipBridge(),
            clock: clock,
            telemetry: telemetry
        )
        _ = try await authController.beginInteractiveLogin()

        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            telemetry: telemetry
        )
        networkEngine.updateActiveCustomerSessionId("sess-redir-1")

        // 1. 302 from internal host -> allowlisted public CDN strips Authorization & X-Kiosk-Associate-State.
        let cdnResponse = try await networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.example.com/redirect-to-cdn")!),
            sessionId: "sess-redir-1"
        )
        XCTAssertEqual(cdnResponse.statusCode, 200)
        XCTAssertNil(cdnRequestHeaders.read()["Authorization"], "Authorization must be stripped on cross-host redirect")
        XCTAssertNil(cdnRequestHeaders.read()["X-Kiosk-Associate-State"], "X-Kiosk-Associate-State must be stripped on cross-host redirect")
        XCTAssertEqual(telemetry.count(named: KioskMetricName.networkRedirectAuthStripped.rawValue), 1)

        // 2. 302 from internal host -> unallowlisted external host must throw redirectBlocked.
        do {
            _ = try await networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.example.com/redirect-to-evil")!),
                sessionId: "sess-redir-1"
            )
            XCTFail("Expected redirect to unallowlisted host to be blocked")
        } catch let error as KioskNetworkError {
            guard case .redirectBlocked = error else {
                XCTFail("Expected .redirectBlocked, got \(error)")
                return
            }
        }

        // 3. Direct call to unallowlisted external host must throw blockedHost.
        do {
            _ = try await networkEngine.execute(
                HTTPRequest(url: URL(string: "https://tracker.external.example.net/pixel")!),
                sessionId: "sess-redir-1"
            )
            XCTFail("Expected direct call to unallowlisted host to be blocked")
        } catch let error as KioskNetworkError {
            guard case .blockedHost = error else {
                XCTFail("Expected .blockedHost, got \(error)")
                return
            }
        }
        XCTAssertGreaterThanOrEqual(telemetry.count(named: KioskMetricName.networkHostBlocked.rawValue), 2)
    }

    func testInvalidGrantRefreshForcesAssociateLogout() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(telemetry: telemetry)

        let idToken = makeTestJWT()
        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                let bodyStr = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if bodyStr.contains("grant_type=refresh_token") {
                    return makeJSONResponse(url: request.url, statusCode: 400, object: [
                        "error": "invalid_grant",
                        "error_description": "Refresh token revoked"
                    ])
                }
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-revoked",
                    "refresh_token": "tok-refresh-revoked",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.host?.lowercased() == "api.internal.example.com" {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data(), finalURL: request.url)
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
            airship: StubAirshipBridge(),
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
            runtimeHost: StubCustomerRuntimeHost(),
            sanitizer: StubOSSanitizer(),
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        await authController.setInvalidGrantHandler {
            await lifecycle.handleUnrecoverableAuthFailure()
        }

        try await lifecycle.startAssociateLogin()
        let session1 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)

        do {
            _ = try await networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.example.com/orders")!),
                sessionId: session1
            )
            XCTFail("Expected invalid_grant error")
        } catch {
            // Expected
        }

        for _ in 0..<40 where lifecycle.currentSnapshot.associateState != .loggedOut {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(lifecycle.currentSnapshot.associateState, .loggedOut)
    }
}
