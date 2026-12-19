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
import KioskVerification
import E2ETestSupport

final class FEAT16_VerificationAndSoakSLOsTier1Tests: XCTestCase {

    func test_T1_FEAT16_01_DirtyCustomerResetCanaryClearsStateAndPreservesPublicCDNCache() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let tokenStore = InMemoryTokenStore()
        let shellTransport = ScriptedHTTPTransport()
        let customerTransport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let inspector = FakeSandboxInspector(
            filesystemPaths: [
                "Library/Preferences/kiosk.shell.plist",
                "Library/Caches/kiosk-public-cdn/sku-1.png",
            ],
            cachedURLs: ["https://cdn.public.kiosk.example.com/sku-1.png"],
            clipboardHasContent: false,
            linkedTokenStore: tokenStore
        )
        let sanitizer = FakeOSSanitizer(onClearClipboard: {
            inspector.setClipboardHasContent(false)
        })
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-canary-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "canary-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "canary-code-01")
        shellTransport.enqueueResponse(forPathContaining: "/as/token.oauth2", statusCode: 200, body: tokenPayload)
        customerTransport.registerRoute(
            host: "api.internal.kiosk.example.com",
            delay: .virtualClock(clock, milliseconds: 15_000)
        ) { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let auth = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: shellTransport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )
        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: shellTransport,
            clock: clock,
            telemetry: telemetry
        )
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: customerTransport,
            tokenProvider: tokenManager,
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )
        verifier.captureBaseline()

        let lifecycle = KioskLifecycleController(
            config: config,
            authController: auth,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        let sessionId = try XCTUnwrap(runtimeHost.mountedSessionIds.first)
        await lifecycle.notifyActivity()

        // Dirty clipboard + slow in-flight internal API call + public CDN asset
        inspector.setClipboardHasContent(true)
        inspector.addFile("Library/Caches/kiosk-public-cdn/sku-2.png")

        let slowURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/slow-checkout"))
        let expectedSlowDeadline = clock.nowMonotonicMs + 15_000
        let slowTask = Task {
            try await networkEngine.execute(HTTPRequest(url: slowURL, method: "POST", body: Data("{}".utf8)), sessionId: sessionId)
        }
        let slowReady = await clock.waitForCondition(timeoutMs: 5_000) {
            customerTransport.activeCallCount >= 1
                && clock.hasPendingWaiter(withDeadlineMs: expectedSlowDeadline)
        }
        guard slowReady else {
            slowTask.cancel()
            clock.cancelAllWaiters()
            XCTFail("Timed out waiting for slow internal request to enter customerTransport and park on virtual clock")
            return
        }

        await lifecycle.endSession(.canceled)
        await clock.advanceAndYield(byMs: 15_000, yields: 20)

        do {
            _ = try await slowTask.value
            XCTFail("Expected slow internal request to be cancelled on customer reset")
        } catch {
            // Expected cancellation
        }

        XCTAssertGreaterThanOrEqual(customerTransport.cancelledCallCount, 1)
        XCTAssertGreaterThanOrEqual(sanitizer.clearClipboardCount, 1)
        XCTAssertTrue(verifier.verifyCleanAfterCustomerTeardown().isClean)
        XCTAssertEqual(runtimeHost.mountedSessionIds.count, 2)
    }

    func test_T1_FEAT16_02_AirshipPushDrainCanaryCompletesCheckoutAndLogsAssociateOut() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 2_000_000)
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-canary-02")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "canary-rt-02",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "canary-code-02")
        transport.enqueueResponse(forPathContaining: "/as/token.oauth2", statusCode: 200, body: tokenPayload)
        transport.registerRoute(pathContains: "/shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }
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
        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        let timeclockClient = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let shiftCoordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: tokenManager,
            airship: airship,
            clock: clock,
            delegate: lifecycle,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        await shiftCoordinator.start(for: profile)
        defer { Task { await shiftCoordinator.stop() } }

        let sessionId = try XCTUnwrap(runtimeHost.mountedSessionIds.first)
        await lifecycle.notifyActivity()

        airship.simulateSilentPushTickle()
        await clock.advanceAndYield(byMs: 0, yields: 24)

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: tokenManager,
            associateStateHeaderProvider: {
                let state = await lifecycle.associateState
                if case .draining = state { return .draining }
                return .active
            },
            telemetry: telemetry
        )

        let checkoutURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/finalize"))
        _ = try await engine.execute(HTTPRequest(url: checkoutURL, method: "POST", body: Data("{}".utf8)), sessionId: sessionId)

        let checkoutReq = try XCTUnwrap(transport.requests(forHost: "api.internal.kiosk.example.com").first)
        XCTAssertEqual(
            ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: checkoutReq.headers),
            "DRAINING"
        )

        await lifecycle.endSession(.completed)

        let finalAssocState = await lifecycle.associateState
        XCTAssertEqual(finalAssocState, .loggedOut)
        XCTAssertNil(airship.currentAssociateId)
        XCTAssertEqual(transport.requests(withPathContaining: "/as/revoke_token.oauth2").count, 1)
    }

    func test_T1_FEAT16_03_Parallel401AndCrossHost302RedirectCanarySucceeds() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 3_000_000)
        let initialTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "canary-stale-token",
            refreshToken: "canary-refresh-token",
            expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
        )
        let tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let refreshedPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "canary-fresh-token",
            refreshToken: "canary-refresh-token-v2",
            expiresInSec: 300
        )
        transport.registerRoute(
            pathContains: "/as/token.oauth2",
            delay: .realNanoseconds(10_000_000)
        ) { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, body: refreshedPayload)
        }
        let redirectAssetURL = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/asset.png"))
        transport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/v1/parallel") { req in
            if ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers) == "Bearer canary-fresh-token" {
                return ScriptedHTTPTransport.response(for: req, statusCode: 200)
            }
            return ScriptedHTTPTransport.unauthorizedResponse(for: req)
        }
        transport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/v1/redirect") { req in
            ScriptedHTTPTransport.redirectResponse(
                for: req,
                statusCode: 302,
                location: redirectAssetURL
            )
        }
        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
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
            for idx in 0..<10 {
                let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/parallel/\(idx)"))
                group.addTask {
                    try await engine.execute(HTTPRequest(url: url, method: "GET"), sessionId: "sess-canary-401")
                }
            }
            var out: [HTTPResponse] = []
            for try await res in group { out.append(res) }
            return out
        }

        XCTAssertEqual(responses.count, 10)
        XCTAssertTrue(responses.allSatisfy { $0.statusCode == 200 })
        XCTAssertEqual(transport.requests(withPathContaining: "/as/token.oauth2").count, 1)

        let redirectURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/redirect"))
        let redirectRes = try await engine.execute(HTTPRequest(url: redirectURL, method: "GET"), sessionId: "sess-canary-401")
        XCTAssertEqual(redirectRes.statusCode, 200)

        let cdnReq = try XCTUnwrap(transport.requests(forHost: "cdn.public.kiosk.example.com").first)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: cdnReq.headers))
    }

    func test_T1_FEAT16_04_MultiCycleSessionSoakMeetsRecoveryLatencySLOAndZeroLeaks() async throws {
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

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-soak-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "soak-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 3_600
        )
        presenter.scriptSuccess(authorizationCode: "soak-code")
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
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()

        var seenSessionIds = Set<String>()
        for _ in 0..<50 {
            if let currentId = runtimeHost.activeSessionId {
                seenSessionIds.insert(currentId)
            }
            await lifecycle.notifyActivity()
            await lifecycle.endSession(.completed)
        }

        await lifecycle.requestAssociateLogout()

        XCTAssertEqual(seenSessionIds.count, 50)
        XCTAssertEqual(clock.pendingWaiterCount, 0)

        let recoveryEvents = telemetry.events(named: "kiosk.session.recovery_ms")
        XCTAssertGreaterThanOrEqual(recoveryEvents.count, 50)
        for event in recoveryEvents {
            if case let .double(ms) = event.attributes["duration_ms"] {
                XCTAssertLessThanOrEqual(ms, 1_500.0)
            } else if case let .int(ms) = event.attributes["duration_ms"] {
                XCTAssertLessThanOrEqual(ms, 1_500)
            } else {
                XCTFail("Expected numeric duration_ms in kiosk.session.recovery_ms telemetry payload, got \(String(describing: event.attributes["duration_ms"]))")
            }
        }
        XCTAssertTrue(telemetry.isPIIFree)
    }
}
