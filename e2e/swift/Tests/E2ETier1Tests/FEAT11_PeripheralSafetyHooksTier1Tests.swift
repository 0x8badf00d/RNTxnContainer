import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskLifecycle
import E2ETestSupport

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    func increment() {
        lock.withLock { _count += 1 }
    }

    var count: Int {
        lock.withLock { _count }
    }
}

final class FEAT11_PeripheralSafetyHooksTier1Tests: XCTestCase {

    private func makeLoggedInController(
        clock: FakeMonotonicClock,
        runtimeHost: FakeCustomerRuntimeHost,
        telemetry: RecordingTelemetrySink
    ) async throws -> KioskLifecycleController {
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-periph-01")
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId),
            refreshToken: "periph-rt-01",
            idToken: E2EConfigFactory.makeAssociateIDToken(profile: profile),
            expiresInSec: 300
        )
        presenter.scriptSuccess(authorizationCode: "periph-code")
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
        return controller
    }

    func test_T1_FEAT11_01_TeardownHoldControllerActivatesAndReleasesHoldWithMonotonicTimestamp() {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let holdController = TeardownHoldController(
            maxHoldDurationMs: E2EConfigFactory.defaultMaxHoldDurationMs,
            clock: clock
        )

        XCTAssertFalse(holdController.isHeld)
        XCTAssertNil(holdController.holdStartedMonotonicMs)

        holdController.setHold(true)
        XCTAssertTrue(holdController.isHeld)
        XCTAssertEqual(holdController.holdStartedMonotonicMs, 1_000_000)

        holdController.setHold(false)
        XCTAssertFalse(holdController.isHeld)
        XCTAssertNil(holdController.holdStartedMonotonicMs)
    }

    func test_T1_FEAT11_02_SetHoldTeardownDefersIdleTimeoutUntilReleased() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 2_000_000)
        let runtimeHost = FakeCustomerRuntimeHost()
        let telemetry = RecordingTelemetrySink()
        let controller = try await makeLoggedInController(
            clock: clock,
            runtimeHost: runtimeHost,
            telemetry: telemetry
        )

        await controller.notifyActivity()
        await controller.setHoldTeardown(true)
        defer { Task { await controller.setHoldTeardown(false) } }

        _ = await clock.waitForPendingWaiters(atLeast: 2)
        await clock.advanceAndYield(byMs: 70_000, yields: 24)

        XCTAssertTrue(runtimeHost.tornDownSessions.isEmpty)
        guard case .active = await controller.customerState else {
            return XCTFail("Expected customer session to stay .active while holdTeardown is active")
        }

        await controller.setHoldTeardown(false)
        await clock.advanceAndYield(byMs: 0, yields: 20)
        XCTAssertEqual(runtimeHost.tornDownSessions.count, 1)
    }

    func test_T1_FEAT11_03_NonExtendable90sHoldWatchdogForcesTeardownOnExpiry() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let holdController = TeardownHoldController(
            maxHoldDurationMs: E2EConfigFactory.defaultMaxHoldDurationMs,
            clock: clock
        )

        holdController.setHold(true)
        XCTAssertEqual(holdController.holdStartedMonotonicMs, 1_000_000)

        clock.advance(byMs: 50_000)
        holdController.setHold(true)
        XCTAssertEqual(
            holdController.holdStartedMonotonicMs,
            1_000_000,
            "Repeated setHold(true) must NOT extend holdStartedMonotonicMs"
        )

        let runtimeHost = FakeCustomerRuntimeHost()
        let telemetry = RecordingTelemetrySink()
        let lifecycleClock = FakeMonotonicClock(initialMonotonicMs: 3_000_000)
        let controller = try await makeLoggedInController(
            clock: lifecycleClock,
            runtimeHost: runtimeHost,
            telemetry: telemetry
        )

        await controller.notifyActivity()
        await controller.setHoldTeardown(true)
        _ = await lifecycleClock.waitForPendingWaiters(atLeast: 2)

        await lifecycleClock.advanceAndYield(byMs: 50_000, yields: 16)
        await controller.setHoldTeardown(true)
        await lifecycleClock.advanceAndYield(byMs: 40_000, yields: 32)

        XCTAssertEqual(runtimeHost.tornDownSessions.count, 1)
        XCTAssertTrue(telemetry.containsEvent(named: "kiosk.session.hold_watchdog_expired"))
    }

    func test_T1_FEAT11_04_KioskHostAddTeardownListenerFiresSynchronouslyOnCustomerReset() async throws {
        let clock = FakeMonotonicClock()
        let runtimeHost = FakeCustomerRuntimeHost()
        let telemetry = RecordingTelemetrySink()
        let controller = try await makeLoggedInController(
            clock: clock,
            runtimeHost: runtimeHost,
            telemetry: telemetry
        )

        let listener1Counter = CounterBox()
        let listener2Counter = CounterBox()

        let token1 = KioskHost.addTeardownListener {
            listener1Counter.increment()
        }
        let token2 = KioskHost.addTeardownListener {
            listener2Counter.increment()
        }
        defer {
            token1.cancel()
            token2.cancel()
            KioskHost.setHoldTeardown(false)
        }

        await controller.notifyActivity()
        await controller.endSession(.completed)

        XCTAssertEqual(listener1Counter.count, 1)
        XCTAssertEqual(listener2Counter.count, 1)
    }

    func test_T1_FEAT11_05_CancellableTokenUnregistersTeardownListenerViaCancelAndClose() async throws {
        let clock = FakeMonotonicClock()
        let runtimeHost = FakeCustomerRuntimeHost()
        let telemetry = RecordingTelemetrySink()
        let controller = try await makeLoggedInController(
            clock: clock,
            runtimeHost: runtimeHost,
            telemetry: telemetry
        )

        let invocationCounter = CounterBox()

        let token1 = KioskHost.addTeardownListener {
            invocationCounter.increment()
        }
        let token2 = KioskHost.addTeardownListener {
            invocationCounter.increment()
        }

        token1.cancel()
        token2.close()
        defer { KioskHost.setHoldTeardown(false) }

        await controller.notifyActivity()
        await controller.endSession(.canceled)

        XCTAssertEqual(invocationCounter.count, 0)
    }
}
