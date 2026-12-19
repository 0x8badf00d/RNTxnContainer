import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KioskCore
@testable import KioskNetworking

// MARK: - Test Doubles

private final class RecordingTelemetrySink: KioskTelemetrySink, Sendable {
    struct Event: Sendable, Equatable {
        let name: String
        let attributes: [String: KioskMetricValue]
    }

    private let eventsBox = LockedBox<[Event]>([])

    var events: [Event] {
        eventsBox.read()
    }

    func emit(name: String, attributes: [String: KioskMetricValue]) {
        eventsBox.withLock { $0.append(Event(name: name, attributes: attributes)) }
    }
}

private actor MockTokenProvider: AccessTokenProvider {
    private var currentToken: String
    private var refreshedToken: String
    private var refreshError: Error?
    private(set) var validTokenCallCount = 0
    private(set) var refreshCallCount = 0
    private(set) var failedTokensSeen: [String] = []
    private var inFlightRefreshTask: Task<String, Error>?

    init(
        currentToken: String = "access-token-v1",
        refreshedToken: String = "access-token-v2",
        refreshError: Error? = nil
    ) {
        self.currentToken = currentToken
        self.refreshedToken = refreshedToken
        self.refreshError = refreshError
    }

    func validAccessToken() async throws -> String {
        validTokenCallCount += 1
        return currentToken
    }

    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
        failedTokensSeen.append(failedAccessToken)
        if currentToken != failedAccessToken {
            return currentToken
        }
        if let existing = inFlightRefreshTask {
            return try await existing.value
        }
        refreshCallCount += 1
        let nextToken = refreshedToken
        let err = refreshError
        let task = Task<String, Error> {
            try await Task.sleep(nanoseconds: 15_000_000)
            if let err {
                throw err
            }
            return nextToken
        }
        inFlightRefreshTask = task
        defer { inFlightRefreshTask = nil }
        let result = try await task.value
        currentToken = result
        return result
    }
}

private final class ScriptedTransport: HTTPTransport, Sendable {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private let handler: Handler
    private let requestsBox = LockedBox<[HTTPRequest]>([])
    private let cancelledCountBox = LockedBox<Int>(0)

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var recordedRequests: [HTTPRequest] {
        requestsBox.read()
    }

    var cancelledCount: Int {
        cancelledCountBox.read()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requestsBox.withLock { $0.append(request) }
        do {
            return try await handler(request)
        } catch is CancellationError {
            cancelledCountBox.withLock { $0 += 1 }
            throw CancellationError()
        }
    }
}

// MARK: - Tests

final class KioskNetworkingTests: XCTestCase {
    private func makeNetworkConfig() -> KioskHostConfig.NetworkConfig {
        KioskHostConfig.NetworkConfig(
            allowedInternalDomains: [
                "api.internal.kiosk.example.com",
                "checkout.internal.kiosk.example.com",
            ],
            allowedPublicAssetDomains: [
                "cdn.public.example.com",
            ],
            proactiveRefreshBufferSec: 30,
            maxRetryBodyBytes: 1_048_576
        )
    }

    // MARK: - DomainAllowlistPolicy

