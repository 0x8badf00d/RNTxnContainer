import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskLifecycle
import E2ETestSupport

final class FEAT09_CustomerLifecycleAndIdleKillSwitchTier1Tests: XCTestCase {

    private struct LifecycleHarness {
        let clock: FakeMonotonicClock
        let runtimeHost: FakeCustomerRuntimeHost
        let sanitizer: FakeOSSanitizer
        let telemetry: RecordingTelemetrySink
        let controller: KioskLifecycleController
    }

    private func makeHarness(
        initialMonotonicMs: Int64 = 1_000_000,
        isScreenReaderActive: Bool = false
    ) async throws -> LifecycleHarness {
        let clock = FakeMonotonicClock(initialMonotonicMs: initialMonotonicMs)
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer(isScreenReaderActive: isScreenReaderActive)
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-life-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "life-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "life-code")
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

        let controller = KioskLifecycleController(
            config: config,
            authController: auth,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await controller.startAssociateLogin()
        return LifecycleHarness(
            clock: clock,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            telemetry: telemetry,
            controller: controller
        )
    }

    func test_T1_FEAT09_01_LoginPrebootsCustomerHostIntoReadyWithIdleTimerPaused() async throws {
        let harness = try await makeHarness()

        XCTAssertEqual(harness.runtimeHost.prebootedSessionIds.count, 1)
        XCTAssertEqual(harness.runtimeHost.mountedSessionIds.count, 1)

        let initialState = await harness.controller.customerState
        guard case .ready = initialState else {
            return XCTFail("Expected .ready state after login, got \(initialState)")
        }

        await harness.clock.advanceAndYield(byMs: 120_000, yields: 20)

        let stateAfterWait = await harness.controller.customerState
        XCTAssertEqual(stateAfterWait, initialState)
        XCTAssertTrue(harness.runtimeHost.tornDownSessions.isEmpty)
    }

    func test_T1_FEAT09_02_NotifyActivityActivatesReadySessionInZeroMsAndResetsIdleTimer() async throws {
        let harness = try await makeHarness(initialMonotonicMs: 5_000_000)

        await harness.controller.notifyActivity()

        let activeState = await harness.controller.customerState
        guard case let .active(sessionId, startedMs) = activeState else {
            return XCTFail("Expected .active immediately after notifyActivity(), got \(activeState)")
        }
        XCTAssertEqual(startedMs, 5_000_000)
        XCTAssertTrue(harness.telemetry.containsEvent(named: "kiosk.session.activated"))

        await harness.clock.advanceAndYield(byMs: 40_000, yields: 16)
        await harness.controller.notifyActivity()
        await harness.clock.advanceAndYield(byMs: 40_000, yields: 16)

        let stillActive = await harness.controller.customerState
        guard case let .active(stillSessionId, _) = stillActive else {
            return XCTFail("Expected session to remain .active after idle reset, got \(stillActive)")
        }
        XCTAssertEqual(stillSessionId, sessionId)
    }

    func test_T1_FEAT09_03_MonotonicIdleKillSwitchFiresAt60sAndExtendsTo150sWithVoiceOver() async throws {
        // VoiceOver OFF: fires at 60_000 ms
        let standardHarness = try await makeHarness(initialMonotonicMs: 1_000_000, isScreenReaderActive: false)
        await standardHarness.controller.notifyActivity()
        _ = await standardHarness.clock.waitForPendingWaiters(atLeast: 1)
        await standardHarness.clock.advanceAndYield(byMs: 60_000, yields: 28)

        XCTAssertEqual(standardHarness.runtimeHost.tornDownSessions.count, 1)
        XCTAssertTrue(standardHarness.telemetry.containsEvent(named: "kiosk.session.idle_timeout"))
        guard case .ready = await standardHarness.controller.customerState else {
            return XCTFail("Expected next READY session after 60s idle teardown")
        }

        // VoiceOver ON: stays active at 60_000 ms, fires at 150_000 ms (2.5x)
        let voHarness = try await makeHarness(initialMonotonicMs: 2_000_000, isScreenReaderActive: true)
        await voHarness.controller.notifyActivity()
        _ = await voHarness.clock.waitForPendingWaiters(atLeast: 1)
        await voHarness.clock.advanceAndYield(byMs: 60_000, yields: 20)

        XCTAssertTrue(voHarness.runtimeHost.tornDownSessions.isEmpty)
        guard case .active = await voHarness.controller.customerState else {
            return XCTFail("Expected session to remain .active at 60s when VoiceOver is enabled")
        }

        await voHarness.clock.advanceAndYield(byMs: 90_000, yields: 28)
        XCTAssertEqual(voHarness.runtimeHost.tornDownSessions.count, 1)
        XCTAssertTrue(voHarness.telemetry.containsEvent(named: "kiosk.session.idle_timeout"))
    }

    func test_T1_FEAT09_04_EndSessionExecutesDeterministicNonBlockingTeardownAndPrebootsNextHost() async throws {
        let harness = try await makeHarness(initialMonotonicMs: 3_000_000)

        let firstSessionId = try XCTUnwrap(harness.runtimeHost.mountedSessionIds.first)
        await harness.controller.notifyActivity()
        await harness.controller.endSession(.completed)

        XCTAssertEqual(harness.runtimeHost.tornDownSessions.count, 1)
        XCTAssertEqual(harness.runtimeHost.tornDownSessions[0].sessionId, firstSessionId)
        XCTAssertGreaterThanOrEqual(harness.runtimeHost.maskCount, 1)
        XCTAssertGreaterThanOrEqual(harness.sanitizer.dismissKeyboardAndSanitizeCount, 1)
        XCTAssertGreaterThanOrEqual(harness.sanitizer.clearClipboardCount, 1)
        XCTAssertGreaterThanOrEqual(harness.sanitizer.stopSpeechSynthesisCount, 1)

        XCTAssertEqual(harness.runtimeHost.mountedSessionIds.count, 2)
        let secondSessionId = harness.runtimeHost.mountedSessionIds[1]
        XCTAssertNotEqual(secondSessionId, firstSessionId)

        let maskIndex = harness.runtimeHost.events.firstIndex {
            if case .maskCustomerView = $0 { return true }
            return false
        }
        let teardownIndex = harness.runtimeHost.events.firstIndex {
            if case .teardownNonBlocking = $0 { return true }
            return false
        }
        XCTAssertNotNil(maskIndex)
        XCTAssertNotNil(teardownIndex)
        if let m = maskIndex, let t = teardownIndex {
            XCTAssertLessThan(m, t, "Customer view must be masked before non-blocking teardown")
        }
    }
}
