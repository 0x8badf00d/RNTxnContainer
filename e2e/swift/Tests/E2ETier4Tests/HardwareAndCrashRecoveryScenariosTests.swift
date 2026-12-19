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

final class HardwareAndCrashRecoveryScenariosTests: XCTestCase {

    func test_T4_SCEN06_VoiceOver2_5xTimeoutEMVHoldAndNonExtendable90sWatchdog() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0, isScreenReaderActive: true)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptAssociateLogin(shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()
        let customerState1 = await rig.lifecycle.customerState
        let s1 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState1))

        let emvCleanupFired = Tier4LockedValue<Int>(0)
        let emvHandle = await rig.lifecycle.addTeardownListener {
            emvCleanupFired.modify { $0 += 1 }
        }
        defer { emvHandle.cancel() }

        // 1. VoiceOver active -> idle timeout extended 2.5x from 60,000 ms to 150,000 ms
        await rig.clock.advanceAndYield(byMs: 60_000, yields: 12)
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, s1, "VoiceOver must prevent teardown at 60,000 ms")
        } else {
            XCTFail("Session ended prematurely at 60s with VoiceOver active")
        }

        await rig.clock.advanceAndYield(byMs: 89_999, yields: 12) // t = 149_999 ms
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, s1, "VoiceOver must keep session alive at 149,999 ms")
        } else {
            XCTFail("Session ended prematurely at 149,999 ms with VoiceOver active")
        }

        // 2. At t = 149_999 ms, EMV PIN pad calls setHoldTeardown(true)
        await rig.lifecycle.setHoldTeardown(true)
        await rig.clock.advanceAndYield(byMs: 1, yields: 12) // t = 150_000 ms (VoiceOver timeout reached, but held)
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, s1, "EMV hold must defer teardown at 150,000 ms")
        } else {
            XCTFail("Session tore down while EMV hold was engaged")
        }

        // 3. Repeated setHoldTeardown(true) at t = 200_000 ms MUST NOT extend the 90s watchdog
        await rig.clock.advanceAndYield(byMs: 50_000, yields: 8) // t = 200_000 ms
        await rig.lifecycle.setHoldTeardown(true)
        await rig.lifecycle.setHoldTeardown(true)

        // At t = 239_998 ms (149_999 + 89_999 ms), still held
        await rig.clock.advanceAndYield(byMs: 39_998, yields: 12)
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, s1, "Must remain held at 89,999 ms of hold duration")
        } else {
            XCTFail("Watchdog fired 1 ms too early")
        }

        // At t = 239_999 ms (149_999 + 90_000 ms), non-extendable hard watchdog fires unconditionally
        await rig.clock.advanceAndYield(byMs: 1, yields: 16)
        XCTAssertEqual(emvCleanupFired.get(), 1, "EMV teardown listener must fire synchronously when 90s watchdog expires")
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.hold_watchdog_expired"))

        let customerState2 = await rig.lifecycle.customerState
        let s2 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState2))
        XCTAssertNotEqual(s2, s1)

        // 4. Disable VoiceOver -> next session s2 reverts to standard 60,000 ms idle kill switch
        rig.sanitizer.setScreenReaderActive(false)
        await rig.lifecycle.notifyActivity()
        await rig.clock.advanceAndYield(byMs: 60_000, yields: 16)
        let customerState3 = await rig.lifecycle.customerState
        let s3 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState3))
        XCTAssertNotEqual(s3, s2, "With VoiceOver disabled, idle kill switch must revert to 60,000 ms")
    }

    func test_T4_SCEN07_JSDeadlockRecoveryRebootSafe3StrikeCircuitBreakerAnd60sHealthyAutoClear() async throws {
        let sharedCrashStore = InMemoryCrashRecordStore()
        let sharedTokenStore = InMemoryTokenStore()
        let sharedClock = FakeMonotonicClock(initialMonotonicMs: 0, bootSessionId: "boot-scen07-1")

        let rig1 = Tier4KioskRig(
            sharedTokenStore: sharedTokenStore,
            sharedCrashStore: sharedCrashStore,
            sharedClock: sharedClock
        )
        defer { sharedClock.cancelAllWaiters() }
        rig1.scriptAssociateLogin(shiftStatus: .clockedIn)

        try await rig1.lifecycle.startAssociateLogin()

        // Part A: JS Deadlock Recovery (zero JS cooperation -> native 60s kill switch tears down s1 and boots s2)
        await rig1.lifecycle.notifyActivity()
        let customerState1 = await rig1.lifecycle.customerState
        let s1 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState1))
        rig1.sandbox.setClipboardHasContent(true)
        await sharedClock.advanceAndYield(byMs: E2EConfigFactory.defaultHardIdleTimeoutMs, yields: 16)
        let customerState2 = await rig1.lifecycle.customerState
        let s2 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState2))
        XCTAssertNotEqual(s2, s1, "Native 60s kill switch must recover deadlocked JS session")
        XCTAssertTrue(rig1.telemetry.containsEvent(named: "kiosk.session.idle_timeout"), "Deadlock recovery must emit kiosk.session.idle_timeout")
        XCTAssertTrue(rig1.runtimeHost.tornDownSessions.contains(where: { $0.sessionId == s1 }), "Deadlocked session s1 must be torn down")
        XCTAssertGreaterThanOrEqual(rig1.sanitizer.clearClipboardCount, 1, "Deadlock teardown must wipe clipboard")
        XCTAssertGreaterThanOrEqual(rig1.sanitizer.stopSpeechSynthesisCount, 1, "Deadlock teardown must stop TTS")

        // Part B: Reboot-safe 3-strike circuit breaker across OS process relaunch
        await sharedClock.advanceAndYield(byMs: 40_000, yields: 8) // t = 100_000 ms
        await rig1.lifecycle.notifyActivity()
        await rig1.lifecycle.reportRuntimeCrash(reason: "Crash #1")
        await sharedClock.advanceAndYield(byMs: 10_000, yields: 12) // t = 110_000 ms
        await rig1.lifecycle.notifyActivity()
        await rig1.lifecycle.reportRuntimeCrash(reason: "Crash #2")
        await sharedClock.advanceAndYield(byMs: 5_000, yields: 12) // t = 115_000 ms

        XCTAssertEqual(sharedCrashStore.loadCrashRecords().count, 2)

        // Simulate OS process crash & relaunch (fresh KioskLifecycleController sharing CrashRecordStore & same bootSessionId)
        let rig2 = Tier4KioskRig(
            sharedTokenStore: sharedTokenStore,
            sharedCrashStore: sharedCrashStore,
            sharedClock: sharedClock
        )
        rig2.scriptAssociateLogin(shiftStatus: .clockedIn)
        _ = await rig2.bootSweep.performBootSweep()
        XCTAssertEqual(sharedCrashStore.loadCrashRecords().count, 2, "Persisted crash records must survive OS relaunch + boot sweep")

        try await rig2.lifecycle.startAssociateLogin()
        await sharedClock.advanceAndYield(byMs: 10_000, yields: 8) // t = 125_000 ms (within 30s of Crash #1 at 100_000 ms)
        await rig2.lifecycle.notifyActivity()
        await rig2.lifecycle.reportRuntimeCrash(reason: "Crash #3 after relaunch")
        await sharedClock.advanceAndYield(byMs: 50, yields: 16)

        if case .laneClosed = await rig2.lifecycle.associateState {
            // Expected LANE_CLOSED
        } else {
            XCTFail("Expected .laneClosed on 3rd crash across relaunch, got \(await rig2.lifecycle.associateState)")
        }
        XCTAssertNotNil(rig2.runtimeHost.lastLaneClosedReason)
        XCTAssertTrue(rig2.telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_tripped"))

        // Part C: Associate manual recovery + 60s healthy session auto-clear
        await rig2.lifecycle.recoverFromLaneClosed()
        await sharedClock.advanceAndYield(byMs: 50, yields: 12)
        XCTAssertTrue(rig2.telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_manual_reset"))
        let recoveredCustomerState = await rig2.lifecycle.customerState
        XCTAssertNotNil(Tier4KioskRig.sessionId(from: recoveredCustomerState))

        // Record 1 crash, then keep next session healthy for 60,000 ms -> counter auto-clears
        await rig2.lifecycle.notifyActivity()
        await rig2.lifecycle.reportRuntimeCrash(reason: "Post-recovery crash #1")
        await sharedClock.advanceAndYield(byMs: 50, yields: 12)
        XCTAssertEqual(sharedCrashStore.loadCrashRecords().count, 1)

        await rig2.lifecycle.notifyActivity()
        // Keep session active & healthy for >= 60,000 ms via periodic notifyActivity
        await sharedClock.advanceAndYield(byMs: 30_000, yields: 8)
        await rig2.lifecycle.notifyActivity()
        await sharedClock.advanceAndYield(byMs: 31_000, yields: 12)
        await rig2.lifecycle.endSession(.completed)
        await sharedClock.advanceAndYield(byMs: 50, yields: 12)

        XCTAssertTrue(sharedCrashStore.loadCrashRecords().isEmpty, "60s healthy session must auto-clear persisted crash counter")
        XCTAssertTrue(rig2.telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_cleared"))

        // Part D: Reboot-safe monotonic uptime-reset immunity (uptime resets 1_000_000 -> 1_000 across boot sessions)
        let advanceToOneMillion = max(0, 1_000_000 - sharedClock.nowMonotonicMs)
        if advanceToOneMillion > 0 {
            await sharedClock.advanceAndYield(byMs: advanceToOneMillion, yields: 4)
        }
        await rig2.lifecycle.notifyActivity()
        await rig2.lifecycle.reportRuntimeCrash(reason: "Pre-reboot crash #1")
        await sharedClock.advanceAndYield(byMs: 50, yields: 8)
        XCTAssertEqual(sharedCrashStore.loadCrashRecords().count, 1)

        // Simulate device reboot: new bootSessionId and monotonic uptime reset from 1_000_000 down to 1_000
        sharedClock.simulateReboot(newBootSessionId: "boot-scen07-2", resetUptimeTo: 1_000, cancelPendingWaiters: true)
        let rig3 = Tier4KioskRig(
            sharedTokenStore: sharedTokenStore,
            sharedCrashStore: sharedCrashStore,
            sharedClock: sharedClock
        )
        rig3.scriptAssociateLogin(shiftStatus: .clockedIn)
        _ = await rig3.bootSweep.performBootSweep()
        try await rig3.lifecycle.startAssociateLogin()

        // 1st post-reboot crash at uptimeMs = 1_000 (at most 2 total crashes) must NOT underflow or trip LANE_CLOSED
        await rig3.lifecycle.notifyActivity()
        await rig3.lifecycle.reportRuntimeCrash(reason: "Post-reboot crash #1")
        await sharedClock.advanceAndYield(byMs: 50, yields: 12)
        if case .laneClosed = await rig3.lifecycle.associateState {
            XCTFail("Single post-reboot crash (at most 2 total crashes) must NOT trip LANE_CLOSED")
        }

        // Subsequent crashes within 30_000 ms in boot-scen07-2 (5_000 ms, 10_000 ms) must cleanly trip LANE_CLOSED
        await sharedClock.advanceAndYield(byMs: 3_950, yields: 8) // uptimeMs = 5_000
        await rig3.lifecycle.notifyActivity()
        await rig3.lifecycle.reportRuntimeCrash(reason: "Post-reboot crash #2")
        await sharedClock.advanceAndYield(byMs: 50, yields: 12)

        if case .laneClosed = await rig3.lifecycle.associateState {
            // Persisted pre-reboot crash + 2 post-reboot crashes reached 3-strike threshold (consistent with T2_FEAT12_03)
        } else {
            await sharedClock.advanceAndYield(byMs: 4_950, yields: 8) // uptimeMs = 10_000
            await rig3.lifecycle.notifyActivity()
            await rig3.lifecycle.reportRuntimeCrash(reason: "Post-reboot crash #3")
            await sharedClock.advanceAndYield(byMs: 50, yields: 16)
        }

        if case .laneClosed = await rig3.lifecycle.associateState {
            // Expected LANE_CLOSED after reboot despite uptime reset 1_000_000 -> 1_000
        } else {
            XCTFail("Expected .laneClosed within 30s in boot-scen07-2 after uptime reset, got \(await rig3.lifecycle.associateState)")
        }
        XCTAssertNotNil(rig3.runtimeHost.lastLaneClosedReason)
        XCTAssertTrue(rig3.telemetry.containsEvent(named: "kiosk.crash.circuit_breaker_tripped"))
    }
}
