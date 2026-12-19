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

final class Tier2ConfigVerificationSLOBVA_FEAT14_FEAT15_FEAT16Tests: XCTestCase {

    // MARK: - FEAT-14: KioskHostConfig.validate() Negative Boundaries

    func test_T2_FEAT14_01_ConfigValidateRejectsOverlappingInternalAndPublicDomainsAndNonHTTPS() {
        // Baseline default config validates cleanly
        XCTAssertNoThrow(try E2EConfigFactory.makeConfig().validate())

        // 1. Overlapping internal & public asset domains must throw
        let overlapping = E2EConfigFactory.makeConfig(
            network: E2EConfigFactory.makeNetworkConfig(
                allowedInternalDomains: ["shared.kiosk.example.com"],
                allowedPublicAssetDomains: ["shared.kiosk.example.com"]
            )
        )
        XCTAssertThrowsError(
            try overlapping.validate(),
            "validate() must reject overlapping allowedInternalDomains and allowedPublicAssetDomains"
        )

        // 2. Non-HTTPS PFed issuer / endpoints must throw
        let httpIssuer = E2EConfigFactory.makeConfig(
            pfed: E2EConfigFactory.makePFedConfig(
                issuerUrl: URL(string: "http://auth.kiosk.example.com")!
            )
        )
        XCTAssertThrowsError(try httpIssuer.validate(), "validate() must reject non-HTTPS issuerUrl")

        let httpTokenEndpoint = E2EConfigFactory.makeConfig(
            pfed: E2EConfigFactory.makePFedConfig(
                tokenEndpoint: URL(string: "http://auth.kiosk.example.com/as/token.oauth2")!
            )
        )
        XCTAssertThrowsError(try httpTokenEndpoint.validate(), "validate() must reject non-HTTPS tokenEndpoint")

        // 3. Non-HTTPS timeclock status endpoint must throw
        let httpTimeclock = E2EConfigFactory.makeConfig(
            timeclock: E2EConfigFactory.makeTimeclockConfig(
                statusEndpointUrl: URL(string: "http://timeclock.kiosk.example.com/status")!
            )
        )
        XCTAssertThrowsError(try httpTimeclock.validate(), "validate() must reject non-HTTPS timeclock statusEndpointUrl")

        // 4. Empty clientId or empty allowedInternalDomains must throw
        let emptyClientId = E2EConfigFactory.makeConfig(
            pfed: E2EConfigFactory.makePFedConfig(clientId: "")
        )
        XCTAssertThrowsError(try emptyClientId.validate(), "validate() must reject empty clientId")

        let emptyInternal = E2EConfigFactory.makeConfig(
            network: E2EConfigFactory.makeNetworkConfig(allowedInternalDomains: [])
        )
        XCTAssertThrowsError(try emptyInternal.validate(), "validate() must reject empty allowedInternalDomains")
    }

