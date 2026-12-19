import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskTimeclock
import E2ETestSupport

private final class StaticAccessTokenProvider: AccessTokenProvider, @unchecked Sendable {
    let token: String

    init(token: String = "e2e-bearer-token") {
        self.token = token
    }

    func validAccessToken() async throws -> String {
        token
    }

    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
        token
    }
}

private final class RecordingShiftDelegate: LifecycleShiftDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _clockedOutCount: Int = 0
    private var _offlineLogoutCount: Int = 0
    private var _unrecoverableAuthFailureCount: Int = 0

    var clockedOutCount: Int {
        lock.withLock { _clockedOutCount }
    }

    var offlineLogoutCount: Int {
        lock.withLock { _offlineLogoutCount }
    }

    var unrecoverableAuthFailureCount: Int {
        lock.withLock { _unrecoverableAuthFailureCount }
    }

    private func recordClockedOut() {
        lock.withLock { _clockedOutCount += 1 }
    }

    private func recordOfflineFailClosed() {
        lock.withLock { _offlineLogoutCount += 1 }
    }

    private func recordUnrecoverableAuthFailure() {
        lock.withLock { _unrecoverableAuthFailureCount += 1 }
    }

    func handleShiftClockedOut() async {
        recordClockedOut()
    }

    func handleOfflineFailClosed() async {
        recordOfflineFailClosed()
    }

    func handleUnrecoverableAuthFailure() async {
        recordUnrecoverableAuthFailure()
    }
}

final class FEAT03_AirshipAndTimeclockSyncTier1Tests: XCTestCase {

    func test_T1_FEAT03_01_TimeclockHTTPClientFetchesClockedInAndClockedOutStatus() async throws {
        let transport = ScriptedHTTPTransport()
        let timeclockConfig = E2EConfigFactory.makeTimeclockConfig()
        let client = TimeclockHTTPClient(config: timeclockConfig, transport: transport)

        transport.enqueue(matching: { $0.url.path.contains("/shift/status") }) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        transport.enqueue(matching: { $0.url.path.contains("/shift/status") }) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }

        let firstStatus = try await client.fetchShiftStatus(accessToken: "tok-shift-1")
        let secondStatus = try await client.fetchShiftStatus(accessToken: "tok-shift-2")

        XCTAssertEqual(firstStatus, .clockedIn)
        XCTAssertEqual(secondStatus, .clockedOut)

        let requests = transport.requests(withPathContaining: "/shift/status")
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: requests[0].headers), "Bearer tok-shift-1")
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: requests[1].headers), "Bearer tok-shift-2")
    }

    func test_T1_FEAT03_02_TimeclockHTTPClientBindsAndUnbindsOptionalDeviceEndpoint() async throws {
        let transport = ScriptedHTTPTransport()
        let timeclockConfig = E2EConfigFactory.makeTimeclockConfig(
            deviceBindEndpointUrl: E2EConfigFactory.sampleDeviceBindEndpointURL
        )
        let client = TimeclockHTTPClient(config: timeclockConfig, transport: transport)

        transport.registerRoute(pathContains: "/device/bind") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        try await client.bindDevice(
            associateId: "assoc-bind-01",
            channelId: "airship-chan-01",
            kioskId: "KIOSK-01",
            accessToken: "tok-bind-1"
        )
        try await client.unbindDevice(
            associateId: "assoc-bind-01",
            channelId: "airship-chan-01",
            kioskId: "KIOSK-01",
            accessToken: "tok-bind-1"
        )

        let bindRequests = transport.requests(withPathContaining: "/device/bind")
        XCTAssertEqual(bindRequests.count, 2)
        for req in bindRequests {
            XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers), "Bearer tok-bind-1")
        }
    }

    func test_T1_FEAT03_03_AirshipSilentPushTickleTriggersServerSideCheckShiftStatus() async throws {
        let clock = FakeMonotonicClock()
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let delegate = RecordingShiftDelegate()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(pathContains: "/shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: StaticAccessTokenProvider(),
            airship: airship,
            clock: clock,
            delegate: delegate,
            telemetry: telemetry
        )

        let associate = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-shift-push-01")
        await coordinator.start(for: associate)
        defer { Task { await coordinator.stop() } }

        airship.simulateSilentPushTickle()
        await clock.advanceAndYield(byMs: 0, yields: 20)

        XCTAssertEqual(transport.requests(withPathContaining: "/shift/status").count, 1)
    }

    func test_T1_FEAT03_04_ForegroundAndFiveMinutePeriodicPollTriggerShiftStatusChecks() async throws {
        let clock = FakeMonotonicClock()
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let delegate = RecordingShiftDelegate()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(pathContains: "/shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: StaticAccessTokenProvider(),
            airship: airship,
            clock: clock,
            delegate: delegate,
            telemetry: telemetry
        )

        let associate = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-shift-poll-01")
        await coordinator.start(for: associate)
        defer { Task { await coordinator.stop() } }

        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests(withPathContaining: "/shift/status").count, 1)

        _ = await clock.waitForPendingWaiters(atLeast: 1)
        await clock.advanceAndYield(byMs: 300_000, yields: 24)

        XCTAssertEqual(transport.requests(withPathContaining: "/shift/status").count, 2)
    }

    func test_T1_FEAT03_05_NetworkErrorRetriesOnceAfter5sAndOfflineFailClosedAt15m() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 10_000_000)
        let transport = ScriptedHTTPTransport()
        let airship = FakeAirshipBridge()
        let delegate = RecordingShiftDelegate()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        // First call fails transiently, 5s retry succeeds
        transport.enqueueError(
            ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("transient"),
            matching: { $0.url.path.contains("/shift/status") }
        )
        transport.enqueue(matching: { $0.url.path.contains("/shift/status") }) { req in
            ScriptedHTTPTransport.jsonResponse(for: req, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let client = TimeclockHTTPClient(config: config.timeclock, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: client,
            tokenProvider: StaticAccessTokenProvider(),
            airship: airship,
            clock: clock,
            delegate: delegate,
            telemetry: telemetry
        )

        let retryTask = Task {
            await coordinator.triggerCheck(.foreground)
        }
        _ = await clock.waitForPendingWaiters(atLeast: 1)
        await clock.advanceAndYield(byMs: 5_000, yields: 20)
        await retryTask.value

        XCTAssertEqual(delegate.offlineLogoutCount, 0)
        XCTAssertEqual(transport.requests(withPathContaining: "/shift/status").count, 2)

        // Persistent network failure across 15 minutes (900_000 ms) triggers offline fail-closed
        transport.registerRoute(pathContains: "/shift/status") { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline")
        }

        await clock.advanceAndYield(byMs: 900_000, yields: 10)
        let offlineTask = Task {
            await coordinator.triggerCheck(.periodicPoll)
        }
        _ = await clock.waitForPendingWaiters(atLeast: 1)
        await clock.advanceAndYield(byMs: 5_000, yields: 20)
        await offlineTask.value

        XCTAssertGreaterThanOrEqual(delegate.offlineLogoutCount, 1)
    }
}
