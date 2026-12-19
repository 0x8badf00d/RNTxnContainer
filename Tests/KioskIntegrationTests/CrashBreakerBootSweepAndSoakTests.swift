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

/// PRD §7 Scenario 4: Crash Circuit Breaker & Boot Sweep Integration +
/// 1,000-Cycle `ACTIVE -> TEARING_DOWN -> READY` Soak Test validating:
/// - 1,000 unique customer session IDs
/// - Zero leaked `SessionRequestRegistry` entries and zero leaked teardown listeners
/// - Bounded per-cycle recovery latency (`p95 <= 1,500 ms` SLO)
/// - `< 5%` steady-state resident memory (RSS) drift measured from OS kernel counters.
final class CrashBreakerBootSweepAndSoakTests: XCTestCase {
    func testCrashCircuitBreakerPersistsAcrossRelaunchAndResetsOnReboot() async throws {
        let clock = ManualMonotonicClock(startMs: 50_000, bootSessionId: "boot-A")
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let telemetry = RecordingTelemetrySink()
        let config = makeIntegrationConfig(telemetry: telemetry)

        let idToken = makeTestJWT()
        let transport = ScriptedHTTPTransport { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-crash",
                    "refresh_token": "tok-refresh-crash",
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

        // 3 crashes within 30s trip the circuit breaker into LANE_CLOSED.
        await lifecycle.reportRuntimeCrash(reason: "crash-1")
        clock.advance(by: 5_000)
        await lifecycle.reportRuntimeCrash(reason: "crash-2")
        clock.advance(by: 5_000)
        await lifecycle.reportRuntimeCrash(reason: "crash-3")

        guard case .laneClosed = lifecycle.currentSnapshot.associateState else {
            XCTFail("Expected .laneClosed after 3 crashes in 30s, got \(lifecycle.currentSnapshot.associateState)")
            return
        }
        XCTAssertEqual(telemetry.count(named: KioskMetricName.crashCircuitBreakerTripped.rawValue), 1)

        // Simulated relaunch on the SAME bootSessionId: BootSweepCoordinator must keep LANE_CLOSED tripped
        // and move orphaned refresh token into pendingRevocationToken while wiping active tokens.
        let crashBreaker = CrashCircuitBreaker(
            config: config.customerSession,
            store: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        // Simulate offline revocation during boot sweep so orphaned refresh token stays queued in pendingRevocationToken.
        transport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }
        let bootSweep = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: sanitizer,
            transport: transport,
            airship: StubAirshipBridge(),
            telemetry: telemetry
        )
        let sameBootResult = await bootSweep.performBootSweep()
        XCTAssertTrue(sameBootResult.hadOrphanedSession, "Boot sweep must detect orphaned tokens")
        XCTAssertTrue(sameBootResult.queuedPendingRevocation, "Offline boot sweep must queue pending revocation")
        XCTAssertTrue(crashBreaker.isTripped(), "Circuit breaker must remain tripped on same boot relaunch")
        XCTAssertNil(try tokenStore.loadTokens(), "Active tokens must be wiped on boot sweep")
        XCTAssertEqual(try tokenStore.loadPendingRevocationToken(), "tok-refresh-crash")

        // Simulated device REBOOT (new bootSessionId): prior-boot crash records are ignored.
        clock.setBootSessionId("boot-B")
        XCTAssertFalse(crashBreaker.isTripped(), "New bootSessionId must ignore prior-boot crash records")

        // Associate manual recovery clears LANE_CLOSED.
        await lifecycle.recoverFromLaneClosed()
        XCTAssertNotEqual(lifecycle.currentSnapshot.associateState, .laneClosed(reason: "crash-3"))
    }

