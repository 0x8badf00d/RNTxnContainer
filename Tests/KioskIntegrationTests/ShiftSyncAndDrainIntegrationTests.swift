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
#if canImport(KioskTimeclock)
import KioskTimeclock
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif

/// PRD §7 Scenario 2: Airship Silent Push + Foreground + 5m Poll Mid-Checkout Drain,
/// 2s Debounce Coalescing, `X-Kiosk-Associate-State: ACTIVE -> DRAINING`, 5m Drain Cap,
/// 15m Monotonic Offline Fail-Closed (Respecting Active Hold), and Airship/PFed/Keychain Wipe.
final class ShiftSyncAndDrainIntegrationTests: XCTestCase {
    func testAirshipPushForegroundPollCoalescingAndMidCheckoutDrainToLogout() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(
            pollIntervalMs: 300_000,
            offlineLogoutThresholdMs: 900_000,
            maxDrainDurationMs: 300_000,
            debounceWindowMs: 2_000,
            telemetry: telemetry
        )

        let idToken = makeTestJWT()
        let shiftStatusBox = LockedBox<String>("CLOCKED_IN")
        let capturedAssociateStateHeaders = LockedBox<[String]>([])

        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-drain",
                    "refresh_token": "tok-refresh-drain",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.path.contains("/as/revoke_token.oauth2") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
            }
            if request.url.path.contains("/shift/status") {
                return makeJSONResponse(url: request.url, object: ["status": shiftStatusBox.read()])
            }
            if request.url.host?.lowercased() == "api.internal.example.com" {
                if let header = request.headers["X-Kiosk-Associate-State"] {
                    capturedAssociateStateHeaders.withLock { $0.append(header) }
                }
                return makeJSONResponse(url: request.url, object: ["ok": true])
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let airship = StubAirshipBridge()
        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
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
        let runtimeHost = StubCustomerRuntimeHost()
        let sanitizer = StubOSSanitizer()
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
        let timeclockClient = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let shiftSync = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airship,
            clock: clock,
            delegate: lifecycle,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        let profile = try XCTUnwrap(lifecycle.currentSnapshot.activeProfile)
        await shiftSync.start(for: profile)
        defer { Task { await shiftSync.stop() } }

        let session1 = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)
        await lifecycle.notifyActivity()

        // Internal API call while ACTIVE must carry X-Kiosk-Associate-State: ACTIVE.
        _ = try await networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.example.com/cart")!),
            sessionId: session1
        )
        XCTAssertEqual(capturedAssociateStateHeaders.read().last, "ACTIVE")

        // Flip T&A status to CLOCKED_OUT and fire Airship silent push + foreground + periodic poll
        // within the 2s debounce window -> must coalesce to exactly 1 /shift/status HTTP call.
        shiftStatusBox.write("CLOCKED_OUT")
        let beforeShiftCalls = transport.requests(matchingPathContains: "/shift/status").count

        airship.simulateSilentPushTickle()
        await shiftSync.triggerCheck(.foreground)
        await shiftSync.triggerCheck(.periodicPoll)

        for _ in 0..<40 {
            if case .draining = lifecycle.currentSnapshot.associateState {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let afterShiftCalls = transport.requests(matchingPathContains: "/shift/status").count
        XCTAssertEqual(afterShiftCalls - beforeShiftCalls, 1, "2s debounce must coalesce push + foreground + poll into 1 check")

        guard case .draining = lifecycle.currentSnapshot.associateState else {
            XCTFail("Expected .draining state during active checkout, got \(lifecycle.currentSnapshot.associateState)")
            return
        }

        // Subsequent internal API call during drain must stamp X-Kiosk-Associate-State: DRAINING.
        _ = try await networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.example.com/checkout/complete")!),
            sessionId: session1
        )
        XCTAssertEqual(capturedAssociateStateHeaders.read().last, "DRAINING")

        let prebootsBeforeEnd = runtimeHost.prebootedSessionIds.count

        // Customer finishes checkout -> associate logs out immediately WITHOUT pre-booting next RCTHost.
        await lifecycle.endSession(.completed, expectedSessionId: session1)

        XCTAssertEqual(lifecycle.currentSnapshot.associateState, .loggedOut)
        XCTAssertEqual(runtimeHost.prebootedSessionIds.count, prebootsBeforeEnd, "Must NOT pre-boot next RCTHost when logoutOnReset is set")
        XCTAssertGreaterThanOrEqual(airship.resetCount, 1, "Airship associate binding must be reset on logout")
        XCTAssertGreaterThanOrEqual(transport.requests(matchingPathContains: "/as/revoke_token.oauth2").count, 1, "Refresh token must be revoked at PFed")
        XCTAssertTrue(try tokenStore.snapshotAuthNamespaceKeys().isEmpty, "Keychain auth namespace must be empty after logout")
    }

    func testOfflineFailClosedRespectsActiveHoldAndLogsOutWhenHoldReleases() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(
            pollIntervalMs: 300_000,
            offlineLogoutThresholdMs: 900_000,
            debounceWindowMs: 2_000,
            networkRetryDelayMs: 5_000,
            telemetry: telemetry
        )

        let idToken = makeTestJWT()
        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-offline",
                    "refresh_token": "tok-refresh-offline",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.path.contains("/shift/status") {
                throw URLError(.notConnectedToInternet)
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let airship = StubAirshipBridge()
        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
            airship: airship,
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
        let timeclockClient = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let shiftSync = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airship,
            clock: clock,
            delegate: lifecycle,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        let profile = try XCTUnwrap(lifecycle.currentSnapshot.activeProfile)
        let regPoll = clock.waiterRegistrationCount
        await shiftSync.start(for: profile)
        await clock.waitForNewWaiter(after: regPoll)
        defer { Task { await shiftSync.stop() } }

        // Advance monotonic clock close to the 15m offline threshold (890s) BEFORE engaging the 90s hold.
        // Complete the triggered periodic poll's 5s retry at 895s (< 900s) so no check is in-flight.
        let regPollRetry = clock.waiterRegistrationCount
        clock.advance(by: 890_000)
        await clock.waitForNewWaiter(after: regPollRetry)
        let regNextPoll = clock.waiterRegistrationCount
        clock.advance(by: 5_000)
        await clock.waitForNewWaiter(after: regNextPoll)
        XCTAssertNotEqual(lifecycle.currentSnapshot.associateState, .loggedOut, "Must not fail closed before 15m threshold")

        // Now activate customer session and engage the 90s EMV PIN pad hold.
        let regIdle = clock.waiterRegistrationCount
        await lifecycle.notifyActivity()
        await clock.waitForNewWaiter(after: regIdle)

        let regHold = clock.waiterRegistrationCount
        await lifecycle.setHoldTeardown(true)
        await clock.waitForNewWaiter(after: regHold)

        // Advance 10s (total offline elapsed = 905s >= 900s, while hold elapsed = 10s < 90s watchdog).
        clock.advance(by: 10_000)
        let regFgRetry = clock.waiterRegistrationCount
        let checkTask = Task {
            await shiftSync.triggerCheck(.foreground)
        }
        await clock.waitForNewWaiter(after: regFgRetry)
        // Advance 5s to complete the single retry (total hold elapsed = 15s < 90s watchdog).
        clock.advance(by: 5_000)
        await checkTask.value

        // While hold is active (15s < 90s), associate must NOT be forcibly logged out yet.
        XCTAssertNotEqual(lifecycle.currentSnapshot.associateState, .loggedOut, "Offline fail-closed must respect active EMV hold")

        // Release hold -> deferred offline fail-closed logout executes immediately.
        await lifecycle.setHoldTeardown(false)
        for _ in 0..<50 where lifecycle.currentSnapshot.associateState != .loggedOut {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(lifecycle.currentSnapshot.associateState, .loggedOut)
        XCTAssertGreaterThanOrEqual(telemetry.count(named: KioskMetricName.timeclockOfflineLogout.rawValue), 1)
    }

    func testDrainCapExpiresAfterFiveMinutesAndForcesAssociateLogout() async throws {
        let clock = ManualMonotonicClock()
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(
            pollIntervalMs: 300_000,
            offlineLogoutThresholdMs: 900_000,
            maxDrainDurationMs: 300_000,
            debounceWindowMs: 2_000,
            telemetry: telemetry
        )

        let idToken = makeTestJWT()
        let shiftStatusBox = LockedBox<String>("CLOCKED_IN")

        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-drain-cap",
                    "refresh_token": "tok-refresh-drain-cap",
                    "id_token": idToken,
                    "expires_in": 3600
                ])
            }
            if request.url.path.contains("/as/revoke_token.oauth2") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
            }
            if request.url.path.contains("/shift/status") {
                return makeJSONResponse(url: request.url, object: ["status": shiftStatusBox.read()])
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let airship = StubAirshipBridge()
        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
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
        let runtimeHost = StubCustomerRuntimeHost()
        let sanitizer = StubOSSanitizer()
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
        let timeclockClient = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let shiftSync = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airship,
            clock: clock,
            delegate: lifecycle,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        let profile = try XCTUnwrap(lifecycle.currentSnapshot.activeProfile)
        let regPoll = clock.waiterRegistrationCount
        await shiftSync.start(for: profile)
        await clock.waitForNewWaiter(after: regPoll)
        defer { Task { await shiftSync.stop() } }

        // Activate customer session so CLOCKED_OUT enters .draining instead of immediate logout.
        let regIdle = clock.waiterRegistrationCount
        await lifecycle.notifyActivity()
        await clock.waitForNewWaiter(after: regIdle)

        let prebootsBeforeDrain = runtimeHost.prebootedSessionIds.count

        // Transition shift to CLOCKED_OUT and wait for the 5-minute drain cap timer to register.
        shiftStatusBox.write("CLOCKED_OUT")
        let regDrain = clock.waiterRegistrationCount
        await shiftSync.triggerCheck(.foreground)
        await clock.waitForNewWaiter(after: regDrain)

        guard case .draining = lifecycle.currentSnapshot.associateState else {
            XCTFail("Expected .draining state during active checkout, got \(lifecycle.currentSnapshot.associateState)")
            return
        }

        // Keep the customer actively interacting every 50s (< 60s idle timeout) up to 250s (< 300s drain cap).
        for _ in 0..<5 {
            clock.advance(by: 50_000)
            let regKeepAlive = clock.waiterRegistrationCount
            await lifecycle.notifyActivity()
            await clock.waitForNewWaiter(after: regKeepAlive)
        }
        guard case .draining = lifecycle.currentSnapshot.associateState else {
            XCTFail("Associate must still be .draining at 250s (< 300s maxDrainDurationMs)")
            return
        }

        // Advance another 51s (total drain elapsed = 301s > 300s maxDrainDurationMs, while idle = 51s < 60s).
        clock.advance(by: 51_000)
        for _ in 0..<50 where lifecycle.currentSnapshot.associateState != .loggedOut {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(lifecycle.currentSnapshot.associateState, .loggedOut, "5m drain cap must force associate logout")
        XCTAssertEqual(telemetry.count(named: KioskMetricName.timeclockDrainExpired.rawValue), 1, "Must emit kiosk.timeclock.drain_expired")
        XCTAssertEqual(telemetry.count(named: KioskMetricName.sessionIdleTimeout.rawValue), 0, "Logout must be caused by drain cap, not idle timeout")
        XCTAssertEqual(runtimeHost.prebootedSessionIds.count, prebootsBeforeDrain, "Must NOT pre-boot next RCTHost after drain cap logout")
        XCTAssertGreaterThanOrEqual(airship.resetCount, 1, "Airship binding must be reset on drain cap logout")
        XCTAssertGreaterThanOrEqual(transport.requests(matchingPathContains: "/as/revoke_token.oauth2").count, 1, "Refresh token must be revoked at PFed")
        XCTAssertTrue(try tokenStore.snapshotAuthNamespaceKeys().isEmpty, "Keychain auth namespace must be wiped on drain cap logout")
    }
}
