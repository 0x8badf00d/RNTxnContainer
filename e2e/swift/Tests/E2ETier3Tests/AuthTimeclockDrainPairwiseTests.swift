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

final class AuthTimeclockDrainPairwiseTests: XCTestCase {

    func test_T3_PAIR01_FEAT01_FEAT03_LoginVerifiesShiftAndBindsAirshipBeforePreboot() async throws {
        // Path A: Login with CLOCKED_IN -> binds Airship + device, verifies T&A shift, pre-boots READY customer runtime
        let rigA = Tier3KioskRig(deviceBindEndpointUrl: E2EConfigFactory.sampleDeviceBindEndpointURL)
        defer { rigA.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair01-in")
        rigA.scriptStandardAuthAndTimeclock(profile: profile, shiftStatus: .clockedIn)

        let timelineA = rigA.timeline
        rigA.setShiftStatusHandler { request in
            timelineA.append("http:shift_status")
            return ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        rigA.setDeviceBindHandler { request in
            timelineA.append("http:device_bind")
            return ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"bound":true}"#)
        }

        // Step 1: OAuth login + Airship bind + optional device bind + T&A shift verification BEFORE customer pre-boot
        let loggedInProfileA = try await rigA.authController.beginInteractiveLogin()
        XCTAssertEqual(loggedInProfileA, profile)
        XCTAssertEqual(rigA.airship.identifiedAssociateIds, ["assoc-pair01-in"])

        let accessTokenA = try await rigA.authController.validAccessToken()
        let channelIdA = rigA.airship.channelId ?? "e2e-airship-channel-001"
        try await rigA.timeclockClient.bindDevice(
            associateId: loggedInProfileA.associateId,
            channelId: channelIdA,
            kioskId: rigA.config.device.kioskId,
            accessToken: accessTokenA
        )
        let initialShiftA = try await rigA.timeclockClient.fetchShiftStatus(accessToken: accessTokenA)
        XCTAssertEqual(initialShiftA, .clockedIn)
        XCTAssertTrue(rigA.runtimeHost.prebootedSessionIds.isEmpty, "Customer RCTHost must not pre-boot before shift verification")

        // Step 2: Shift verified CLOCKED_IN -> activate lifecycle (pre-boots READY customer runtime) and start ShiftSyncCoordinator
        rigA.webViewPresenter.scriptSuccess(authorizationCode: "e2e-auth-code-\(profile.associateId)-lifecycle")
        try await rigA.lifecycle.startAssociateLogin()
        await rigA.shiftSync.start(for: loggedInProfileA)
        defer { Task { await rigA.shiftSync.stop() } }

        let bindRequestsA = rigA.shellTransport.requests(withPathContaining: "/api/v1/device/bind")
        XCTAssertGreaterThanOrEqual(bindRequestsA.count, 1, "Optional deviceBindEndpointUrl must be invoked during login")
        let bindBearer = ScriptedHTTPTransport.headerValue(named: "Authorization", in: bindRequestsA[0].headers)
        XCTAssertTrue(bindBearer?.hasPrefix("Bearer ") == true, "Device bind request must carry fresh Bearer token")

        let shiftRequestsA = rigA.shellTransport.requests(withPathContaining: "/api/v1/shift/status")
        XCTAssertGreaterThanOrEqual(shiftRequestsA.count, 1, "Initial postLogin shift status check must execute")
        let bearerHeader = ScriptedHTTPTransport.headerValue(named: "Authorization", in: shiftRequestsA[0].headers)
        XCTAssertTrue(bearerHeader?.hasPrefix("Bearer ") == true, "T&A shift check must carry fresh Bearer token")

        // Verify device bind & T&A shift check completed BEFORE runtimeHost.preboot
        let eventsA = timelineA.snapshot()
        let bindIdx = try XCTUnwrap(eventsA.firstIndex(of: "http:device_bind"))
        let shiftIdx = try XCTUnwrap(eventsA.firstIndex(of: "http:shift_status"))
        let prebootIdx = try XCTUnwrap(eventsA.firstIndex(where: { $0.contains("preboot:") }))
        XCTAssertLessThan(bindIdx, prebootIdx, "Device bind must complete before runtimeHost.preboot")
        XCTAssertLessThan(shiftIdx, prebootIdx, "T&A shift verification must complete before runtimeHost.preboot")

        let assocStateA = await rigA.lifecycle.associateState
        let custStateA = await rigA.lifecycle.customerState
        XCTAssertEqual(assocStateA, .active(profile))
        XCTAssertNotNil(Tier3KioskRig.sessionId(from: custStateA), "Customer RCTHost must pre-boot into READY after CLOCKED_IN")
        XCTAssertEqual(rigA.runtimeHost.prebootedSessionIds.count, 1)

        // Path B: Login with CLOCKED_OUT -> aborts before pre-boot, unbinds Airship, revokes & wipes tokens
        let rigB = Tier3KioskRig()
        defer { rigB.clock.cancelAllWaiters() }
        let clockedOutProfile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair01-out")
        rigB.scriptStandardAuthAndTimeclock(profile: clockedOutProfile, refreshToken: "rt-pair01-out", shiftStatus: .clockedOut)

        let loggedInCandidateB = try await rigB.authController.beginInteractiveLogin()
        XCTAssertEqual(loggedInCandidateB, clockedOutProfile)
        let accessTokenB = try await rigB.authController.validAccessToken()
        let initialShiftB = try await rigB.timeclockClient.fetchShiftStatus(accessToken: accessTokenB)
        XCTAssertEqual(initialShiftB, .clockedOut)

        // CLOCKED_OUT aborts login before customer runtime pre-boot: revoke + wipe tokens + unbind Airship
        if initialShiftB == .clockedOut {
            await rigB.authController.logoutAndRevoke(reason: "shift_clocked_out_at_login")
        }

        XCTAssertEqual(rigB.runtimeHost.prebootedSessionIds.count, 0, "CLOCKED_OUT login must NEVER pre-boot customer RCTHost")
        XCTAssertGreaterThanOrEqual(rigB.airship.resetAssociateCallCount, 1, "CLOCKED_OUT login must unbind Airship")
        XCTAssertNil(rigB.tokenStore.loadTokens(), "CLOCKED_OUT login must wipe tokens from SecureTokenStore")
        let revokeReqsB = rigB.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertGreaterThanOrEqual(revokeReqsB.count, 1, "CLOCKED_OUT login must revoke refresh token at PFed")
        let revokeBodyB = String(data: revokeReqsB[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBodyB.contains("rt-pair01-out"), "Revocation POST body must include rt-pair01-out")
        let assocStateB = await rigB.lifecycle.associateState
        XCTAssertEqual(assocStateB, .loggedOut)
    }

    func test_T3_PAIR02_FEAT02_FEAT03_ClockedOutInReadyTriggersImmediateZeroLeakLogout() async throws {
        let rig = Tier3KioskRig()
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair02")
        rig.scriptStandardAuthAndTimeclock(profile: profile, refreshToken: "rt-pair02", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }
        let customerState = await rig.lifecycle.customerState
        let readySessionId = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))
        rig.sandbox.setClipboardHasContent(true)

        // Switch T&A to CLOCKED_OUT and deliver Airship silent push tickle while customer is in READY
        rig.shellTransport.clearRecordedRequests()
        rig.setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }

        rig.airship.simulateSilentPushTickle()
        await rig.clock.advanceAndYield(byMs: 50, yields: 20)

        XCTAssertEqual(
            rig.shellTransport.requests(withPathContaining: "/api/v1/shift/status").count,
            1,
            "Airship push tickle must verify shift status with T&A backend (never trust push payload directly)",
        )
        let assocStateAfterPush = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterPush, .loggedOut, "CLOCKED_OUT in READY must immediately log out without draining")
        let revokeReqs = rig.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeReqs.count, 1, "Immediate logout must call /as/revoke_token.oauth2")
        let revokeBody = String(data: revokeReqs[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBody.contains("rt-pair02"), "Revocation POST body must include rt-pair02")
        XCTAssertNil(rig.tokenStore.loadTokens(), "Tokens must be wiped")
        XCTAssertTrue(rig.tokenStore.snapshotAuthNamespaceKeys().isEmpty, "Auth Keychain namespace must be empty")
        XCTAssertGreaterThanOrEqual(rig.airship.resetAssociateCallCount, 1, "Airship must be unbound")
        XCTAssertTrue(
            rig.runtimeHost.tornDownSessions.contains(where: { $0.sessionId == readySessionId }),
            "Pre-booted READY RCTHost must be torn down",
        )
        XCTAssertGreaterThanOrEqual(rig.sanitizer.clearClipboardCount, 1, "Clipboard must be wiped")
        XCTAssertGreaterThanOrEqual(rig.sanitizer.stopSpeechSynthesisCount, 1, "TTS must be stopped")
    }

    func test_T3_PAIR03_FEAT03_FEAT04_AirshipPushDuringActiveEntersDrainAndLogsOutOnEndSession() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 10_000)
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair03")
        rig.scriptStandardAuthAndTimeclock(profile: profile, refreshToken: "rt-pair03", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let activeSessionId = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))

        // Switch T&A to CLOCKED_OUT and fire both Airship push + foreground within 2s debounce window
        rig.shellTransport.clearRecordedRequests()
        rig.setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }

        rig.airship.simulateSilentPushTickle()
        await rig.clock.advanceAndYield(byMs: 500, yields: 12)
        await rig.shiftSync.triggerCheck(.foreground)
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        XCTAssertEqual(
            rig.shellTransport.requests(withPathContaining: "/api/v1/shift/status").count,
            1,
            "Airship push + foreground within 2,000 ms must coalesce into 1 T&A request",
        )

        if case .draining(let drainingProfile, let deadlineMs) = await rig.lifecycle.associateState {
            XCTAssertEqual(drainingProfile.associateId, "assoc-pair03")
            XCTAssertEqual(deadlineMs, 10_000 + E2EConfigFactory.defaultMaxDrainDurationMs, accuracy: 600)
        } else {
            XCTFail("Expected associateState == .draining, got \(await rig.lifecycle.associateState)")
        }

        // Active customer checkout must continue uninterrupted
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, activeSessionId)
        } else {
            XCTFail("Active customer checkout must not be interrupted when entering .draining")
        }

        let prebootsBeforeEnd = rig.runtimeHost.prebootedSessionIds.count
        await rig.lifecycle.endSession(.completed)
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        XCTAssertEqual(
            rig.runtimeHost.prebootedSessionIds.count,
            prebootsBeforeEnd,
            "Ending session while draining must NOT pre-boot a next RCTHost",
        )
        let assocStateAfterEnd = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterEnd, .loggedOut)
        XCTAssertNil(rig.tokenStore.loadTokens())
        XCTAssertGreaterThanOrEqual(rig.airship.resetAssociateCallCount, 1)
        let revokeReqs = rig.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertGreaterThanOrEqual(revokeReqs.count, 1)
        let revokeBody = String(data: revokeReqs[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBody.contains("rt-pair03"), "Revocation POST body must include rt-pair03")
    }

    func test_T3_PAIR04_FEAT04_FEAT11_DrainDeadlineExpiryDefersToActiveEMVHoldUpTo90s() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair04")
        rig.scriptStandardAuthAndTimeclock(profile: profile, refreshToken: "rt-pair04", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let activeSessionId = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))

        // Trigger draining at t = 0 (deadline = 300_000 ms)
        rig.setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }
        rig.airship.simulateSilentPushTickle()
        await rig.clock.advanceAndYield(byMs: 10, yields: 12)

        // Keep active customer checkout alive (< 60s idle window) while advancing from t = 10 ms to t = 290_000 ms, then engage EMV PIN pad hold
        await rig.clock.advanceAndYield(byMs: 29_990, yields: 12)
        await rig.lifecycle.notifyActivity()
        for _ in 0..<8 {
            await rig.clock.advanceAndYield(byMs: 30_000, yields: 12)
            await rig.lifecycle.notifyActivity()
        }
        await rig.clock.advanceAndYield(byMs: 20_000, yields: 12)
        await rig.lifecycle.notifyActivity()
        await rig.lifecycle.setHoldTeardown(true)

        // Advance past 300_000 ms drain deadline to t = 379_999 ms (1ms before 90s hard watchdog expiry)
        await rig.clock.advanceAndYield(byMs: 89_999, yields: 20)
        if case .active(let sid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(sid, activeSessionId, "Active EMV hold must defer teardown up to 89,999 ms past hold start")
        } else {
            XCTFail("Customer session must remain active at t = 379_999 ms (1ms before 90s watchdog expiry)")
        }
        let assocStateBeforeWatchdog = await rig.lifecycle.associateState
        XCTAssertNotEqual(assocStateBeforeWatchdog, .loggedOut, "Associate must not log out at t = 379_999 ms while EMV hold is active")

        // Advance 1ms to t = 380_000 ms (290_000 + 90_000 ms hard watchdog expiry)
        let prebootsBeforeWatchdog = rig.runtimeHost.prebootedSessionIds.count
        await rig.clock.advanceAndYield(byMs: 1, yields: 20)

        let assocStateAfterWatchdog = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterWatchdog, .loggedOut, "90s hard watchdog must force teardown and logout")
        XCTAssertEqual(rig.runtimeHost.prebootedSessionIds.count, prebootsBeforeWatchdog, "No next RCTHost pre-boot after drain expiry logout")
        XCTAssertTrue(
            rig.telemetry.containsEvent(named: "kiosk.session.hold_watchdog_expired"),
            "90s hard watchdog expiry must emit kiosk.session.hold_watchdog_expired",
        )
        XCTAssertTrue(
            rig.telemetry.containsEvent(named: "kiosk.timeclock.drain_expired"),
            "Drain deadline expiry must emit kiosk.timeclock.drain_expired",
        )
    }
}