    func test_T2_FEAT14_02_ConfigValidateRejectsZeroOrNegativeTimeoutsAndInvalidMultipliers() {
        let invalidConfigs: [(String, KioskHostConfig)] = [
            (
                "hardIdleTimeoutMs == 0",
                E2EConfigFactory.makeConfig(
                    customerSession: E2EConfigFactory.makeCustomerSessionConfig(hardIdleTimeoutMs: 0)
                )
            ),
            (
                "hardIdleTimeoutMs < 0",
                E2EConfigFactory.makeConfig(
                    customerSession: E2EConfigFactory.makeCustomerSessionConfig(hardIdleTimeoutMs: -1)
                )
            ),
            (
                "screenReaderMultiplier < 1.0",
                E2EConfigFactory.makeConfig(
                    customerSession: E2EConfigFactory.makeCustomerSessionConfig(screenReaderMultiplier: 0.5)
                )
            ),
            (
                "maxHoldDurationMs <= 0",
                E2EConfigFactory.makeConfig(
                    customerSession: E2EConfigFactory.makeCustomerSessionConfig(maxHoldDurationMs: 0)
                )
            ),
            (
                "crashCircuitBreakerCount <= 0",
                E2EConfigFactory.makeConfig(
                    customerSession: E2EConfigFactory.makeCustomerSessionConfig(crashCircuitBreakerCount: 0)
                )
            ),
            (
                "pollIntervalMs <= 0",
                E2EConfigFactory.makeConfig(
                    timeclock: E2EConfigFactory.makeTimeclockConfig(pollIntervalMs: 0)
                )
            ),
            (
                "offlineLogoutThresholdMs <= 0",
                E2EConfigFactory.makeConfig(
                    timeclock: E2EConfigFactory.makeTimeclockConfig(offlineLogoutThresholdMs: -100)
                )
            ),
            (
                "maxDrainDurationMs <= 0",
                E2EConfigFactory.makeConfig(
                    timeclock: E2EConfigFactory.makeTimeclockConfig(maxDrainDurationMs: 0)
                )
            ),
            (
                "maxRetryBodyBytes <= 0",
                E2EConfigFactory.makeConfig(
                    network: E2EConfigFactory.makeNetworkConfig(maxRetryBodyBytes: 0)
                )
            ),
        ]

        for (label, cfg) in invalidConfigs {
            XCTAssertThrowsError(try cfg.validate(), "validate() must reject invalid config: \(label)")
        }
    }

    // MARK: - FEAT-15: SandboxSnapshotVerifier Negative Isolation Assertions

    func test_T2_FEAT15_01_SandboxVerifierFailsOnResidualCustomerFileAndIgnoresPublicCDNCache() {
        let config = E2EConfigFactory.makeConfig()
        let inspector = FakeSandboxInspector(
            filesystemPaths: [
                "Library/Caches/com.kiosk.public-cdn-cache/sku-001.png",
                "Library/Preferences/com.kiosk.shell.plist",
            ]
        )
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/com.kiosk.public-cdn-cache"]
        )
        verifier.captureBaseline()

        // Adding a new file strictly inside excluded Public CDN cache MUST pass
        inspector.addFile("Library/Caches/com.kiosk.public-cdn-cache/sku-002.webp")
        let cleanResult = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertTrue(cleanResult.isClean, "Public CDN cache files must be excluded from residual filesystem failures")