    func testThousandCycleActiveToTearingDownToReadySoak() async throws {
        let clock = ManualMonotonicClock(startMs: 100_000, bootSessionId: "boot-soak")
        let tokenStore = InMemoryTokenStore()
        let crashStore = InMemoryCrashStore()
        let config = makeIntegrationConfig()

        let idToken = makeTestJWT()
        let transport = ScriptedHTTPTransport(recordHistory: false) { request in
            if request.url.path.contains("/as/token.oauth2") {
                return makeJSONResponse(url: request.url, object: [
                    "access_token": "tok-access-soak",
                    "refresh_token": "tok-refresh-soak",
                    "id_token": idToken,
                    "expires_in": 86_400
                ])
            }
            return makeJSONResponse(url: request.url, object: ["ok": true])
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: StubOAuthWebViewPresenter(),
            airship: StubAirshipBridge(),
            clock: clock
        )
        let requestRegistry = SessionRequestRegistry()
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            requestRegistry: requestRegistry
        )
        let runtimeHost = StubCustomerRuntimeHost(recordHistory: false)
        let sanitizer = StubOSSanitizer()
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock
        )
        KioskHost.bind(lifecycle)
        defer { KioskHost.bind(nil) }

        try await lifecycle.startAssociateLogin()

        let totalCycles = 1_000
        var seenSessionIds = Set<String>()
        seenSessionIds.reserveCapacity(totalCycles + 1)
        var cycleRecoveryLatenciesMs: [Double] = []
        cycleRecoveryLatenciesMs.reserveCapacity(totalCycles)

        // Warmup checkpoint at cycle 400 to allow allocator steady-state, then compare at cycle 1,000.
        var steadyStateBaselineRSS: UInt64 = 0
        var listenerFireCount = 0
        let listenerCountBox = LockedBox(0)

        for cycle in 1...totalCycles {
            let sessionId = try XCTUnwrap(lifecycle.currentSnapshot.activeCustomerSessionId)
            XCTAssertTrue(seenSessionIds.insert(sessionId).inserted, "Duplicate sessionId at cycle \(cycle): \(sessionId)")

            // Activate customer session (READY -> ACTIVE).
            await lifecycle.notifyActivity()

            // Register and cancel a per-cycle teardown listener (verifies zero listener leaks).
            let token = KioskHost.addTeardownListener {
                listenerCountBox.withLock { $0 += 1 }
            }

            // Execute a tagged internal API request during the customer session.
            let resp = try await networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.example.com/soak/\(cycle)")!),
                sessionId: sessionId
            )
            XCTAssertEqual(resp.statusCode, 200)

            // Measure real wall-clock recovery latency for ACTIVE -> TEARING_DOWN -> READY.
            let startNs = DispatchTime.now().uptimeNanoseconds
            await lifecycle.endSession(.completed, expectedSessionId: sessionId)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            cycleRecoveryLatenciesMs.append(elapsedMs)

            token.cancel()
            XCTAssertEqual(requestRegistry.activeRequestCount(forSessionId: sessionId), 0)

            if cycle == 400 {
                steadyStateBaselineRSS = currentProcessResidentMemoryBytes()
            }
        }

        listenerFireCount = listenerCountBox.read()
        XCTAssertEqual(listenerFireCount, totalCycles, "Each cycle's teardown listener must fire exactly once (no leaks)")
        XCTAssertEqual(seenSessionIds.count, totalCycles, "Must generate 1,000 unique customer session IDs")

        // Verify p95 recovery latency <= 1,500 ms SLO.
        let sortedLatencies = cycleRecoveryLatenciesMs.sorted()
        let p95Index = min(sortedLatencies.count - 1, Int(Double(sortedLatencies.count) * 0.95))
        let p95Ms = sortedLatencies[p95Index]
        XCTAssertLessThanOrEqual(p95Ms, 1_500.0, "p95 recovery latency \(p95Ms)ms exceeded 1,500ms SLO")

        // Verify steady-state RSS memory drift < 5% (cycle 400 -> cycle 1,000).
        let finalRSS = currentProcessResidentMemoryBytes()
        XCTAssertGreaterThan(steadyStateBaselineRSS, 0, "Expected non-zero baseline RSS at cycle 400")
        XCTAssertGreaterThan(finalRSS, 0, "Expected non-zero final RSS at cycle 1,000")
        let driftRatio = Double(Int64(finalRSS) - Int64(steadyStateBaselineRSS)) / Double(steadyStateBaselineRSS)
        XCTAssertLessThan(
            driftRatio,
            0.05,
            "Steady-state RSS grew by \(String(format: "%.2f", driftRatio * 100))% (baseline=\(steadyStateBaselineRSS), final=\(finalRSS)); must be < 5%"
        )
    }
}
