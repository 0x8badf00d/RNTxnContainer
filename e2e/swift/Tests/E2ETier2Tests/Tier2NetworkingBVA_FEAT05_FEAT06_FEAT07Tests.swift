import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskNetworking
import E2ETestSupport

private final class AtomicIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int
    init(_ initial: Int = 0) { self._value = initial }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        _value += 1
        return _value
    }
}

final class Tier2NetworkingBVA_FEAT05_FEAT06_FEAT07Tests: XCTestCase {

    // MARK: - FEAT-05: Domain Allowlist, SessionTag Registry, Split Isolation, NO_COOKIES

    func test_T2_FEAT05_01_DomainAllowlistBlocksSubdomainSuffixPrefixAndUserinfoSpoofs() {
        let policy = DomainAllowlistPolicy(config: E2EConfigFactory.makeNetworkConfig())

        // Exact allowlisted hosts (case-insensitive)
        XCTAssertEqual(
            policy.classify(url: URL(string: "https://api.internal.kiosk.example.com/v1/cart")!),
            .internalDomain
        )
        XCTAssertEqual(
            policy.classify(url: URL(string: "https://API.INTERNAL.KIOSK.EXAMPLE.COM/v1/cart")!),
            .internalDomain
        )
        XCTAssertEqual(
            policy.classify(url: URL(string: "https://cdn.public.kiosk.example.com/sku.png")!),
            .publicAssetDomain
        )

        // Subdomain, suffix, prefix, userinfo, and scheme spoofs must all be .blocked
        let spoofedURLs: [URL] = [
            URL(string: "https://sub.api.internal.kiosk.example.com/v1/cart")!,
            URL(string: "https://api.internal.kiosk.example.com.evil.test/v1/cart")!,
            URL(string: "https://evilapi.internal.kiosk.example.com/v1/cart")!,
            URL(string: "https://api.internal.kiosk.example.com@evil.test/v1/cart")!,
            URL(string: "https://sub.cdn.public.kiosk.example.com/sku.png")!,
            URL(string: "https://cdn.public.kiosk.example.com.attacker.test/sku.png")!,
            URL(string: "https://external.attacker.test/collect")!,
        ]

        for url in spoofedURLs {
            XCTAssertEqual(
                policy.classify(url: url),
                .blocked,
                "DomainAllowlistPolicy must block spoofed host: \(url.absoluteString)"
            )
        }
    }

    func test_T2_FEAT05_02_SessionRequestRegistryCancelsOnlyTargetSessionAndIsolatesNext() {
        let registry = SessionRequestRegistry()
        let cancelledA = AtomicIntBox()
        let cancelledB = AtomicIntBox()

        let tokenA1 = registry.register(sessionId: "sess-A") { cancelledA.increment() }
        _ = registry.register(sessionId: "sess-A") { cancelledA.increment() }
        _ = registry.register(sessionId: "sess-B") { cancelledB.increment() }

        XCTAssertTrue(registry.isSessionActive("sess-A"))
        XCTAssertTrue(registry.isSessionActive("sess-B"))

        // Unregistering one handle prevents its cancel closure from firing
        registry.unregister(tokenA1)

        let countA = registry.cancelAll(forSessionId: "sess-A")
        XCTAssertEqual(countA, 1)
        XCTAssertEqual(cancelledA.value, 1, "Only remaining sess-A request must be canceled")
        XCTAssertEqual(cancelledB.value, 0, "sess-B must be completely unaffected by sess-A cancellation")
        XCTAssertFalse(registry.isSessionActive("sess-A"))
        XCTAssertTrue(registry.isSessionActive("sess-B"))

        let countB = registry.cancelAll(forSessionId: "sess-B")
        XCTAssertEqual(countB, 1)
        XCTAssertEqual(cancelledB.value, 1)
    }

