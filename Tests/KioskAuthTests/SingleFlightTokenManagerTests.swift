import Foundation
import XCTest
import KioskCore
import KioskAuth

final class SingleFlightTokenManagerTests: XCTestCase {
    func testProactiveRefreshExactBoundary30000vs30001Ms() async throws {
        let config = AuthTestFixtures.makeConfig(proactiveRefreshBufferSec: 30)
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock(initialMonotonicMs: 100_000)
        let telemetry = RecordingTelemetrySink()

        let transport = MockHTTPTransport { req in
            let json = #"{"access_token":"at-refreshed","refresh_token":"rt-2","expires_in":600}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
        }

        // Remaining TTL = 30_001 ms -> MUST NOT refresh
        try store.saveTokens(OAuthTokens(
            accessToken: "at-initial",
            refreshToken: "rt-1",
            expiresAtMonotonicMs: 130_001
        ))

        let manager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )

        let tokenAt30001 = try await manager.validAccessToken()
        XCTAssertEqual(tokenAt30001, "at-initial")
        XCTAssertEqual(transport.requests.count, 0)

        // Advance clock by 1ms -> remaining TTL = 30_000 ms -> MUST proactively refresh
        clock.advance(byMs: 1)
        let tokenAt30000 = try await manager.validAccessToken()
        XCTAssertEqual(tokenAt30000, "at-refreshed")
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(try store.loadTokens()?.accessToken, "at-refreshed")
        XCTAssertEqual(try store.loadTokens()?.expiresAtMonotonicMs, 100_001 + 600_000)

        // Telemetry emitted without raw tokens
        XCTAssertEqual(telemetry.events.count, 1)
        XCTAssertEqual(telemetry.events[0].name, KioskMetricName.authTokenRefresh.rawValue)
        let serializedAttrs = "\(telemetry.events[0].attributes)"
        XCTAssertFalse(serializedAttrs.contains("at-refreshed"))
        XCTAssertFalse(serializedAttrs.contains("rt-1"))
        XCTAssertFalse(serializedAttrs.contains("rt-2"))
    }

    func testTenConcurrent401sCoalesceIntoSingleRefreshCall() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock(initialMonotonicMs: 100_000)
        let gate = AsyncGate()

        try store.saveTokens(OAuthTokens(
            accessToken: "at-expired-401",
            refreshToken: "rt-1",
            expiresAtMonotonicMs: 500_000
        ))

        let transport = MockHTTPTransport { req in
            await gate.arriveAndWait()
            let json = #"{"access_token":"at-fresh-coalesced","refresh_token":"rt-2","expires_in":300}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
        }

        let manager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )

        let results: [String] = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    try await manager.refreshAfterUnauthorized(failedAccessToken: "at-expired-401")
                }
            }
            await gate.waitUntilArrived()
            await gate.release()

            var collected: [String] = []
            for try await token in group {
                collected.append(token)
            }
            return collected
        }

        XCTAssertEqual(results.count, 10)
        XCTAssertTrue(results.allSatisfy { $0 == "at-fresh-coalesced" })
        XCTAssertEqual(transport.requests.count, 1)

        // Subsequent 401 with old token returns already-refreshed token with 0 extra HTTP calls
        let fastPath = try await manager.refreshAfterUnauthorized(failedAccessToken: "at-expired-401")
        XCTAssertEqual(fastPath, "at-fresh-coalesced")
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testLogoutDuringInFlightRefreshPreventsTokenResurrection() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock(initialMonotonicMs: 100_000)
        let gate = AsyncGate()

        try store.saveTokens(OAuthTokens(
            accessToken: "at-old",
            refreshToken: "rt-old",
            expiresAtMonotonicMs: 500_000
        ))

        let transport = MockHTTPTransport { req in
            await gate.arriveAndWait()
            // Late HTTP 200 arrives AFTER invalidateSession()!
            let json = #"{"access_token":"at-resurrected","refresh_token":"rt-resurrected","expires_in":300}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8), finalURL: req.url)
        }

        let manager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )

        let refreshTask = Task<String, Error> {
            try await manager.refreshAfterUnauthorized(failedAccessToken: "at-old")
        }

        await gate.waitUntilArrived()
        await manager.invalidateSession()
        await gate.release()

        do {
            _ = try await refreshTask.value
            XCTFail("Expected staleAuthGeneration error")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .staleAuthGeneration)
        }

        // SecureTokenStore MUST remain empty — zero token resurrection!
        XCTAssertNil(try store.loadTokens())
    }

    func testInvalidGrantWipesTokensAndNotifiesHandler() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock(initialMonotonicMs: 100_000)
        let handlerCalled = LockedBox(false)
        let handlerExp = expectation(description: "invalidGrantHandler invoked")

        try store.saveTokens(OAuthTokens(
            accessToken: "at-1",
            refreshToken: "rt-revoked",
            expiresAtMonotonicMs: 500_000
        ))

        let transport = MockHTTPTransport { req in
            let body = #"{"error":"invalid_grant","error_description":"Refresh token revoked"}"#
            return HTTPResponse(statusCode: 400, body: Data(body.utf8), finalURL: req.url)
        }

        let manager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )
        await manager.setInvalidGrantHandler {
            handlerCalled.write(true)
            handlerExp.fulfill()
        }

        do {
            _ = try await manager.refreshAfterUnauthorized(failedAccessToken: "at-1")
            XCTFail("Expected invalidGrant")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .invalidGrant)
        }

        await fulfillment(of: [handlerExp], timeout: 2.0)
        XCTAssertTrue(handlerCalled.read())
        XCTAssertNil(try store.loadTokens())
    }
}
