import Foundation
import XCTest
import KioskCore
import KioskTimeclock

final class ShiftSyncCoordinatorTests: XCTestCase {
    private func waitUntil(
        timeoutNs: UInt64 = 2_000_000_000,
        condition: @Sendable () -> Bool
    ) async {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() && (DispatchTime.now().uptimeNanoseconds - start) < timeoutNs {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testStartDoesNotPollImmediatelyAndPeriodicPollBoundary299999vs300000Ms() async {
        let config = TimeclockTestFixtures.makeConfig(pollIntervalMs: 300_000)
        let clock = VirtualMonotonicClock(initialMonotonicMs: 0)
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()
        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock
        )

        await coordinator.start(for: TimeclockTestFixtures.associate)
        await waitUntil { clock.pendingWaiterCount == 1 }

        // start(for:) MUST NOT immediately call /shift/status
        XCTAssertEqual(transport.requests.count, 0)

        // At 299_999 ms -> still 0 HTTP calls
        clock.advance(byMs: 299_999)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.requests.count, 0)

        // At 300_000 ms -> periodic poll fires
        clock.advance(byMs: 1)
        await waitUntil { transport.requests.count == 1 }
        XCTAssertEqual(transport.requests.count, 1)

        await coordinator.stop()
        await waitUntil { clock.pendingWaiterCount == 0 }
        XCTAssertEqual(clock.pendingWaiterCount, 0)
    }

    func testTwoSecondCoalescingBoundary1999vs2000MsWithoutStart() async {
        let config = TimeclockTestFixtures.makeConfig(debounceWindowMs: 2_000)
        let clock = VirtualMonotonicClock(initialMonotonicMs: 10_000)
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()
        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock
        )

