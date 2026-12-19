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
#if canImport(KioskVerification)
import KioskVerification
#endif

/// PRD §7 Scenario 1: Dirty Customer Reset Canary, Monotonic Idle Kill Switch (with VoiceOver 2.5×),
/// Non-Extendable 90s Hold Watchdog, and Associate Logout Keychain Wipe.
final class DirtyCustomerResetCanaryTests: XCTestCase {
    func testDirtyCustomerResetCancelsInFlightHTTPWipesSandboxAndPreservesPublicCDNCache() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(telemetry: telemetry)

        let idToken = makeTestJWT()
        let slowRequestStarted = LockedBox(false)
        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-1",
                    "refresh_token": "tok-refresh-1",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.path.contains("/as/revoke_token.oauth2") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
            }
            if request.url.path.contains("/slow-checkout") {
                slowRequestStarted.write(true)
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return makeJSONResponse(url: request.url, object: ["ok": true])
            }
            return makeJSONResponse(url: request.url, object: ["ok": true])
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
        let requestRegistry = SessionRequestRegistry()
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            telemetry: telemetry,
            requestRegistry: requestRegistry
        )
        let runtimeHost = StubCustomerRuntimeHost()
        let sanitizer = StubOSSanitizer()
        let sandboxInspector = StubSandboxInspector(tokenStore: tokenStore, sanitizer: sanitizer)
        let verifier = SandboxSnapshotVerifier(
            inspector: sandboxInspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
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
        KioskHost.bind(lifecycle)
        defer { KioskHost.bind(nil) }

        try await lifecycle.startAssociateLogin()
        let session1 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)

        // Capture clean baseline (public CDN cache already exists and is excluded).
        verifier.captureBaseline()

        // Activate customer session (READY -> ACTIVE).
        await lifecycle.notifyActivity()

        // Dirty clipboard, TTS, and customer scratch file; register peripheral teardown listener.
        sanitizer.dirtyClipboardAndTTS()
        sandboxInspector.addFile("tmp/customer-session-receipt.tmp")
        let listenerFired = LockedBox(false)
        let listenerToken = KioskHost.addTeardownListener {
            listenerFired.write(true)
            sandboxInspector.removeCustomerFiles(prefix: "tmp/customer-session-")
        }
        defer { listenerToken.cancel() }

        // Start slow in-flight internal API request tagged with session1.
        let slowTask = Task {
            try await networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.example.com/slow-checkout")!),
                sessionId: session1
            )
        }
        for _ in 0..<50 where !slowRequestStarted.read() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(slowRequestStarted.read())

        // Trigger customer cancel reset.
        await lifecycle.endSession(.canceled, expectedSessionId: session1)

        // Verify slow in-flight HTTP request was deterministically canceled.
        do {
            _ = try await slowTask.value
            XCTFail("Expected slow customer HTTP request to be canceled on teardown")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertTrue(listenerFired.read(), "Synchronous teardown listener must fire")
        XCTAssertFalse(sanitizer.clipboardHasContent, "Clipboard must be wiped")
        XCTAssertFalse(sanitizer.ttsSpeaking, "TTS must be stopped")
        XCTAssertEqual(requestRegistry.activeRequestCount(forSessionId: session1), 0)

        // SandboxSnapshotVerifier must pass while public CDN cache survives and associate Keychain remains intact.
        let customerResult = await verifier.verifyCleanAfterCustomerTeardownAsync()
        XCTAssertTrue(customerResult.isClean, "Residual customer state found: \(customerResult)")
        XCTAssertTrue(sandboxInspector.allFiles.contains("Library/Caches/kiosk-public-cdn/logo.png"))

        let session2 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)
        XCTAssertNotEqual(session1, session2, "Next READY session must boot with a fresh sessionId")

        // Associate logout wipes Keychain auth keys completely.
        await lifecycle.requestAssociateLogout()
        let logoutResult = await verifier.verifyCleanAfterAssociateLogoutAsync()
        XCTAssertTrue(logoutResult.isClean, "Residual auth state found after logout: \(logoutResult)")
    }

    func testMonotonicIdleTimeoutVoiceOverMultiplierAndNonExtendableHoldWatchdog() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(
            hardIdleTimeoutMs: 60_000,
            screenReaderMultiplier: 2.5,
            maxHoldDurationMs: 90_000,
            telemetry: telemetry
        )

        let idToken = makeTestJWT()
        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-idle",
                    "refresh_token": "tok-refresh-idle",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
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
        let runtimeHost = StubCustomerRuntimeHost()
        let sanitizer = StubOSSanitizer()
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: nil,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        let session1 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)

        // 1. Standard 60s monotonic idle kill switch.
        let reg1 = clock.waiterRegistrationCount
        await lifecycle.notifyActivity()
        await clock.waitForNewWaiter(after: reg1)
        clock.advance(by: 59_000)
        await Task.yield()
        XCTAssertEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session1)

        clock.advance(by: 1_500)
        for _ in 0..<100 {
            if case .ready(let nextId) = lifecycle.currentSnapshot.customerState, nextId != session1 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session1)
        XCTAssertEqual(telemetry.count(named: KioskMetricName.sessionIdleTimeout.rawValue), 1)

        // 2. VoiceOver active -> 2.5x multiplier (150s).
        sanitizer.setScreenReaderActive(true)
        let session2 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)
        let reg2 = clock.waiterRegistrationCount
        await lifecycle.notifyActivity()
        await clock.waitForNewWaiter(after: reg2)

        clock.advance(by: 100_000)
        await Task.yield()
        XCTAssertEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session2, "Must stay active past 60s under VoiceOver 2.5x")

        clock.advance(by: 51_000)
        for _ in 0..<100 {
            if case .ready(let nextId) = lifecycle.currentSnapshot.customerState, nextId != session2 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session2)

        // 3. Non-extendable 90s hold watchdog defers idle reset and cannot be extended by repeated setHoldTeardown(true).
        sanitizer.setScreenReaderActive(false)
        let session3 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)
        let reg3 = clock.waiterRegistrationCount
        await lifecycle.notifyActivity()
        await clock.waitForNewWaiter(after: reg3)

        let regHold = clock.waiterRegistrationCount
        await lifecycle.setHoldTeardown(true)
        await clock.waitForNewWaiter(after: regHold)

        // Advance 65s: idle timeout fires but is deferred because hold is active.
        clock.advance(by: 65_000)
        try await Task.sleep(nanoseconds: 15_000_000)
        // Attempt to extend hold at t=65s (must be ignored/non-extendable).
        await lifecycle.setHoldTeardown(true)
        try await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session3, "Hold must defer idle teardown")

        // Advance 26s (total 91s from original hold start) -> watchdog unconditionally expires and tears down.
        clock.advance(by: 26_000)
        for _ in 0..<100 {
            if case .ready(let nextId) = lifecycle.currentSnapshot.customerState, nextId != session3 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotEqual(lifecycle.currentSnapshot.activeCustomerSessionId, session3)
        XCTAssertEqual(telemetry.count(named: KioskMetricName.sessionHoldWatchdogExpired.rawValue), 1)
    }
}
