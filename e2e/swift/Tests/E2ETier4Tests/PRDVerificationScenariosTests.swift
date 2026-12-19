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

final class PRDVerificationScenariosTests: XCTestCase {

    func test_T4_SCEN01_DirtyCustomerResetCanaryAndSandboxSnapshotAssert() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptAssociateLogin(shiftStatus: .clockedIn)

        // 1. Boot sweep + associate OAuth PKCE login + READY pre-boot
        _ = await rig.bootSweep.performBootSweep()
        try await rig.lifecycle.startAssociateLogin()

        // Verify prompt=login and PKCE S256 in disposable WebView authorize URL
        let authInvocation = try XCTUnwrap(rig.webViewPresenter.invocations.first)
        let comps = URLComponents(url: authInvocation.authorizeURL, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        XCTAssertTrue(queryItems.contains(where: { $0.name == "prompt" && $0.value == "login" }))
        XCTAssertTrue(queryItems.contains(where: { $0.name == "code_challenge_method" && $0.value == "S256" }))

        // 2. Capture clean baseline before Customer 1
        rig.sandboxVerifier.captureBaseline()

        // 3. Activate Customer 1 (0ms READY -> ACTIVE)
        await rig.lifecycle.notifyActivity()
        let customerState1 = await rig.lifecycle.customerState
        let s1 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState1))

        // 4. Dirty every customer surface: clipboard PII, slow internal API call, public CDN thumbnail, peripheral listener
        rig.sandbox.setClipboardHasContent(true)
        rig.sandbox.addCachedURL("https://cdn.public.kiosk.example.com/sku/42.png")

        let listenerFired = Tier4LockedValue<Int>(0)
        let timeline = rig.timeline
        let listenerHandle = await rig.lifecycle.addTeardownListener {
            listenerFired.modify { $0 += 1 }
            timeline.append("listener:peripheral-flush")
        }
        defer { listenerHandle.cancel() }

        rig.customerTransport.registerRoute(
            host: "api.internal.kiosk.example.com",
            delay: .virtualClock(rig.clock, milliseconds: 10_000)
        ) { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"slow":true}"#)
        }
        rig.customerTransport.registerRoute(host: "cdn.public.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(
                for: request,
                statusCode: 200,
                headers: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"],
                body: Data([0x89, 0x50, 0x4E, 0x47])
            )
        }

        let cdnRes = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://cdn.public.kiosk.example.com/sku/42.png")!, method: "GET"),
            sessionId: s1
        )
        XCTAssertEqual(cdnRes.statusCode, 200)

        let expectedSlowDeadline = rig.clock.nowMonotonicMs + 10_000
        let slowTask1 = Task<Bool, Never> {
            do {
                _ = try await rig.networkEngine.execute(
                    HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/checkout/slow")!, method: "POST"),
                    sessionId: s1
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                return Task.isCancelled
            }
        }
        let slowWaiterReady = await rig.clock.waitForCondition(timeoutMs: 5_000) {
            rig.customerTransport.activeCallCount >= 1
                && rig.clock.hasPendingWaiter(withDeadlineMs: expectedSlowDeadline)
        }
        guard slowWaiterReady else {
            slowTask1.cancel()
            rig.clock.cancelAllWaiters()
            XCTFail("Timed out waiting for slow s1 request to enter customerTransport and park on virtual clock")
            return
        }

        // Part A: Explicit cancel resets s1 cleanly
        await rig.lifecycle.endSession(.canceled)
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        let slowCanceled = await slowTask1.value
        XCTAssertTrue(slowCanceled, "Slow s1 internal request must be canceled on endSession(.canceled)")
        XCTAssertEqual(listenerFired.get(), 1, "Peripheral teardown listener must fire synchronously")
        let events = timeline.snapshot()
        let listenerIdx = try XCTUnwrap(events.firstIndex(of: "listener:peripheral-flush"))
        let teardownIdx = try XCTUnwrap(events.firstIndex(where: { $0.contains("teardownNonBlocking:\(s1)") }))
        XCTAssertLessThan(listenerIdx, teardownIdx, "Peripheral listener must execute before teardownNonBlocking")
        XCTAssertGreaterThanOrEqual(rig.sanitizer.clearClipboardCount, 1)
        XCTAssertGreaterThanOrEqual(rig.sanitizer.stopSpeechSynthesisCount, 1)

        let customerState2 = await rig.lifecycle.customerState
        let s2 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState2))
        XCTAssertNotEqual(s2, s1)
        XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterCustomerTeardown().isClean)

        // Part B: 60s native idle kill switch on abandoned/deadlocked s2
        await rig.lifecycle.notifyActivity()
        rig.sandbox.setClipboardHasContent(true)

        await rig.clock.advanceAndYield(byMs: 59_999, yields: 12)
        if case .active(let currentSid, _) = await rig.lifecycle.customerState {
            XCTAssertEqual(currentSid, s2, "s2 must remain ACTIVE at 59,999 ms")
        } else {
            XCTFail("Idle timer fired prematurely before 60,000 ms")
        }

        await rig.clock.advanceAndYield(byMs: 1, yields: 16)
        let customerState3 = await rig.lifecycle.customerState
        let s3 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState3))
        XCTAssertNotEqual(s3, s2, "Native 60s kill switch must tear down s2 and boot s3")
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.session.idle_timeout"))
        XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterCustomerTeardown().isClean)
    }

    func test_T4_SCEN02_AirshipPushForegroundAnd5mPollMidCheckoutDrainZeroLeakLogout() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-scen02")
        rig.scriptAssociateLogin(profile: profile, accessToken: "at-scen02", refreshToken: "rt-scen02", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }
        XCTAssertEqual(rig.airship.identifiedAssociateIds, ["assoc-scen02"])
        rig.sandboxVerifier.captureBaseline()

        // 1. Advance 5m (300_000 ms) -> periodic poll checks shift status and stays CLOCKED_IN
        rig.shellTransport.clearRecordedRequests()
        await rig.clock.advanceAndYield(byMs: E2EConfigFactory.defaultPollIntervalMs, yields: 16)
        XCTAssertEqual(rig.shellTransport.requests(withPathContaining: "/api/v1/shift/status").count, 1)
        let assocStateAfterPoll = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterPoll, .active(profile))

        // 2. Activate customer s1 & verify X-Kiosk-Associate-State: ACTIVE
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let s1 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState))
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com") { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"ok":true}"#)
        }
        _ = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/cart")!, method: "GET"),
            sessionId: s1
        )
        let cartReq = try XCTUnwrap(rig.customerTransport.requests(withPathContaining: "/cart").first)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: cartReq.headers), "ACTIVE")

        // 3. Switch T&A to CLOCKED_OUT and deliver Airship push + foreground within 500 ms (coalesced inside 2s window)
        rig.shellTransport.clearRecordedRequests()
        rig.setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }

        rig.airship.simulateSilentPushTickle()
        await rig.clock.advanceAndYield(byMs: 500, yields: 12)
        await rig.shiftSync.triggerCheck(.foreground)
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        XCTAssertEqual(rig.shellTransport.requests(withPathContaining: "/api/v1/shift/status").count, 1, "Push + foreground within 2s must coalesce")
        if case .draining = await rig.lifecycle.associateState {
            // Expected draining state propagated to CustomerNetworkPolicyEngine via updateAssociateStateHeader(.draining)
        } else {
            XCTFail("Expected .draining during active customer checkout")
        }
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.timeclock.drain_started"))

        // Subsequent checkout API call carries X-Kiosk-Associate-State: DRAINING from live lifecycle state
        _ = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/pay")!, method: "POST"),
            sessionId: s1
        )
        let payReq = try XCTUnwrap(rig.customerTransport.requests(withPathContaining: "/pay").first)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: payReq.headers), "Bearer at-scen02")
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: payReq.headers), "DRAINING")

        // 4. Customer completes checkout -> immediate Zero-Leak Logout with zero next RCTHost pre-boot
        let prebootsBeforeEnd = rig.runtimeHost.prebootedSessionIds.count
        await rig.lifecycle.endSession(.completed)
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        XCTAssertEqual(rig.runtimeHost.prebootedSessionIds.count, prebootsBeforeEnd)
        XCTAssertGreaterThanOrEqual(rig.airship.resetAssociateCallCount, 1)
        let revokeReqs = rig.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeReqs.count, 1)
        let revokeBody = String(data: revokeReqs[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBody.contains("rt-scen02"), "Revocation POST body must include rt-scen02")
        XCTAssertNil(rig.tokenStore.loadTokens())
        XCTAssertTrue(rig.tokenStore.snapshotAuthNamespaceKeys().isEmpty)
        XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterAssociateLogout().isClean)
        let assocStateAfterEnd = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterEnd, .loggedOut)
    }

    func test_T4_SCEN03_TenParallel401SingleFlightRefreshOneShotSkipAnd302RedirectAuthStrip() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptAssociateLogin(accessToken: "expired-at-1", refreshToken: "rt-1", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let s1 = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState))

        // Configure PFed /token refresh to return fresh-at-2 using deterministic virtual clock delay (no wall-clock sleep)
        rig.shellTransport.clearRecordedRequests()
        let freshPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "fresh-at-2",
            refreshToken: "rt-2",
            expiresInSec: 3600
        )
        rig.setTokenHandler(delayMs: 500) { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: freshPayload)
        }

        // Internal API returns 401 for expired-at-1, 200 (with Cache-Control: public to test no-store override) for fresh-at-2
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/sku/") { request in
            if ScriptedHTTPTransport.headerValue(named: "Authorization", in: request.headers) == "Bearer fresh-at-2" {
                return ScriptedHTTPTransport.response(
                    for: request,
                    statusCode: 200,
                    headers: ["Content-Type": "application/json", "Cache-Control": "public, max-age=3600"],
                    body: Data(#"{"ok":true}"#.utf8)
                )
            }
            return ScriptedHTTPTransport.unauthorizedResponse(for: request)
        }
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/upload-stream") { request in
            ScriptedHTTPTransport.unauthorizedResponse(for: request)
        }
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/always-401") { request in
            ScriptedHTTPTransport.unauthorizedResponse(for: request)
        }

        // Fire 10 parallel replayable requests + 1 concurrent isOneShotBody request in the SAME task group
        enum StormResult: Sendable {
            case replayable(HTTPResponse)
            case oneShot(HTTPResponse)
        }

        let expectedRefreshDeadline = rig.clock.nowMonotonicMs + 500
        let stormTask = Task<([HTTPResponse], HTTPResponse?), Error> {
            try await withThrowingTaskGroup(of: StormResult.self) { group in
                for i in 0..<10 {
                    group.addTask {
                        let req = HTTPRequest(
                            url: URL(string: "https://api.internal.kiosk.example.com/sku/\(i)")!,
                            method: "GET"
                        )
                        let res = try await rig.networkEngine.execute(req, sessionId: s1)
                        return .replayable(res)
                    }
                }
                group.addTask {
                    let oneShotReq = HTTPRequest(
                        url: URL(string: "https://api.internal.kiosk.example.com/upload-stream")!,
                        method: "POST",
                        body: Data("stream-payload".utf8),
                        isOneShotBody: true
                    )
                    let res = try await rig.networkEngine.execute(oneShotReq, sessionId: s1)
                    return .oneShot(res)
                }

                var replayable: [HTTPResponse] = []
                var oneShot: HTTPResponse?
                for try await item in group {
                    switch item {
                    case .replayable(let res):
                        replayable.append(res)
                    case .oneShot(let res):
                        oneShot = res
                    }
                }
                return (replayable, oneShot)
            }
        }

        // Wait deterministically for the single-flight /as/token.oauth2 refresh to park on the virtual clock
        // AND for all 10 parallel /sku/ requests to hit 401 and coalesce before resolving the refresh
        let stormReady = await rig.clock.waitForCondition(timeoutMs: 5_000) {
            rig.shellTransport.activeCallCount >= 1
                && rig.clock.hasPendingWaiter(withDeadlineMs: expectedRefreshDeadline)
                && rig.customerTransport.requests(withPathContaining: "/sku/").count >= 10
        }
        guard stormReady else {
            stormTask.cancel()
            rig.clock.cancelAllWaiters()
            XCTFail("Timed out waiting for single-flight /as/token.oauth2 refresh and 10 /sku/ 401s to coalesce")
            return
        }
        await rig.clock.advanceAndYield(byMs: 500, yields: 24)

        let (replayableResponses, maybeOneShotRes) = try await stormTask.value
        let oneShotRes = try XCTUnwrap(maybeOneShotRes)

        XCTAssertEqual(
            rig.shellTransport.requests(withPathContaining: "/as/token.oauth2").count,
            1,
            "10 parallel 401s MUST trigger exactly 1 single-flight PFed /token refresh",
        )
        XCTAssertEqual(replayableResponses.count, 10)
        for res in replayableResponses {
            XCTAssertEqual(res.statusCode, 200)
            let cc = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: res.headers)?.lowercased() ?? ""
            XCTAssertTrue(cc.contains("no-store"), "Internal API response must force Cache-Control: no-store")
        }
        XCTAssertEqual(oneShotRes.statusCode, 401, "Concurrent isOneShotBody request must NOT be replayed")
        XCTAssertEqual(rig.customerTransport.requests(withPathContaining: "/upload-stream").count, 1)

        // Verify exact 1-retry max (1 initial 401 + 1 retry after refresh = 2 total attempts, no infinite loop)
        let expectedAlways401Deadline = rig.clock.nowMonotonicMs + 500
        let always401Task = Task<HTTPResponse, Error> {
            try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/always-401")!, method: "GET"),
                sessionId: s1
            )
        }
        let always401RefreshParked = await rig.clock.waitForCondition(timeoutMs: 5_000) {
            rig.shellTransport.activeCallCount >= 1
                && rig.clock.hasPendingWaiter(withDeadlineMs: expectedAlways401Deadline)
        }
        guard always401RefreshParked else {
            always401Task.cancel()
            rig.clock.cancelAllWaiters()
            XCTFail("Timed out waiting for /always-401 refresh to park on virtual clock")
            return
        }
        await rig.clock.advanceAndYield(byMs: 500, yields: 16)

        let always401Res = try await always401Task.value
        XCTAssertEqual(always401Res.statusCode, 401)
        XCTAssertEqual(
            rig.customerTransport.requests(withPathContaining: "/always-401").count,
            2,
            "Replayable 401 must perform exact 1-retry max (2 total attempts)",
        )

        // 302 cross-host redirect to public CDN strips Authorization & X-Kiosk-Associate-State
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/promo") { request in
            ScriptedHTTPTransport.redirectResponse(
                for: request,
                statusCode: 302,
                location: URL(string: "https://cdn.public.kiosk.example.com/banner.png")!
            )
        }
        rig.customerTransport.registerRoute(host: "cdn.public.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: Data([0x01]))
        }
        let promoRes = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/promo")!, method: "GET"),
            sessionId: s1
        )
        XCTAssertEqual(promoRes.statusCode, 200)
        let bannerReq = try XCTUnwrap(rig.customerTransport.requests(forHost: "cdn.public.kiosk.example.com").first)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: bannerReq.headers))
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: bannerReq.headers))
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.network.redirect_auth_stripped"))

        // 302 redirect to unallowlisted host is blocked
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/bad-redirect") { request in
            ScriptedHTTPTransport.redirectResponse(
                for: request,
                statusCode: 302,
                location: URL(string: "https://attacker.evil.com/steal")!
            )
        }
        do {
            _ = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/bad-redirect")!, method: "GET"),
                sessionId: s1
            )
            XCTFail("Redirect to unallowlisted host must be blocked")
        } catch {
            // Expected block error
        }
        XCTAssertTrue(rig.customerTransport.requests(forHost: "attacker.evil.com").isEmpty)
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.network.host_blocked"))
    }
}
