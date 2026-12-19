import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskNetworking
import E2ETestSupport

private final class StubTokenProvider: AccessTokenProvider, @unchecked Sendable {
    func validAccessToken() async throws -> String { "e2e-access-token" }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "e2e-access-token-v2" }
}

private final class CancelledTagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tags: [String] = []

    func append(_ tag: String) {
        lock.withLock { tags.append(tag) }
    }

    func snapshot() -> Set<String> {
        lock.withLock { Set(tags) }
    }
}

final class FEAT05_SplitHTTPAndDomainAllowlistTier1Tests: XCTestCase {

    func test_T1_FEAT05_01_DomainAllowlistClassifiesInternalPublicAssetAndBlockedHosts() throws {
        let networkConfig = E2EConfigFactory.makeNetworkConfig()
        let policy = DomainAllowlistPolicy(config: networkConfig)

        let internalURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/items"))
        let publicAssetURL = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/img.png"))
        let blockedURL = try XCTUnwrap(URL(string: "https://untrusted.example.org/x"))

        XCTAssertEqual(policy.classify(url: internalURL), .internalDomain)
        XCTAssertEqual(policy.classify(url: publicAssetURL), .publicAssetDomain)
        XCTAssertEqual(policy.classify(url: blockedURL), .blocked)
    }

    func test_T1_FEAT05_02_SessionRequestRegistryCancelsTaggedRequestsOnCustomerTeardown() {
        let registry = SessionRequestRegistry()
        let cancelledTags = CancelledTagBox()

        let id1 = registry.register(sessionId: "sess-1") {
            cancelledTags.append("s1-a")
        }
        let id2 = registry.register(sessionId: "sess-1") {
            cancelledTags.append("s1-b")
        }
        let id3 = registry.register(sessionId: "sess-1") {
            cancelledTags.append("s1-c")
        }
        let id4 = registry.register(sessionId: "sess-2") {
            cancelledTags.append("s2-a")
        }

        XCTAssertTrue(registry.isSessionActive("sess-1"))
        XCTAssertTrue(registry.isSessionActive("sess-2"))

        let cancelledCount = registry.cancelAll(forSessionId: "sess-1")
        XCTAssertEqual(cancelledCount, 3)
        XCTAssertFalse(registry.isSessionActive("sess-1"))
        XCTAssertTrue(registry.isSessionActive("sess-2"))

        XCTAssertEqual(cancelledTags.snapshot(), ["s1-a", "s1-b", "s1-c"])

        registry.unregister(id1)
        registry.unregister(id2)
        registry.unregister(id3)
        registry.unregister(id4)
    }

    func test_T1_FEAT05_03_CustomerNetworkPolicyEngineAllowsAllowlistedHostsAndStripsCookies() async throws {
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
            tokenProvider: StubTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let internalURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/order"))
        let cdnURL = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/thumb.png"))

        let internalRes = try await engine.execute(
            HTTPRequest(url: internalURL, method: "GET", headers: ["Cookie": "session=leaked"]),
            sessionId: "sess-nocookie"
        )
        let cdnRes = try await engine.execute(
            HTTPRequest(url: cdnURL, method: "GET", headers: ["Cookie": "session=leaked"]),
            sessionId: "sess-nocookie"
        )

        XCTAssertEqual(internalRes.statusCode, 200)
        XCTAssertEqual(cdnRes.statusCode, 200)

        for recorded in transport.recordedRequests {
            XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Cookie", in: recorded.headers))
        }
    }

    func test_T1_FEAT05_04_CustomerTeardownCancelsCustomerCallsWithoutAffectingShellTransport() async throws {
        let clock = FakeMonotonicClock()
        let customerTransport = ScriptedHTTPTransport()
        let shellTransport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        customerTransport.registerRoute(
            host: "api.internal.kiosk.example.com",
            delay: .virtualClock(clock, milliseconds: 10_000)
        ) { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }
        shellTransport.registerRoute(
            host: "timeclock.kiosk.example.com",
            delay: .virtualClock(clock, milliseconds: 10_000)
        ) { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: customerTransport,
            tokenProvider: StubTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let customerURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/slow"))
        let shellURL = try XCTUnwrap(URL(string: "https://timeclock.kiosk.example.com/api/v1/shift/status"))

        let customerTask = Task {
            try await engine.execute(HTTPRequest(url: customerURL, method: "GET"), sessionId: "sess-cancel-1")
        }
        let shellTask = Task {
            try await shellTransport.send(HTTPRequest(url: shellURL, method: "GET"))
        }

        _ = await clock.waitForPendingWaiters(atLeast: 2)
        engine.cancelAllCustomerRequests(forSessionId: "sess-cancel-1")

        await clock.advanceAndYield(byMs: 10_000, yields: 20)

        do {
            _ = try await customerTask.value
            XCTFail("Expected customer request to be cancelled on session teardown")
        } catch {
            // Expected cancellation error
        }

        let shellResponse = try await shellTask.value
        XCTAssertEqual(shellResponse.statusCode, 200)
        XCTAssertGreaterThanOrEqual(customerTransport.cancelledCallCount, 1)
    }
}