    func testDomainAllowlistExactMatchAndAttackVectors() throws {
        let policy = DomainAllowlistPolicy(config: makeNetworkConfig())

        XCTAssertEqual(
            policy.classify(url: URL(string: "https://api.internal.kiosk.example.com/v1/cart")!),
            .internalDomain
        )
        XCTAssertEqual(
            policy.classify(url: URL(string: "https://API.INTERNAL.KIOSK.EXAMPLE.COM/v1/cart")!),
            .internalDomain
        )
        XCTAssertEqual(
            policy.classify(url: URL(string: "https://cdn.public.example.com/img/sku1.png")!),
            .publicAssetDomain
        )

        // Attack vectors: subdomain, suffix spoof, prefix spoof, trailing dot, insecure HTTP, userinfo, non-HTTP scheme
        let blockedURLs = [
            "http://api.internal.kiosk.example.com/v1/cart",
            "https://sub.api.internal.kiosk.example.com/v1/cart",
            "https://api.internal.kiosk.example.com.evil.test/v1/cart",
            "https://evilapi.internal.kiosk.example.com/v1/cart",
            "https://api.internal.kiosk.example.com./v1/cart",
            "https://api.internal.kiosk.example.com@evil.test/v1/cart",
            "https://user:pass@api.internal.kiosk.example.com/v1/cart",
            "https://evil.external.test/steal",
            "ftp://api.internal.kiosk.example.com/file",
            "javascript:alert(1)",
            "file:///etc/passwd",
        ]
        for raw in blockedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(policy.classify(url: url), .blocked, "Expected blocked for \(raw)")
        }
    }

    func testDomainAllowlistFailsClosedOnOverlappingDomains() {
        let overlapping = DomainAllowlistPolicy(
            allowedInternalDomains: ["shared.example.com"],
            allowedPublicAssetDomains: ["shared.example.com"]
        )
        XCTAssertEqual(
            overlapping.classify(url: URL(string: "https://shared.example.com/data")!),
            .blocked
        )
    }

    func testDomainAllowlistEvaluateRedirect() {
        let policy = DomainAllowlistPolicy(config: makeNetworkConfig())
        let apiA = URL(string: "https://api.internal.kiosk.example.com/a")!
        let apiB = URL(string: "https://api.internal.kiosk.example.com/b")!
        let apiPort = URL(string: "https://api.internal.kiosk.example.com:8443/b")!
        let checkout = URL(string: "https://checkout.internal.kiosk.example.com/pay")!
        let cdn = URL(string: "https://cdn.public.example.com/img.png")!
        let evil = URL(string: "https://evil.example.net/steal")!

        XCTAssertEqual(policy.evaluateRedirect(from: apiA, to: apiB), .allowSameHost(classification: .internalDomain))
        XCTAssertEqual(policy.evaluateRedirect(from: apiA, to: apiPort), .allowCrossHostStripAuth(classification: .internalDomain))
        XCTAssertEqual(policy.evaluateRedirect(from: apiA, to: checkout), .allowCrossHostStripAuth(classification: .internalDomain))
        XCTAssertEqual(policy.evaluateRedirect(from: apiA, to: cdn), .allowCrossHostStripAuth(classification: .publicAssetDomain))
        XCTAssertEqual(policy.evaluateRedirect(from: apiA, to: evil), .block(host: "evil.example.net"))
    }

    // MARK: - SessionRequestRegistry

    func testSessionRequestRegistryRegisterCancelUnregisterAndLateRegistration() {
        let registry = SessionRequestRegistry()
        let cancelledBox = LockedBox<[String]>([])

        let t1 = registry.register(sessionId: "sess-1") { cancelledBox.withLock { $0.append("r1") } }
        let t2 = registry.register(sessionId: "sess-1") { cancelledBox.withLock { $0.append("r2") } }
        let t3 = registry.register(sessionId: "sess-2") { cancelledBox.withLock { $0.append("r3") } }

        XCTAssertTrue(registry.isSessionActive("sess-1"))
        XCTAssertTrue(registry.isSessionActive("sess-2"))
        XCTAssertEqual(registry.activeRequestCount(forSessionId: "sess-1"), 2)

        registry.unregister(t1)
        XCTAssertEqual(registry.activeRequestCount(forSessionId: "sess-1"), 1)

        let count = registry.cancelAll(forSessionId: "sess-1")
        XCTAssertEqual(count, 1)
        XCTAssertFalse(registry.isSessionActive("sess-1"))
        XCTAssertTrue(registry.isSessionEnded("sess-1"))
        XCTAssertTrue(registry.isSessionActive("sess-2"))
        XCTAssertEqual(cancelledBox.read(), ["r2"])

        // Late registration on an already-ended session must immediately invoke cancel()
        _ = registry.register(sessionId: "sess-1") { cancelledBox.withLock { $0.append("late") } }
        XCTAssertEqual(cancelledBox.read(), ["r2", "late"])

        registry.unregister(t2)
        registry.unregister(t3)
    }

    // MARK: - ReplayableBodyClassifier

    func testReplayableBodyClassifierExactBoundaries() {
        let exact1MiB = Data(repeating: 0x41, count: 1_048_576)
        let over1MiB = Data(repeating: 0x41, count: 1_048_577)

        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: nil, hasStream: false, contentLength: nil),
            .replayable
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: Data(), hasStream: false, contentLength: 0),
            .replayable
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: exact1MiB, hasStream: false, contentLength: 1_048_576),
            .replayable
        )
        XCTAssertTrue(
            ReplayableBodyClassifier.classify(body: exact1MiB, hasStream: false, contentLength: 1_048_576).isReplayable
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: over1MiB, hasStream: false, contentLength: 1_048_577),
            .oneShot
        )
        XCTAssertFalse(
            ReplayableBodyClassifier.classify(body: over1MiB, hasStream: false, contentLength: 1_048_577).isReplayable
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: Data("ok".utf8), hasStream: true, contentLength: 2),
            .oneShot
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: Data("ok".utf8), hasStream: false, contentLength: -1),
            .oneShot
        )
        XCTAssertEqual(
            ReplayableBodyClassifier.classify(body: nil, hasStream: false, contentLength: 128),
            .oneShot
        )
    }

    // MARK: - CustomerNetworkPolicyEngine

    func testInternalRequestInjectsBearerAssociateStateNoCookiesAndNoStore() async throws {
        let telemetry = RecordingTelemetrySink()
        let tokenProvider = MockTokenProvider(currentToken: "tok-internal-1")
        let transport = ScriptedTransport { req in
            HTTPResponse(
                statusCode: 200,
                headers: [
                    "Set-Cookie": "session=leaked; Path=/",
                    "Cache-Control": "public, max-age=3600",
                ],
                body: Data("{\"ok\":true}".utf8),
                finalURL: req.url
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider,
            telemetry: telemetry
        )
        engine.updateActiveCustomerSessionId("sess-A")
        engine.updateAssociateStateHeader(.draining)

        let req = HTTPRequest(
            url: URL(string: "https://api.internal.kiosk.example.com/v1/orders")!,
            method: "POST",
            headers: ["Cookie": "stale=1"],
            body: Data("{}".utf8)
        )
        let response = try await engine.execute(req)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertNil(response.headerValue(forName: "Set-Cookie"))
        XCTAssertEqual(response.headerValue(forName: "Cache-Control"), "no-store")

        let sent = try XCTUnwrap(transport.recordedRequests.first)
        XCTAssertEqual(sent.headerValue(forName: "Authorization"), "Bearer tok-internal-1")
        XCTAssertEqual(sent.headerValue(forName: AssociateStateHeader.headerName), "DRAINING")
        XCTAssertNil(sent.headerValue(forName: "Cookie"))
    }

    func testPublicAssetRequestStripsAuthAndPreservesCacheControl() async throws {
        let tokenProvider = MockTokenProvider(currentToken: "secret-tok")
        let transport = ScriptedTransport { req in
            HTTPResponse(
                statusCode: 200,
                headers: [
                    "Cache-Control": "public, max-age=86400",
                    "Set-Cookie": "cdn=1",
                ],
                body: Data([0x89, 0x50, 0x4E, 0x47]),
                finalURL: req.url
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )

        let req = HTTPRequest(
            url: URL(string: "https://cdn.public.example.com/items/123.png")!,
            headers: [
                "Authorization": "Bearer caller-injected",
                AssociateStateHeader.headerName: "ACTIVE",
                "Cookie": "sid=1",
            ]
        )
        let response = try await engine.execute(req, sessionId: "sess-1")

        XCTAssertEqual(response.headerValue(forName: "Cache-Control"), "public, max-age=86400")
        XCTAssertNil(response.headerValue(forName: "Set-Cookie"))
        let sent = try XCTUnwrap(transport.recordedRequests.first)
        XCTAssertNil(sent.headerValue(forName: "Authorization"))
        XCTAssertNil(sent.headerValue(forName: AssociateStateHeader.headerName))
        XCTAssertNil(sent.headerValue(forName: "Cookie"))
        let tokenCalls = await tokenProvider.validTokenCallCount
        XCTAssertEqual(tokenCalls, 0)
    }

    func testBlockedHostRejectedBeforeTransportAndEmitsTelemetry() async {
        let telemetry = RecordingTelemetrySink()
        let tokenProvider = MockTokenProvider()
        let transport = ScriptedTransport { req in
            XCTFail("Transport must not be called for blocked host")
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider,
            telemetry: telemetry
        )

        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://evil.tracker.test/pixel")!),
                sessionId: "sess-1"
            )
            XCTFail("Expected blockedHost error")
        } catch let error as KioskNetworkError {
            XCTAssertEqual(error, .blockedHost(host: "evil.tracker.test"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(transport.recordedRequests.isEmpty)
        XCTAssertTrue(telemetry.events.contains { $0.name == KioskMetricName.networkHostBlocked.rawValue })
    }

    func testCrossHostRedirectStripsAuthAndBlocksExternalRedirect() async throws {
        let telemetry = RecordingTelemetrySink()
        let tokenProvider = MockTokenProvider(currentToken: "tok-1")
        let transport = ScriptedTransport { req in
            if req.url.host == "api.internal.kiosk.example.com" {
                return HTTPResponse(
                    statusCode: 302,
                    headers: ["Location": "https://cdn.public.example.com/receipt.png"],
                    finalURL: req.url
                )
            }
            return HTTPResponse(
                statusCode: 200,
                headers: ["Cache-Control": "public, max-age=600"],
                body: Data("img".utf8),
                finalURL: req.url
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider,
            telemetry: telemetry
        )

        let res = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/receipt")!),
            sessionId: "sess-1"
        )
        XCTAssertEqual(res.statusCode, 200)
        XCTAssertEqual(transport.recordedRequests.count, 2)
        XCTAssertEqual(transport.recordedRequests[0].headerValue(forName: "Authorization"), "Bearer tok-1")
        XCTAssertNil(transport.recordedRequests[1].headerValue(forName: "Authorization"))
        XCTAssertNil(transport.recordedRequests[1].headerValue(forName: AssociateStateHeader.headerName))
        XCTAssertTrue(telemetry.events.contains { $0.name == KioskMetricName.networkRedirectAuthStripped.rawValue })

        // Unallowlisted redirect must be blocked
        let blockingTransport = ScriptedTransport { req in
            HTTPResponse(
                statusCode: 302,
                headers: ["Location": "https://attacker.evil.test/harvest"],
                finalURL: req.url
            )
        }
        let blockingEngine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: blockingTransport,
            tokenProvider: tokenProvider,
            telemetry: telemetry
        )
        do {
            _ = try await blockingEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/bounce")!),
                sessionId: "sess-2"
            )
            XCTFail("Expected redirectBlocked")
        } catch let error as KioskNetworkError {
            XCTAssertEqual(error, .redirectBlocked(host: "attacker.evil.test"))
        }
        XCTAssertEqual(blockingTransport.recordedRequests.count, 1)
    }

    func testSingleFlight401RetryAndOneShotBodySkip() async throws {
        let tokenProvider = MockTokenProvider(currentToken: "expired-tok", refreshedToken: "fresh-tok")
        let transport = ScriptedTransport { req in
            if req.headerValue(forName: "Authorization") == "Bearer expired-tok" {
                return HTTPResponse(statusCode: 401, finalURL: req.url)
            }
            return HTTPResponse(statusCode: 200, body: Data("ok".utf8), finalURL: req.url)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )
        engine.updateActiveCustomerSessionId("sess-401")

        // 10 concurrent 401s must coalesce into 1 refresh call
        let statuses = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<10 {
                group.addTask {
                    let res = try await engine.execute(
                        HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/item/\(i)")!)
                    )
                    return res.statusCode
                }
            }
            var results: [Int] = []
            for try await status in group {
                results.append(status)
            }
            return results
        }

        XCTAssertEqual(statuses, Array(repeating: 200, count: 10))
        let refreshes = await tokenProvider.refreshCallCount
        XCTAssertEqual(refreshes, 1)

        // One-shot streaming body must NOT be retried on 401
        let oneShotProvider = MockTokenProvider(currentToken: "expired-tok", refreshedToken: "fresh-tok")
        let oneShotTransport = ScriptedTransport { req in
            HTTPResponse(statusCode: 401, finalURL: req.url)
        }
        let oneShotEngine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: oneShotTransport,
            tokenProvider: oneShotProvider
        )
        let oneShotRes = try await oneShotEngine.execute(
            HTTPRequest(
                url: URL(string: "https://api.internal.kiosk.example.com/upload")!,
                method: "POST",
                body: Data("stream".utf8),
                isOneShotBody: true
            ),
            sessionId: "sess-stream"
        )
        XCTAssertEqual(oneShotRes.statusCode, 401)
        XCTAssertEqual(oneShotRes.headerValue(forName: "Cache-Control"), "no-store")
        XCTAssertEqual(oneShotTransport.recordedRequests.count, 1)
        let oneShotRefreshes = await oneShotProvider.refreshCallCount
        XCTAssertEqual(oneShotRefreshes, 0)
    }

    func testCancelAllCustomerRequestsPropagatesCancellationErrorMidFlight() async {
        let tokenProvider = MockTokenProvider()
        let started = LockedBox(false)
        let transport = ScriptedTransport { req in
            started.write(true)
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )
        engine.updateActiveCustomerSessionId("sess-cancel")

        let task = Task<Bool, Never> {
            do {
                _ = try await engine.execute(
                    HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/slow")!)
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }

        while !started.read() {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        engine.cancelAllCustomerRequests(forSessionId: "sess-cancel")
        let wasCancelled = await task.value
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(transport.cancelledCount, 1)
    }

    func testRedirectLoopCapThrowsTooManyRedirects() async {
        let tokenProvider = MockTokenProvider()
        let transport = ScriptedTransport { req in
            HTTPResponse(
                statusCode: 302,
                headers: ["Location": "https://api.internal.kiosk.example.com/loop"],
                finalURL: req.url
            )
        }
        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider,
            maxRedirects: 3
        )

        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/loop")!),
                sessionId: "sess-loop"
            )
            XCTFail("Expected tooManyRedirects")
        } catch let error as KioskNetworkError {
            XCTAssertEqual(error, .tooManyRedirects(limit: 3))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(transport.recordedRequests.count, 4)
    }

    func testRedirectMethodSemantics303ConvertsToGETWhile307PreservesPOST() async throws {
        let tokenProvider = MockTokenProvider()
        let transport = ScriptedTransport { req in
            if req.url.path == "/step1-303" {
                return HTTPResponse(
                    statusCode: 303,
                    headers: ["Location": "/step2"],
                    finalURL: req.url
                )
            }
            if req.url.path == "/step1-307" {
                return HTTPResponse(
                    statusCode: 307,
                    headers: ["Location": "/step2"],
                    finalURL: req.url
                )
            }
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }
        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )

        _ = try await engine.execute(
            HTTPRequest(
                url: URL(string: "https://api.internal.kiosk.example.com/step1-303")!,
                method: "POST",
                body: Data("payload".utf8)
            ),
            sessionId: "sess-303"
        )
        XCTAssertEqual(transport.recordedRequests[1].method, "GET")
        XCTAssertNil(transport.recordedRequests[1].body)

        _ = try await engine.execute(
            HTTPRequest(
                url: URL(string: "https://api.internal.kiosk.example.com/step1-307")!,
                method: "POST",
                body: Data("payload".utf8)
            ),
            sessionId: "sess-307"
        )
        XCTAssertEqual(transport.recordedRequests[3].method, "POST")
        XCTAssertEqual(transport.recordedRequests[3].body, Data("payload".utf8))
    }

    func testStaleSessionAndNoActiveCustomerSessionErrors() async {
        let tokenProvider = MockTokenProvider()
        let transport = ScriptedTransport { req in HTTPResponse(statusCode: 200, finalURL: req.url) }
        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )

        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/ping")!)
            )
            XCTFail("Expected noActiveCustomerSession")
        } catch let error as KioskNetworkError {
            XCTAssertEqual(error, .noActiveCustomerSession)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        engine.updateActiveCustomerSessionId("sess-current")
        do {
            _ = try await engine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/ping")!),
                sessionId: "sess-old"
            )
            XCTFail("Expected staleSession")
        } catch let error as KioskNetworkError {
            XCTAssertEqual(error, .staleSession(requestSessionId: "sess-old", activeSessionId: "sess-current"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAsyncAssociateStateHeaderProviderAnd401MaxOneRetry() async throws {
        let tokenProvider = MockTokenProvider(currentToken: "tok-1", refreshedToken: "tok-2")
        let transport = ScriptedTransport { req in
            HTTPResponse(statusCode: 401, finalURL: req.url)
        }
        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider,
            associateStateHeaderProvider: {
                await Task.yield()
                return .draining
            }
        )

        let res = try await engine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/protected")!),
            sessionId: "sess-1"
        )
        XCTAssertEqual(res.statusCode, 401)
        XCTAssertEqual(res.headerValue(forName: "Cache-Control"), "no-store")
        // Initial attempt + 1 retry max = 2 total transport calls
        XCTAssertEqual(transport.recordedRequests.count, 2)
        XCTAssertEqual(transport.recordedRequests[0].headerValue(forName: AssociateStateHeader.headerName), "DRAINING")
        XCTAssertEqual(transport.recordedRequests[1].headerValue(forName: "Authorization"), "Bearer tok-2")
    }

    func testLateExecuteForAlreadyEndedSessionThrowsCancellationWithoutDispatch() async {
        let tokenProvider = MockTokenProvider(currentToken: "tok-1")
        let transport = ScriptedTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }
        let engine = CustomerNetworkPolicyEngine(
            config: makeNetworkConfig(),
            transport: transport,
            tokenProvider: tokenProvider
        )

        engine.updateActiveCustomerSessionId("sess-ended")
        engine.cancelAllCustomerRequests(forSessionId: "sess-ended")
        engine.updateActiveCustomerSessionId(nil)

        let req = HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/v1/checkout")!)

        // Repeated sequential and concurrent late executions must all fail with CancellationError
        // without ever invoking tokenProvider or transport.send.
        for _ in 0..<10 {
            do {
                _ = try await engine.execute(req, sessionId: "sess-ended")
                XCTFail("Expected CancellationError for already-ended session")
            } catch is CancellationError {
                // Expected
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    do {
                        _ = try await engine.execute(req, sessionId: "sess-ended")
                        return false
                    } catch is CancellationError {
                        return true
                    } catch {
                        return false
                    }
                }
            }
            for await didCancel in group {
                XCTAssertTrue(didCancel)
            }
        }

        XCTAssertTrue(transport.recordedRequests.isEmpty, "Late execute on ended session must never reach transport.send")
        let tokenCalls = await tokenProvider.validTokenCallCount
        XCTAssertEqual(tokenCalls, 0, "Late execute on ended session must never invoke tokenProvider")
    }
}
