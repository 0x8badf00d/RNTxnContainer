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

final class LifecycleHoldCrashPairwiseTests: XCTestCase {

    func test_T3_PAIR09_FEAT09_FEAT11_HoldTeardownPausesIdleKillSwitchAndFiresSynchronousTeardownListenersOnRelease() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptStandardAuthAndTimeclock(shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()
        let customerState1 = await rig.lifecycle.customerState
        let session1 = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState1))

        let timeline = rig.timeline
        let l1Count = LockedValue<Int>(0)
        let l2Count = LockedValue<Int>(0)

        let l1 = await rig.lifecycle.addTeardownListener {
            l1Count.modify { $0 += 1 }
            timeline.append("listener:L1")
        }
        let l2 = await rig.lifecycle.addTeardownListener {
            l2Count.modify { $0 += 1 }
            timeline.append("listener:L2")
        }
        defer { l1.cancel() }
        l2.cancel()

        // Engage EMV hold at t = 40_000 ms, advance past 60_000 ms idle timeout to t = 70_000 ms
        await rig.clock.advanceAndYield(byMs: 40_000, yields: 12)
        await rig.lifecycle.setHoldTeardown(true)
        await rig.clock.advanceAndYield(byMs: 30_000, yields: 16)

        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, session1, "Hold must keep session1 active past 60,000 ms idle timeout")
        } else {
            XCTFail("Expected session1 to remain .active while held")
        }
        XCTAssertEqual(l1Count.get(), 0, "Teardown listener L1 must not fire while held")
        XCTAssertTrue(rig.runtimeHost.tornDownSessions.isEmpty)

        // Release hold at t = 75_000 ms -> deferred teardown fires immediately
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 8)
        await rig.lifecycle.setHoldTeardown(false)
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        XCTAssertEqual(l1Count.get(), 1, "Active listener L1 must fire synchronously on release")
        XCTAssertEqual(l2Count.get(), 0, "Canceled listener L2 must NOT fire")

        let events = timeline.snapshot()
        let l1Index = try XCTUnwrap(events.firstIndex(of: "listener:L1"))
        let teardownIndex = try XCTUnwrap(events.firstIndex(where: { $0.contains("teardownNonBlocking:\(session1)") }))
        XCTAssertLessThan(l1Index, teardownIndex, "Synchronous teardownListeners must fire BEFORE teardownNonBlocking")

        XCTAssertGreaterThanOrEqual(rig.sanitizer.clearClipboardCount, 1)
        XCTAssertGreaterThanOrEqual(rig.sanitizer.stopSpeechSynthesisCount, 1)
        let customerState2 = await rig.lifecycle.customerState
        let session2 = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState2))
        XCTAssertNotEqual(session2, session1)
    }

    func test_T3_PAIR10_FEAT09_FEAT11_FEAT12_RepeatedCustomerCrashesTriggerTeardownAndTrip3StrikeCircuitBreaker() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptStandardAuthAndTimeclock(shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()

        let listenerFired = LockedValue<Int>(0)
        let handle = await rig.lifecycle.addTeardownListener {
            listenerFired.modify { $0 += 1 }
        }
        defer { handle.cancel() }

        // Crash #1 at t = 1_000 ms -> recovers to s2
        await rig.clock.advanceAndYield(byMs: 1_000, yields: 8)
        await rig.lifecycle.reportRuntimeCrash(reason: "JS fatal #1")
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)
        XCTAssertEqual(rig.crashStore.storedRecords.count, 1)
        XCTAssertEqual(listenerFired.get(), 1)
        XCTAssertEqual(rig.runtimeHost.prebootedSessionIds.count, 2, "Crash #1 must recover into fresh READY s2")

        // Crash #2 at t = 10_000 ms -> recovers to s3
        await rig.lifecycle.notifyActivity()
        await rig.clock.advanceAndYield(byMs: 9_000, yields: 8)
        await rig.lifecycle.reportRuntimeCrash(reason: "JS fatal #2")
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)
        XCTAssertEqual(rig.crashStore.storedRecords.count, 2)
        XCTAssertEqual(listenerFired.get(), 2)
        XCTAssertEqual(rig.runtimeHost.prebootedSessionIds.count, 3, "Crash #2 must recover into fresh READY s3")

        // Crash #3 at t = 25_000 ms (within 30,000 ms window) -> trips LANE_CLOSED, zero s4 pre-boot
        await rig.lifecycle.notifyActivity()
        await rig.clock.advanceAndYield(byMs: 15_000, yields: 8)
        await rig.lifecycle.reportRuntimeCrash(reason: "JS fatal #3")
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        XCTAssertEqual(rig.crashStore.storedRecords.count, 3)
        XCTAssertEqual(rig.runtimeHost.prebootedSessionIds.count, 3, "3rd crash must halt pre-booting (no s4)")
        if case .laneClosed = await rig.lifecycle.associateState {
            // Expected LANE_CLOSED
        } else {
            XCTFail("Expected AssociateSessionState.laneClosed after 3 crashes in 30s, got \(await rig.lifecycle.associateState)")
        }
        XCTAssertNotNil(rig.runtimeHost.lastLaneClosedReason, "showLaneClosedScreen must be presented")
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.crash.recorded"))
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_tripped"))
    }

    func test_T3_PAIR11_FEAT02_FEAT12_BootSweepMovesOrphanedRefreshTokenToPendingQueueAndPreservesCrashHistory() async throws {
        let orphanedTokens = E2EConfigFactory.makeOAuthTokens(
            accessToken: "orphan-access-token",
            refreshToken: "orphan-rt-pair11"
        )
        let priorCrashes = [
            CrashRecord(monotonicMs: 1_000, bootSessionId: "boot-pair11", reason: "Prior crash #1"),
            CrashRecord(monotonicMs: 5_000, bootSessionId: "boot-pair11", reason: "Prior crash #2"),
        ]

        let rig = Tier3KioskRig(
            initialMonotonicMs: 10_000,
            bootSessionId: "boot-pair11",
            initialTokens: orphanedTokens,
            initialCrashRecords: priorCrashes
        )
        defer { rig.clock.cancelAllWaiters() }
        rig.sandbox.setClipboardHasContent(true)

        // Simulate offline during boot sweep so orphaned refresh token stays queued in pendingRevocationToken
        rig.setRevokeHandler { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline at boot")
        }

        _ = await rig.bootSweep.performBootSweep()

        XCTAssertNil(rig.tokenStore.loadTokens(), "Boot sweep must wipe orphaned active tokens")
        XCTAssertEqual(
            rig.tokenStore.loadPendingRevocationToken(),
            "orphan-rt-pair11",
            "Boot sweep must move orphaned refresh token into max-1 pendingRevocationToken slot when offline",
        )
        XCTAssertGreaterThanOrEqual(rig.sanitizer.clearClipboardCount, 1, "Boot sweep must clear clipboard")
        XCTAssertFalse(rig.sandbox.captureClipboardHasContent())
        XCTAssertEqual(rig.crashStore.loadCrashRecords().count, 2, "Boot sweep must preserve persisted crash history")

        // 3rd crash at t = 15_000 ms (same bootSessionId, within 30s) must trip circuit breaker
        rig.clock.advance(byMs: 5_000)
        let tripped = rig.crashBreaker.recordCrash(reason: "Startup crash #3")
        XCTAssertTrue(tripped, "3rd crash within 30s window must trip CrashCircuitBreaker")
        XCTAssertTrue(rig.crashBreaker.isTripped())
    }
}
