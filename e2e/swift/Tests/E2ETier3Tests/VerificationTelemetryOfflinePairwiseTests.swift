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

final class VerificationTelemetryOfflinePairwiseTests: XCTestCase {

    func test_T3_PAIR12_FEAT12_FEAT15_PostCrashTeardownPassesSandboxSnapshotVerifier() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 1_000)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptStandardAuthAndTimeclock(shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        rig.sandboxVerifier.captureBaseline()

        await rig.lifecycle.notifyActivity()
        rig.sandbox.setClipboardHasContent(true)
        rig.sandbox.addCachedURL("https://cdn.public.kiosk.example.com/sku/thumb.png")

        // Trigger abnormal unhandled fatal crash -> teardown clears clipboard while preserving public CDN cache
        await rig.lifecycle.reportRuntimeCrash(reason: "Simulated fatal JS crash")
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        let cleanResult = rig.sandboxVerifier.verifyCleanAfterCustomerTeardown()
        XCTAssertTrue(cleanResult.isClean, "Post-crash teardown must pass SandboxSnapshotVerifier cleanly")

        // Mutation/sensitivity check: inject dirty canary (cookie + internal cached URL + clipboard) and prove verifier fails loudly
        rig.sandbox.setHTTPCookieCount(1)
        rig.sandbox.addCachedURL("https://api.internal.kiosk.example.com/customer/pii")
        rig.sandbox.setClipboardHasContent(true)

        let dirtyResult = rig.sandboxVerifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(dirtyResult.isClean, "SandboxSnapshotVerifier MUST fail loudly when dirty canary artifacts remain")
    }

    func test_T3_PAIR13_FEAT09_FEAT14_LifecycleTransitionsEmitCompletePIIFreeHostMetrics() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }

        let piiProfile = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-pii-check",
            displayName: "Jane Doe"
        )
        let secretToken = "secret-access-token-xyz-999"
        rig.scriptStandardAuthAndTimeclock(
            profile: piiProfile,
            accessToken: secretToken,
            refreshToken: "secret-refresh-token-xyz-999",
            shiftStatus: .clockedIn
        )

        try await rig.lifecycle.startAssociateLogin()

        // Cycle 1: READY -> ACTIVE -> endSession(.completed) -> READY
        await rig.lifecycle.notifyActivity()
        await rig.clock.advanceAndYield(byMs: 2_000, yields: 8)
        await rig.lifecycle.endSession(.completed)
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        // Cycle 2: READY -> ACTIVE -> 60s idle timeout -> READY
        await rig.lifecycle.notifyActivity()
        await rig.clock.advanceAndYield(byMs: E2EConfigFactory.defaultHardIdleTimeoutMs, yields: 16)

        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.activated"))
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.ended"))
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.recovery_ms"))
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.idle_timeout"))

        let violations = rig.telemetry.findPIIViolations(forbiddenSubstrings: [
            secretToken,
            "secret-refresh-token-xyz-999",
            "Jane Doe",
        ])
        XCTAssertTrue(violations.isEmpty, "Telemetry metrics must contain ZERO PII violations; found: \(violations)")
    }

    func test_T3_PAIR14_FEAT03_FEAT11_OfflineFailClosedAt15mDefersToActiveEMVHoldThenLogsOut() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair14")
        rig.scriptStandardAuthAndTimeclock(profile: profile, refreshToken: "rt-pair14-offline", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }

        // Cut network to both T&A and PFed while kiosk remains in .ready (no active idle timer)
        rig.setShiftStatusHandler { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("store WAN down")
        }
        rig.setRevokeHandler { _ in
            throw ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("store WAN down")
        }

        // Advance to t = 890_000 ms in .ready, then start customer checkout and engage EMV hold at t = 895_000 ms (5s before 15m offline fail-closed threshold)
        await rig.clock.advanceAndYield(byMs: 300_000, yields: 12)
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)
        await rig.clock.advanceAndYield(byMs: 300_000, yields: 12)
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)
        await rig.clock.advanceAndYield(byMs: 280_000, yields: 12)
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let activeSessionId = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))
        await rig.clock.advanceAndYield(byMs: 5_000, yields: 12)
        await rig.lifecycle.setHoldTeardown(true)

        // Cross 900_000 ms + 5s retry -> hold keeps active EMV transaction alive at t = 910_000 ms
        await rig.clock.advanceAndYield(byMs: 15_000, yields: 16)
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, activeSessionId, "Active EMV hold must defer 15m offline fail-closed logout")
        } else {
            XCTFail("Customer session must stay active while EMV hold is held")
        }
        let assocStateWhileHeld = await rig.lifecycle.associateState
        XCTAssertNotEqual(assocStateWhileHeld, .loggedOut)

        // Release EMV hold at t = 920_000 ms -> immediate fail-closed logout + offline pending revocation queued
        await rig.clock.advanceAndYield(byMs: 10_000, yields: 8)
        await rig.lifecycle.setHoldTeardown(false)
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        let assocStateAfterRelease = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterRelease, .loggedOut)
        XCTAssertNil(rig.tokenStore.loadTokens(), "Active tokens must be wiped on offline fail-closed logout")
        XCTAssertEqual(
            rig.tokenStore.loadPendingRevocationToken(),
            "rt-pair14-offline",
            "Offline fail-closed logout must queue refresh token in max-1 pendingRevocationToken slot",
        )
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.timeclock.offline_logout"))
    }
}