    func test_T2_FEAT05_03_CustomerTeardownCancelsInFlightCustomerCallsWithoutCancelingShellCalls() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let customerTransport = ScriptedHTTPTransport()
        let shellTransport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        // Both transports suspend for 10_000ms on virtual clock
        customerTransport.registerRoute(
            host: "api.internal.kiosk.example.com",
            delay: .virtualClock(clock, milliseconds: 10_000)
        ) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"ok":true}"#)
        }
        shellTransport.registerRoute(
            pathContains: "shift/status",
            delay: .virtualClock(clock, milliseconds: 10_000)
        ) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: shellTransport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: customerTransport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-customer-1")

        let customerTask = Task {
            try await engine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/slow")!, method: "GET")
            )
        }
        let shellTask = Task {
            try await shellTransport.send(
                HTTPRequest(url: config.timeclock.statusEndpointUrl, method: "GET")
            )
        }

        let waited = await clock.waitForPendingWaiters(atLeast: 2)
        XCTAssertTrue(waited, "Both customer and shell requests should be in-flight")

        // Teardown customer session -> cancels customer call ONLY
        await engine.cancelAllCustomerRequests(forSessionId: "sess-customer-1")
        await clock.advanceAndYield(byMs: 10_000)

        do {
            _ = try await customerTask.value
            XCTFail("In-flight customer call must be canceled on customer teardown")
        } catch {
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected session cancellation error, not transport mock error: \(error)"
            )
            let desc = String(describing: error).lowercased()
            XCTAssertTrue(
                error is CancellationError || desc.contains("cancel") || desc.contains("session"),
                "Expected cancellation error on customer teardown, got: \(error)"
            )
        }

        let shellResponse = try await shellTask.value
        XCTAssertEqual(shellResponse.statusCode, 200, "Shell control-plane call must complete unaffected by customer teardown")
    }

    func test_T2_FEAT05_04_CustomerNetworkEngineStripsOutboundCookiesAndIgnoresSetCookie() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 3_600_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "SESSIONID=evil-persistent-cookie; Path=/; HttpOnly",
                ],
                body: Data(#"{"ok":true}"#.utf8)
            )
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-cookies-1")

        let url = URL(string: "https://api.internal.kiosk.example.com/v1/checkout")!
        // First request tries to send Cookie header -> must be stripped
        _ = try await engine.execute(
            HTTPRequest(url: url, method: "GET", headers: ["Cookie": "leaked=customer1"])
        )
        // Second request must not carry any cookie from previous Set-Cookie either
        _ = try await engine.execute(HTTPRequest(url: url, method: "GET"))

        let sent = transport.requests(forHost: "api.internal.kiosk.example.com")
        XCTAssertEqual(sent.count, 2)
        for req in sent {
            XCTAssertNil(
                ScriptedHTTPTransport.headerValue(named: "Cookie", in: req.headers),
                "CustomerNetworkPolicyEngine must enforce NO_COOKIES and strip outbound Cookie headers"
            )
        }
    }

    // MARK: - FEAT-06: Proactive Refresh Buffer, Body Classifier, 401 Retry Cap, 3xx Redirects

    func test_T2_FEAT06_01_ProactiveRefreshBufferBoundary30001msVs30000ms() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let initialAccess = "access-token-initial"
        let refreshedAccess = "access-token-proactively-refreshed"

        // Expires at T0 + 60_000ms (buffer is 30_000ms -> boundary at T0 + 30_000ms)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: initialAccess,
                refreshToken: "rt-proactive-1",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 60_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: refreshedAccess,
                refreshToken: "rt-proactive-2",
                expiresInSec: 300
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )

        // At 30_001ms remaining (advance 29_999ms): MUST NOT proactively refresh
        clock.advance(byMs: 29_999)
        let tokenAt30001 = try await tokenManager.validAccessToken()
        XCTAssertEqual(tokenAt30001, initialAccess)
        XCTAssertEqual(transport.requests(withPathContaining: "token.oauth2").count, 0)

        // At exact 30_000ms remaining (advance +1ms): MUST proactively refresh
        clock.advance(byMs: 1)
        let tokenAt30000 = try await tokenManager.validAccessToken()
        XCTAssertEqual(tokenAt30000, refreshedAccess)
        XCTAssertEqual(transport.requests(withPathContaining: "token.oauth2").count, 1)
    }

    func test_T2_FEAT06_02_ReplayableBodyClassifierBoundary1MiBVs1MiBPlusOne() {
        let cap = 1_048_576 // 1 MiB

        // Exact 1 MiB buffered body -> replayable
        let exactCap = ReplayableBodyClassifier.classify(
            body: Data(repeating: 0x41, count: cap),
            hasStream: false,
            contentLength: cap,
            maxRetryBodyBytes: cap
        )
        XCTAssertEqual(exactCap, .replayable)

        // 1 MiB + 1 byte -> one-shot (non-replayable)
        let overCap = ReplayableBodyClassifier.classify(
            body: Data(repeating: 0x41, count: cap + 1),
            hasStream: false,
            contentLength: cap + 1,
            maxRetryBodyBytes: cap
        )
        XCTAssertEqual(overCap, .oneShot)

        // Streaming body with unknown contentLength -> one-shot
        let unknownStream = ReplayableBodyClassifier.classify(
            body: nil,
            hasStream: true,
            contentLength: nil,
            maxRetryBodyBytes: cap
        )
        XCTAssertEqual(unknownStream, .oneShot)
    }

    func test_T2_FEAT06_03_OneShotStreamingBodySkips401RetryEvenAfterRefresh() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: "expired-token",
                refreshToken: "rt-oneshot",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: "fresh-token",
                refreshToken: "rt-oneshot-2",
                expiresInSec: 300
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.unauthorizedResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-oneshot-1")

        let req = HTTPRequest(
            url: URL(string: "https://api.internal.kiosk.example.com/v1/receipt/upload")!,
            method: "POST",
            body: Data("stream-chunk".utf8),
            isOneShotBody: true
        )
        let response = try await engine.execute(req)
        XCTAssertEqual(response.statusCode, 401, "One-shot streaming request must return 401 without replaying body")
        XCTAssertEqual(
            transport.requests(forHost: "api.internal.kiosk.example.com").count,
            1,
            "One-shot streaming body must NEVER be retried after 401"
        )
    }

    func test_T2_FEAT06_04_Double401EnforcesStrictSingleRetryCapNoInfiniteLoop() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: "tok-v1",
                refreshToken: "rt-double401",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: "tok-v2",
                refreshToken: "rt-double401-v2",
                expiresInSec: 300
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        // Always returns 401 even after refresh
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.unauthorizedResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-double401")

        let response = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/orders")!, method: "GET")
        )
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertEqual(
            transport.requests(forHost: "api.internal.kiosk.example.com").count,
            2,
            "Strict 1-retry cap: 1 initial attempt + 1 retry = 2 total calls"
        )
        XCTAssertEqual(
            transport.requests(withPathContaining: "token.oauth2").count,
            1,
            "Token endpoint must be called once, never looping on double 401"
        )
    }

    func test_T2_FEAT06_05_CrossHost302RedirectToPublicCDNStripsAuthAndAssociateStateHeaders() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: "secret-bearer-token",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()
        let telemetry = RecordingTelemetrySink()

        let cdnURL = URL(string: "https://cdn.public.kiosk.example.com/assets/promo.png")!
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.redirectResponse(for: req, statusCode: 302, location: cdnURL)
        }
        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, headers: ["Content-Type": "image/png"], body: Data([1, 2, 3]))
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager,
            telemetry: telemetry
        )
        await engine.updateActiveCustomerSessionId("sess-302-cdn")

        let res = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/promo-image")!, method: "GET")
        )
        XCTAssertEqual(res.statusCode, 200)

        let cdnReq = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").last)
        XCTAssertNil(
            ScriptedHTTPTransport.headerValue(named: "Authorization", in: cdnReq.headers),
            "Cross-host 302 redirect to public CDN must strip Authorization header"
        )
        XCTAssertNil(
            ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: cdnReq.headers),
            "Cross-host 302 redirect to public CDN must strip X-Kiosk-Associate-State header"
        )
    }

    func test_T2_FEAT06_06_RedirectToUnallowlistedExternalHostIsBlocked() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        let evilURL = URL(string: "https://exfil.attacker.test/steal")!
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.redirectResponse(for: req, statusCode: 302, location: evilURL)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-302-evil")

        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/redirect-evil")!, method: "GET")
            )
            XCTFail("302 redirect to unallowlisted external host must be blocked")
        } catch {
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected blocked-redirect error, not transport mock error: \(error)"
            )
            XCTAssertFalse(String(describing: error).isEmpty)
        }
        XCTAssertEqual(transport.requests(forHost: "exfil.attacker.test").count, 0)
    }

    // MARK: - FEAT-07: Internal no-store & Public CDN Disk Cache Isolation

    func test_T2_FEAT07_01_InternalResponseOverridesUpstreamPublicCacheControlWithNoStore() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Cache-Control": "public, max-age=86400"],
                body: Data(#"{"customer":"pii"}"#.utf8)
            )
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-nostore-1")

        let res = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/profile")!, method: "GET")
        )
        let cc = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: res.headers) ?? ""
        XCTAssertTrue(cc.lowercased().contains("no-store"), "Internal API response must override Cache-Control with no-store, got: \(cc)")
    }

    func test_T2_FEAT07_02_PublicCDNDomainNeverReceivesBearerTokenEvenIfCallerSuppliesOne() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: "sensitive-associate-bearer",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Cache-Control": "public, max-age=3600"],
                body: Data([0xFF, 0xD8])
            )
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-cdn-noauth")

        let req = HTTPRequest(
            url: URL(string: "https://cdn.public.kiosk.example.com/catalog/item.jpg")!,
            method: "GET",
            headers: ["Authorization": "Bearer caller-supplied-leak"]
        )
        _ = try await engine.execute(req)

        let sent = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").last)
        XCTAssertNil(
            ScriptedHTTPTransport.headerValue(named: "Authorization", in: sent.headers),
            "Public CDN domain must never receive Authorization header even if caller supplies one"
        )
    }

    func test_T2_FEAT07_03_ImageRequestToUnallowlistedExternalHostIsBlocked() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-img-blocked")

        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://tracker.thirdparty.test/pixel.png")!, method: "GET")
            )
            XCTFail("Image request to unallowlisted external host must be blocked")
        } catch {
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected blocked-host error, not transport mock error: \(error)"
            )
            XCTAssertFalse(String(describing: error).isEmpty)
        }
        XCTAssertEqual(transport.requestCount, 0)
    }

    func test_T2_FEAT07_04_InternalResponseMissingCacheControlStillInjectsNoStore() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Content-Type": "application/json"], // No Cache-Control from upstream
                body: Data(#"{"cartId":"123"}"#.utf8)
            )
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )
        await engine.updateActiveCustomerSessionId("sess-nostore-missing")

        let res = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/cart")!, method: "GET")
        )
        let cc = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: res.headers) ?? ""
        XCTAssertTrue(cc.lowercased().contains("no-store"), "Missing Cache-Control on internal response must inject no-store")
    }

    func test_T2_FEAT07_05_PublicCDNPreservesCacheHeadersAcrossCustomerSessionReset() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000)
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: [
                    "Content-Type": "image/webp",
                    "Cache-Control": "public, max-age=86400",
                ],
                body: Data([0x52, 0x49, 0x46, 0x46])
            )
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager
        )

        let cdnURL = URL(string: "https://cdn.public.kiosk.example.com/thumb/sku-1.webp")!

        await engine.updateActiveCustomerSessionId("sess-cdn-1")
        let res1 = try await engine.execute(HTTPRequest(url: cdnURL, method: "GET"))
        let cc1 = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: res1.headers) ?? ""
        XCTAssertTrue(cc1.contains("max-age=86400"))
        XCTAssertFalse(cc1.lowercased().contains("no-store"))

        await engine.cancelAllCustomerRequests(forSessionId: "sess-cdn-1")
        await engine.updateActiveCustomerSessionId("sess-cdn-2")

        let res2 = try await engine.execute(HTTPRequest(url: cdnURL, method: "GET"))
        let cc2 = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: res2.headers) ?? ""
        XCTAssertTrue(cc2.contains("max-age=86400"))
        XCTAssertFalse(cc2.lowercased().contains("no-store"))
    }
}