        // Works even without calling start(for:)
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests.count, 1)

        // At +1_999 ms -> coalesced (0 new calls)
        clock.advance(byMs: 1_999)
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 1)

        // At +2_000 ms -> allowed (2nd call fires)
        clock.advance(byMs: 1)
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testPostSleepForegroundCheckNotFalselyDebounced() async {
        let config = TimeclockTestFixtures.makeConfig(debounceWindowMs: 2_000)
        let clock = VirtualMonotonicClock(initialMonotonicMs: 10_000)
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()
        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock
        )

        // Initial check anchors both nowMonotonicMs and nowContinuousMonotonicMs.
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests.count, 1)

        // Device suspends for 1_999 ms (only continuous clock advances; systemUptime paused) -> still debounced.
        clock.advance(byMs: 1_999, sleepInclusiveOnly: true)
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests.count, 1)

        // Device suspends 1 ms more -> continuous delta reaches 2_000 ms while uptime delta is 0 -> NOT debounced.
        clock.advance(byMs: 1, sleepInclusiveOnly: true)
        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests.count, 2)

        // After wake, active-uptime debounce still coalesces at 1_999 ms and allows at 2_000 ms.
        clock.advance(byMs: 1_999)
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 2)

        clock.advance(byMs: 1)
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testUntrustedPushTickleTriggersCheckAndNotifiesClockedOut() async {
        let config = TimeclockTestFixtures.makeConfig()
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let delegate = MockLifecycleShiftDelegate()
        let telemetry = TimeclockTelemetryRecorder()
        let tokenProvider = MockAccessTokenProvider()

        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_OUT"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate,
            telemetry: telemetry
        )

        await coordinator.start(for: TimeclockTestFixtures.associate)
        airship.fireSilentPushTickle()

        await waitUntil { delegate.clockedOutCount == 1 }
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(delegate.clockedOutCount, 1)

        // Verify PII-free telemetry
        XCTAssertTrue(telemetry.events.contains { $0.name == KioskMetricName.timeclockPoll.rawValue })
        for event in telemetry.events {
            let rendered = "\(event.attributes)"
            XCTAssertFalse(rendered.contains("at-initial-secret"))
            XCTAssertFalse(rendered.contains("Sensitive Display Name"))
        }

        await coordinator.stop()
    }

    func test401SingleFlightRefreshRetryAndInvalidGrantPropagation() async {
        let config = TimeclockTestFixtures.makeConfig(debounceWindowMs: 0)
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let delegate = MockLifecycleShiftDelegate()

        // Case 1: 401 -> refresh -> retry succeeds with CLOCKED_IN
        let tokenProvider = MockAccessTokenProvider(
            currentToken: "at-expired",
            refreshedToken: "at-refreshed"
        )
        let transport = TimeclockMockTransport { req in
            if req.headerValue(forName: "Authorization") == "Bearer at-expired" {
                return HTTPResponse(statusCode: 401, finalURL: req.url)
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate
        )

        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(tokenProvider.refreshCallCount, 1)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(delegate.unrecoverableAuthFailureCount, 0)

        // Case 2: 401 -> refresh throws invalidGrant -> notifies handleUnrecoverableAuthFailure()
        let failingTokenProvider = MockAccessTokenProvider(
            currentToken: "at-expired",
            refreshError: KioskAuthError.invalidGrant
        )
        let coordinator2 = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: failingTokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate
        )
        await coordinator2.triggerCheck(.foreground)
        XCTAssertEqual(delegate.unrecoverableAuthFailureCount, 1)
    }

    func testFiveSecond1xNetworkRetryBoundary4999vs5000Ms() async {
        let config = TimeclockTestFixtures.makeConfig(networkRetryDelayMs: 5_000)
        let clock = VirtualMonotonicClock(initialMonotonicMs: 0)
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()

        let attempt = LockedBox(0)
        let transport = TimeclockMockTransport { req in
            let current = attempt.withLock { c -> Int in
                c += 1
                return c
            }
            if current == 1 {
                throw TimeclockTransportFailure()
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock
        )

        let checkTask = Task {
            await coordinator.triggerCheck(.foreground)
        }

        // Wait until first request fails and retry sleep is pending
        await waitUntil { transport.requests.count == 1 && clock.pendingWaiterCount == 1 }
        XCTAssertEqual(transport.requests.count, 1)

        // At 4_999 ms -> still only 1 request
        clock.advance(byMs: 4_999)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.requests.count, 1)

        // At 5_000 ms -> 2nd request (1x retry) fires and succeeds
        clock.advance(byMs: 1)
        await checkTask.value
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testFifteenMinuteMonotonicOfflineFailClosedBoundary899999vs900000Ms() async {
        let config = TimeclockTestFixtures.makeConfig(
            offlineLogoutThresholdMs: 900_000,
            debounceWindowMs: 0,
            networkRetryDelayMs: 0
        )
        let clock = VirtualMonotonicClock(initialMonotonicMs: 1_000)
        let airship = TimeclockMockAirship()
        let delegate = MockLifecycleShiftDelegate()
        let telemetry = TimeclockTelemetryRecorder()
        let tokenProvider = MockAccessTokenProvider()

        let shouldFail = LockedBox(false)
        let transport = TimeclockMockTransport { req in
            if shouldFail.read() {
                throw TimeclockTransportFailure()
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate,
            telemetry: telemetry
        )

        // Anchor lastVerifiedMonotonicMs via successful check at t = 1_000
        await coordinator.triggerCheck(.postLogin)
        XCTAssertEqual(delegate.offlineFailClosedCount, 0)

        // Go offline and advance sleep-inclusive continuous clock by 899_999 ms
        shouldFail.write(true)
        clock.advance(byMs: 899_999, sleepInclusiveOnly: true)
        await coordinator.triggerCheck(.periodicPoll)
        XCTAssertEqual(delegate.offlineFailClosedCount, 0)
        XCTAssertFalse(telemetry.events.contains { $0.name == KioskMetricName.timeclockOfflineLogout.rawValue })

        // Advance by 1 more ms -> exact 900_000 ms -> MUST fail closed and emit kiosk.timeclock.offline_logout
        clock.advance(byMs: 1, sleepInclusiveOnly: true)
        await coordinator.triggerCheck(.periodicPoll)
        XCTAssertEqual(delegate.offlineFailClosedCount, 1)
        XCTAssertTrue(telemetry.events.contains { $0.name == KioskMetricName.timeclockOfflineLogout.rawValue })
    }

    func testGenerationGuardPreventsPostStopLateClockedOutNotification() async {
        let config = TimeclockTestFixtures.makeConfig()
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let delegate = MockLifecycleShiftDelegate()
        let tokenProvider = MockAccessTokenProvider()
        let gate = TimeclockAsyncGate()

        let transport = TimeclockMockTransport { req in
            await gate.arriveAndWait()
            return HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_OUT"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate
        )

        await coordinator.start(for: TimeclockTestFixtures.associate)
        let checkTask = Task {
            await coordinator.triggerCheck(.foreground)
        }

        await gate.waitUntilArrived()
        await coordinator.stop()
        await gate.release()
        await checkTask.value

        // Late CLOCKED_OUT response MUST be ignored after stop()
        XCTAssertEqual(delegate.clockedOutCount, 0)
    }

    func testVerifyShiftImmediatelyBypassesDebounce() async throws {
        let config = TimeclockTestFixtures.makeConfig(debounceWindowMs: 2_000)
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()
        let telemetry = TimeclockTelemetryRecorder()

        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        await coordinator.triggerCheck(.foreground)
        XCTAssertEqual(transport.requests.count, 1)

        // Immediately call verifyShiftImmediately at t = 0 (within 2s debounce) -> bypasses debounce
        let status = try await coordinator.verifyShiftImmediately()
        XCTAssertEqual(status, .clockedIn)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testStaleSessionDeferDoesNotClobberActiveSessionInFlightGuard() async {
        let config = TimeclockTestFixtures.makeConfig(
            pollIntervalMs: 0,
            debounceWindowMs: 0
        )
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let tokenProvider = MockAccessTokenProvider()
        let gateSession1 = TimeclockAsyncGate()
        let gateSession2 = TimeclockAsyncGate()
        let requestIndex = LockedBox(0)

        let transport = TimeclockMockTransport { req in
            let idx = requestIndex.withLock { c -> Int in
                c += 1
                return c
            }
            if idx == 1 {
                await gateSession1.arriveAndWait()
            } else if idx == 2 {
                await gateSession2.arriveAndWait()
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_IN"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock
        )

        let associateB = AssociateProfile(
            associateId: "assoc-99",
            displayName: "Associate B",
            roles: ["cashier"],
            permissions: ["pos.checkout"],
            storeId: "STORE-042"
        )

        // Session 1 starts an in-flight shift check.
        await coordinator.start(for: TimeclockTestFixtures.associate)
        let session1Task = Task {
            await coordinator.triggerCheck(.foreground)
        }
        await gateSession1.waitUntilArrived()
        XCTAssertEqual(transport.requests.count, 1)

        // Session 1 stops and Session 2 starts its own in-flight shift check.
        await coordinator.stop()
        await coordinator.start(for: associateB)
        let session2Task = Task {
            await coordinator.triggerCheck(.foreground)
        }
        await gateSession2.waitUntilArrived()
        XCTAssertEqual(transport.requests.count, 2)

        // Session 1's late HTTP response completes and exits its triggerCheck defer.
        await gateSession1.release()
        await session1Task.value

        // Session 2's check is STILL in flight; a concurrent trigger MUST coalesce (no 3rd HTTP poll).
        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 2)

        // Once Session 2's check finishes, its own defer clears isCheckInFlight so future checks proceed.
        await gateSession2.release()
        await session2Task.value

        await coordinator.triggerCheck(.airshipPush)
        XCTAssertEqual(transport.requests.count, 3)

        await coordinator.stop()
    }

    func testSilentPushTickleCapturedBeforeStopDoesNotPollOrNotifyAfterStop() async {
        let config = TimeclockTestFixtures.makeConfig(pollIntervalMs: 0, debounceWindowMs: 0)
        let clock = VirtualMonotonicClock()
        let airship = TimeclockMockAirship()
        let delegate = MockLifecycleShiftDelegate()
        let tokenProvider = MockAccessTokenProvider()

        let transport = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, body: Data(#"{"status":"CLOCKED_OUT"}"#.utf8), finalURL: req.url)
        }
        let client = TimeclockHTTPClient(config: config, transport: transport)
        let coordinator = ShiftSyncCoordinator(
            config: config,
            client: client,
            tokenProvider: tokenProvider,
            airship: airship,
            clock: clock,
            delegate: delegate
        )

        await coordinator.start(for: TimeclockTestFixtures.associate)
        guard let staleHandler = airship.currentSilentPushTickleHandler else {
            XCTFail("Expected start(for:) to register silent push tickle handler")
            return
        }

        // Stop session, then invoke the handler closure captured just prior to stop().
        await coordinator.stop()
        staleHandler()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(delegate.clockedOutCount, 0)

        // Even after a newer session starts, the stale handler from Session 1 MUST NOT fire a poll.
        let associateB = AssociateProfile(
            associateId: "assoc-99",
            displayName: "Associate B",
            roles: ["cashier"],
            permissions: ["pos.checkout"],
            storeId: "STORE-042"
        )
        await coordinator.start(for: associateB)
        staleHandler()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(delegate.clockedOutCount, 0)

        await coordinator.stop()
    }
}
