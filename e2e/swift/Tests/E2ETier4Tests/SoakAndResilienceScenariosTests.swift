import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import E2ETestSupport
import KioskCore
import KioskAuth
import KioskTimeclock
import KioskNetworking
import KioskLifecycle
import KioskVerification

final class SoakAndResilienceScenariosTests: XCTestCase {

    func test_T4_SCEN04_ThousandCycleCustomerSessionSoakMemoryAndRecoverySLO() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptAssociateLogin(shiftStatus: .clockedIn)

        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com") { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"ok":true}"#)
        }

        try await rig.lifecycle.startAssociateLogin()

        let persistentListenerCalls = Tier4LockedValue<Int>(0)
        let persistentHandle = await rig.lifecycle.addTeardownListener {
            persistentListenerCalls.modify { $0 += 1 }
        }
        defer { persistentHandle.cancel() }

        let totalCycles = 1_000
        let warmupCycle = 50
        var seenSessionIds = Set<String>()
        seenSessionIds.reserveCapacity(totalCycles + 1)
        var recoveryLatenciesMs: [Double] = []
        recoveryLatenciesMs.reserveCapacity(totalCycles)
        var warmupRssBytes: UInt64 = 0
        var recoveryMetricCount = 0

        for cycle in 1...totalCycles {
            await rig.lifecycle.notifyActivity()
            let customerState = await rig.lifecycle.customerState
            let sid = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState))
            XCTAssertTrue(seenSessionIds.insert(sid).inserted, "Cycle \(cycle) must use a unique sessionId")

            // Register and cancel a transient listener to ensure zero listener-list leak
            let transient = await rig.lifecycle.addTeardownListener {}
            transient.cancel()

            // Execute lightweight internal request tagged with sessionId
            let res = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/ping/\(cycle)")!, method: "GET"),
                sessionId: sid
            )
            XCTAssertEqual(res.statusCode, 200)

            let reason: SessionEndReason = (cycle % 2 == 0) ? .completed : .canceled
            let startNs = DispatchTime.now().uptimeNanoseconds
            await rig.lifecycle.endSession(reason)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            recoveryLatenciesMs.append(elapsedMs)

            XCTAssertTrue(
                rig.runtimeHost.tornDownSessions.contains(where: { $0.sessionId == sid }),
                "Cycle \(cycle) must tear down retiring session \(sid)",
            )

            // Periodically flush test-double recording buffers to prevent harness-induced RSS growth
            if cycle % 50 == 0 {
                recoveryMetricCount += rig.telemetry.events(named: "kiosk.session.recovery_ms").count
                rig.clearHarnessRecordingBuffers()
            }

            if cycle == warmupCycle {
                warmupRssBytes = ProcessMemoryReader.currentResidentBytes()
            }
        }

        recoveryMetricCount += rig.telemetry.events(named: "kiosk.session.recovery_ms").count
        rig.clearHarnessRecordingBuffers()

        let finalRssBytes = ProcessMemoryReader.currentResidentBytes()
        XCTAssertGreaterThan(warmupRssBytes, 0, "ProcessMemoryReader must report non-zero resident memory bytes")
        XCTAssertGreaterThan(finalRssBytes, 0, "ProcessMemoryReader must report non-zero final resident memory bytes")
        XCTAssertEqual(seenSessionIds.count, totalCycles, "All 1,000 cycles must produce distinct sessionIds")
        XCTAssertEqual(persistentListenerCalls.get(), totalCycles, "Persistent listener must fire once per cycle")

        // Compute p95 recovery latency SLO (<= 1,500 ms)
        let sortedLatencies = recoveryLatenciesMs.sorted()
        let p95Index = min(sortedLatencies.count - 1, Int(Double(sortedLatencies.count) * 0.95))
        let p95Ms = sortedLatencies[p95Index]
        XCTAssertLessThanOrEqual(p95Ms, 1_500.0, "p95 recovery latency must be <= 1.5 s; got \(p95Ms) ms")

        // Verify < 5% resident memory growth post-warmup (with 8 MiB floor for tiny test processes)
        if finalRssBytes > warmupRssBytes {
            let deltaBytes = finalRssBytes - warmupRssBytes
            let effectiveBaseline = max(warmupRssBytes, 8 * 1024 * 1024)
            let growthRatio = Double(deltaBytes) / Double(effectiveBaseline)
            XCTAssertLessThan(
                growthRatio,
                0.05,
                "Resident memory growth across 1,000 cycles must be < 5% (warmup=\(warmupRssBytes), final=\(finalRssBytes), growth=\(growthRatio * 100)%)",
            )
        }

        XCTAssertEqual(recoveryMetricCount, totalCycles, "kiosk.session.recovery_ms must be emitted for every cycle")
    }

    func test_T4_SCEN05_FifteenMinuteMonotonicOfflineFailClosedAndPendingRevocationReconnectFlush() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        let profileA1 = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-scen05-A1")
        rig.scriptAssociateLogin(profile: profileA1, accessToken: "at-A1", refreshToken: "rt-A1", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profileA1)
        defer { Task { await rig.shiftSync.stop() } }
        let assocStateInitial = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateInitial, .active(profileA1))

        // Cut store WAN connectivity for T&A and PFed
        rig.shellTransport.clearRecordedRequests()
        rig.setShiftStatusHandler { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline")
        }
        rig.setRevokeHandler { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline")
        }

        // Poll 1 at t = 300_000 ms + 5s retry (immune to NTP wall-clock jumps because FakeMonotonicClock is monotonic)
        await rig.clock.advanceAndYield(byMs: 300_000, yields: 12)
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)
        let assocStatePoll1 = await rig.lifecycle.associateState
        XCTAssertEqual(assocStatePoll1, .active(profileA1))

        // Poll 2 at t = 600_000..610_000 ms (covers both fixed-rate 600k+5k and fixed-delay 605k+5k)
        await rig.clock.advanceAndYield(byMs: 295_000, yields: 12) // t = 600_000
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)   // t = 605_000
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)   // t = 610_000
        let assocStatePoll2 = await rig.lifecycle.associateState
        XCTAssertEqual(assocStatePoll2, .active(profileA1))

        // At t = 899_999 ms (1ms before 15m monotonic offline fail-closed threshold), associate MUST still be active
        await rig.clock.advanceAndYield(byMs: 289_999, yields: 12) // t = 899_999
        let assocStateBeforeThreshold = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateBeforeThreshold, .active(profileA1), "Must remain active at 899,999 ms")

        // Cross t = 900_000 ms + 5s retry in 5s steps to t = 915_000 ms (passes under both fixed-rate and fixed-delay pollers)
        await rig.clock.advanceAndYield(byMs: 1, yields: 12)       // t = 900_000
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 20)   // t = 905_000 (fixed-rate fail-closed)
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 20)   // t = 910_000 (fixed-delay Poll 3)
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 20)   // t = 915_000 (fixed-delay Retry 3 fail-closed)

        let assocStateOffline = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateOffline, .loggedOut, "15m monotonic offline must fail-closed to .loggedOut")
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.timeclock.offline_logout"))
        XCTAssertNil(rig.tokenStore.loadTokens(), "Active tokens must be wiped")
        XCTAssertEqual(rig.tokenStore.loadPendingRevocationToken(), "rt-A1", "Offline logout must persist rt-A1 in pendingRevocationToken")
        XCTAssertGreaterThanOrEqual(rig.airship.resetAssociateCallCount, 1)

        // Restore connectivity and authenticate Associate A2 -> login/reconnect flow MUST auto-flush queued rt-A1
        let profileA2 = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-scen05-A2", displayName: "Jordan Chen")
        rig.shellTransport.clearRecordedRequests()
        rig.scriptAssociateLogin(profile: profileA2, accessToken: "at-A2", refreshToken: "rt-A2", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()

        let revokeReqs = rig.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeReqs.count, 1, "Login/reconnect flow must auto-flush pendingRevocationToken without manual flush")
        let revokeBody = String(data: revokeReqs[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBody.contains("rt-A1"), "Auto-flushed revocation POST body must include rt-A1")
        XCTAssertNil(rig.tokenStore.loadPendingRevocationToken(), "Pending revocation slot must clear after auto-flush")
        let assocStateA2 = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateA2, .active(profileA2))
        let customerStateA2 = await rig.lifecycle.customerState
        XCTAssertNotNil(Tier4KioskRig.sessionId(from: customerStateA2))
    }
}