        // Adding a residual customer file outside excluded subpaths MUST fail
        inspector.addFile("Documents/leaked-customer-cart.sqlite")
        let dirtyResult = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(dirtyResult.isClean, "Residual customer file must cause SandboxSnapshotVerifier to fail")
        XCTAssertTrue(
            dirtyResult.residualFiles.contains("Documents/leaked-customer-cart.sqlite"),
            "Verification diff must report the exact leaked file path"
        )
    }

    func test_T2_FEAT15_02_SandboxVerifierFailsOnResidualCookiesInternalCacheOrClipboard() {
        let config = E2EConfigFactory.makeConfig()
        let inspector = FakeSandboxInspector()
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/com.kiosk.public-cdn-cache"]
        )
        verifier.captureBaseline()

        // 1. Residual HTTP cookie -> fails
        inspector.setHTTPCookieCount(1)
        XCTAssertFalse(verifier.verifyCleanAfterCustomerTeardown().isClean)
        inspector.setHTTPCookieCount(0)

        // 2. Residual internal API cached URL -> fails
        inspector.addCachedURL("https://api.internal.kiosk.example.com/v1/customer-pii")
        XCTAssertFalse(verifier.verifyCleanAfterCustomerTeardown().isClean)
        inspector.removeCachedURL("https://api.internal.kiosk.example.com/v1/customer-pii")

        // 3. Residual clipboard content -> fails
        inspector.setClipboardHasContent(true)
        XCTAssertFalse(verifier.verifyCleanAfterCustomerTeardown().isClean)
        inspector.setClipboardHasContent(false)

        // All clean again -> passes
        XCTAssertTrue(verifier.verifyCleanAfterCustomerTeardown().isClean)
    }

    func test_T2_FEAT15_03_SandboxVerifierFailsOnResidualKeychainAuthKeysAfterAssociateLogout() {
        let config = E2EConfigFactory.makeConfig()
        let tokenStore = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens()
        )
        let inspector = FakeSandboxInspector(linkedTokenStore: tokenStore)
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains
        )
        verifier.captureBaseline()

        // Tokens still present in Keychain auth namespace -> associate logout check MUST fail
        let dirtyLogout = verifier.verifyCleanAfterAssociateLogout()
        XCTAssertFalse(dirtyLogout.isClean, "Residual Keychain auth keys must fail verifyCleanAfterAssociateLogout()")
        XCTAssertFalse(dirtyLogout.residualKeychainKeys.isEmpty)

        // Wipe auth namespace -> passes
        tokenStore.wipeAuthNamespace()
        let cleanLogout = verifier.verifyCleanAfterAssociateLogout()
        XCTAssertTrue(cleanLogout.isClean, "Clean Keychain auth namespace must pass verifyCleanAfterAssociateLogout()")
    }

    // MARK: - FEAT-16: Concurrency, Session Fencing, Telemetry PII-Free, Rapid Reset Monotonicity

    func test_T2_FEAT16_01_SingleFlight401MixedBatchWithOneShotAndNormalRequests() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                accessToken: "expired-batch-token",
                refreshToken: "rt-batch-1",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        transport.registerRoute(
            pathContains: "token.oauth2",
            delay: .virtualClock(clock, milliseconds: 500)
        ) { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: "fresh-batch-token",
                refreshToken: "rt-batch-2",
                expiresInSec: 300
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            let auth = ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers)
            if auth == "Bearer fresh-batch-token" {
                return ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"ok":true}"#)
            }
            return ScriptedHTTPTransport.unauthorizedResponse(for: req)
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
        await engine.updateActiveCustomerSessionId("sess-mixed-401")

        // Launch 4 normal requests + 1 one-shot streaming request concurrently
        let normalTasks: [Task<HTTPResponse, Error>] = (0..<4).map { idx in
            Task {
                try await engine.execute(
                    HTTPRequest(
                        url: URL(string: "https://api.internal.kiosk.example.com/v1/item/\(idx)")!,
                        method: "GET"
                    )
                )
            }
        }
        let oneShotTask = Task {
            try await engine.execute(
                HTTPRequest(
                    url: URL(string: "https://api.internal.kiosk.example.com/v1/upload")!,
                    method: "POST",
                    body: Data("stream".utf8),
                    isOneShotBody: true
                )
            )
        }

        _ = await clock.waitForPendingWaiters(atLeast: 1)
        await clock.advanceAndYield(byMs: 500)

        for task in normalTasks {
            let res = try await task.value
            XCTAssertEqual(res.statusCode, 200, "Normal requests must replay and succeed with 200 after single-flight refresh")
        }
        let oneShotRes = try await oneShotTask.value
        XCTAssertEqual(oneShotRes.statusCode, 401, "One-shot streaming request must NOT be replayed")
        XCTAssertEqual(
            transport.requests(withPathContaining: "token.oauth2").count,
            1,
            "Single-flight coordinator must execute exactly ONE token refresh for the entire 401 batch"
        )
    }

    func test_T2_FEAT16_02_RetiringSessionStaleEndSessionDoesNotTearDownNextCustomerSession() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeConfig()

        presenter.scriptSuccess(authorizationCode: "code-fence")
        let idToken = E2EConfigFactory.makeAssociateIDToken()
        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: E2EConfigFactory.makeAccessTokenJWT(),
                refreshToken: "rt-fence",
                idToken: idToken,
                expiresInSec: 3600
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()
        guard case .active(let session1Id, _) = await lifecycle.customerState else {
            return XCTFail("Expected session 1 ACTIVE")
        }

        // End session 1 -> boots session 2 into READY, then activate session 2
        await lifecycle.endSession(.completed, expectedSessionId: session1Id)
        await lifecycle.notifyActivity()
        guard case .active(let session2Id, _) = await lifecycle.customerState else {
            return XCTFail("Expected session 2 ACTIVE")
        }
        XCTAssertNotEqual(session1Id, session2Id)

        let teardownCountBeforeStale = runtimeHost.tornDownSessions.count

        // Stale endSession referencing retiring session1Id MUST be ignored (fenced)
        await lifecycle.endSession(.error, expectedSessionId: session1Id)

        if case .active(let currentId, _) = await lifecycle.customerState {
            XCTAssertEqual(currentId, session2Id, "Stale endSession for session 1 must NOT tear down session 2")
        } else {
            XCTFail("Session 2 must remain ACTIVE after stale endSession from session 1")
        }
        XCTAssertEqual(runtimeHost.tornDownSessions.count, teardownCountBeforeStale)
    }

    func test_T2_FEAT16_03_TelemetryMetricsNeverEmitRawTokensOrAssociatePII() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let secretAccessToken = E2EConfigFactory.makeAccessTokenJWT(subject: "assoc-pii-999")
        let secretRefreshToken = "rt-super-secret-9999"
        let profile = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-pii-999",
            displayName: "Sensitive Associate Name"
        )
        let idToken = E2EConfigFactory.makeAssociateIDToken(profile: profile)

        presenter.scriptSuccess(authorizationCode: "code-pii-check")
        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: secretAccessToken,
                refreshToken: secretRefreshToken,
                idToken: idToken,
                expiresInSec: 3600
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        transport.registerRoute(pathContains: "revoke_token") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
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
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()
        await lifecycle.endSession(.completed)
        await lifecycle.requestAssociateLogout()

        XCTAssertFalse(telemetry.events.isEmpty, "Lifecycle should emit operational telemetry events")
        let violations = telemetry.findPIIViolations(
            forbiddenSubstrings: [secretAccessToken, secretRefreshToken, idToken, profile.displayName]
        )
        XCTAssertTrue(
            violations.isEmpty,
            "Telemetry emitted raw tokens or PII: \(violations.joined(separator: "; "))"
        )
    }

    func test_T2_FEAT16_04_RapidBackToBackCustomerResetCyclesRemainMonotonicAndLeakFree() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeConfig()

        presenter.scriptSuccess(authorizationCode: "code-rapid-reset")
        let idToken = E2EConfigFactory.makeAssociateIDToken()
        transport.registerRoute(pathContains: "token.oauth2") { req in
            let body = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: E2EConfigFactory.makeAccessTokenJWT(),
                refreshToken: "rt-rapid-reset",
                idToken: idToken,
                expiresInSec: 3600
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: body)
        }
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )

        try await lifecycle.startAssociateLogin()
        var seenSessionIds: Set<String> = []
        let cycles = 25

        for _ in 0..<cycles {
            await lifecycle.notifyActivity()
            guard case .active(let sid, _) = await lifecycle.customerState else {
                return XCTFail("Expected ACTIVE state in rapid reset cycle")
            }
            XCTAssertTrue(seenSessionIds.insert(sid).inserted, "Every customer session must receive a unique sessionId")
            await lifecycle.endSession(.completed, expectedSessionId: sid)
        }

        XCTAssertEqual(seenSessionIds.count, cycles)
        XCTAssertEqual(runtimeHost.tornDownSessions.count, cycles)
        XCTAssertGreaterThanOrEqual(sanitizer.clearClipboardCount, cycles)
        XCTAssertGreaterThanOrEqual(sanitizer.stopSpeechSynthesisCount, cycles)
    }
}
