import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskNetworking
import E2ETestSupport

private final class StaticBearerProvider: AccessTokenProvider, @unchecked Sendable {
    let token: String
    init(token: String = "e2e-scoped-bearer-v1") { self.token = token }
    func validAccessToken() async throws -> String { token }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { token }
}

final class FEAT06_ScopedAuthAndSingleFlight401Tier1Tests: XCTestCase {

    func test_T1_FEAT06_01_BearerTokenInjectedStrictlyOnAllowedInternalDomains() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }
        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: StaticBearerProvider(token: "secret-associate-jwt"),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let internalURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/price"))
        let cdnURL = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/sku.png"))

        _ = try await engine.execute(HTTPRequest(url: internalURL, method: "GET"), sessionId: "sess-bearer")
        _ = try await engine.execute(HTTPRequest(url: cdnURL, method: "GET"), sessionId: "sess-bearer")

        let internalReq = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").first)
        let cdnReq = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").first)

        XCTAssertEqual(
            ScriptedHTTPTransport.headerValue(named: "Authorization", in: internalReq.headers),
            "Bearer secret-associate-jwt"
        )
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: cdnReq.headers))
    }

    func test_T1_FEAT06_02_ProactiveRefreshRefreshesTokenWithin30sMonotonicBuffer() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let expiringTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "near-expiry-access-token",
            refreshToken: "valid-refresh-token",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 25_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: expiringTokens)
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let refreshedPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "proactively-refreshed-access-token",
            refreshToken: "rotated-refresh-token",
            expiresInSec: 300
        )
        transport.enqueueResponse(
            forPathContaining: "/as/token.oauth2",
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: refreshedPayload
        )

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )

        let token = try await tokenManager.validAccessToken()

        XCTAssertEqual(token, "proactively-refreshed-access-token")
        let tokenCalls = transport.requests(withPathContaining: "/as/token.oauth2")
        XCTAssertEqual(tokenCalls.count, 1)
        let body = String(data: tokenCalls[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("grant_type=refresh_token"))
    }

    func test_T1_FEAT06_03_CrossHost3xxRedirectStripsAuthorizationAndAssociateStateHeaders() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let redirectTarget = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/receipt.png"))
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.redirectResponse(for: req, statusCode: 302, location: redirectTarget)
        }
        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, body: Data("PNG".utf8))
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: StaticBearerProvider(token: "internal-only-token"),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let sourceURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/receipt"))
        let response = try await engine.execute(HTTPRequest(url: sourceURL, method: "GET"), sessionId: "sess-302")
        XCTAssertEqual(response.statusCode, 200)

        let redirectedReq = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").first)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: redirectedReq.headers))
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: redirectedReq.headers))
        XCTAssertTrue(telemetry.containsEvent(named: "kiosk.network.redirect_auth_stripped"))
    }

    func test_T1_FEAT06_04_SingleFlight401CoordinatorCoalescesConcurrent401sIntoSingleRefresh() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 2_000_000)
        let initialTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "stale-access-token",
            refreshToken: "refresh-token-sf",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let refreshedPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "fresh-access-token-v2",
            refreshToken: "refresh-token-sf-v2",
            expiresInSec: 300
        )
        transport.registerRoute(
            pathContains: "/as/token.oauth2",
            delay: .realNanoseconds(10_000_000)
        ) { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: refreshedPayload
            )
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            let auth = ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers)
            if auth == "Bearer fresh-access-token-v2" {
                return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: Data("OK".utf8))
            }
            return ScriptedHTTPTransport.unauthorizedResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager,
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let responses = try await withThrowingTaskGroup(of: HTTPResponse.self) { group in
            for i in 0..<5 {
                let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/item/\(i)"))
                group.addTask {
                    try await engine.execute(HTTPRequest(url: url, method: "GET"), sessionId: "sess-sf-401")
                }
            }
            var collected: [HTTPResponse] = []
            for try await res in group {
                collected.append(res)
            }
            return collected
        }

        XCTAssertEqual(responses.count, 5)
        for res in responses {
            XCTAssertEqual(res.statusCode, 200)
        }
        XCTAssertEqual(transport.requests(withPathContaining: "/as/token.oauth2").count, 1)
    }

    func test_T1_FEAT06_05_ReplayableBodyClassifierDistinguishesBufferedBodiesFromOneShotStreams() {
        let smallBody = Data(repeating: 0x41, count: 1_024)
        let buffered = ReplayableBodyClassifier.classify(
            body: smallBody,
            hasStream: false,
            contentLength: smallBody.count,
            maxRetryBodyBytes: E2EConfigFactory.defaultMaxRetryBodyBytes
        )
        let streaming = ReplayableBodyClassifier.classify(
            body: nil,
            hasStream: true,
            contentLength: nil,
            maxRetryBodyBytes: E2EConfigFactory.defaultMaxRetryBodyBytes
        )

        XCTAssertNotEqual(buffered, streaming)
        XCTAssertTrue(buffered.isReplayable)
        XCTAssertFalse(streaming.isReplayable)
    }

    func test_T1_FEAT06_06_OneShotStreamingBodySkips401RetryAfterRefresh() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 3_000_000)
        let initialTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "stale-oneshot-token",
            refreshToken: "refresh-oneshot",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let refreshedPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "fresh-oneshot-token",
            refreshToken: "refresh-oneshot-v2",
            expiresInSec: 300
        )
        transport.registerRoute(pathContains: "/as/token.oauth2") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, body: refreshedPayload)
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.unauthorizedResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager,
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let uploadURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/upload"))
        let oneShotReq = HTTPRequest(
            url: uploadURL,
            method: "POST",
            body: Data("stream-chunk".utf8),
            isOneShotBody: true
        )

        let response = try await engine.execute(oneShotReq, sessionId: "sess-oneshot")
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertEqual(transport.requests(forHost: "api.internal.kiosk.example.com").count, 1)
    }
}
