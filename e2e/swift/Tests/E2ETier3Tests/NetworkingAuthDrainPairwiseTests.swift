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

final class NetworkingAuthDrainPairwiseTests: XCTestCase {

    func test_T3_PAIR05_FEAT05_FEAT09_CustomerResetCancelsTaggedInFlightRequestsWithoutTouchingShellClient() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 1_000)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptStandardAuthAndTimeclock(shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()
        let customerState1 = await rig.lifecycle.customerState
        let session1 = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState1))

        // Configure slow customer requests (5,000 ms virtual clock delay) and slow control-plane T&A request (3,000 ms)
        rig.customerTransport.registerRoute(
            host: "api.internal.kiosk.example.com",
            delay: .virtualClock(rig.clock, milliseconds: 5_000)
        ) { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"ok":true}"#)
        }
        rig.shellTransport.enqueue(
            matching: { $0.url.path.contains("/api/v1/shift/status") },
            delay: .virtualClock(rig.clock, milliseconds: 3_000)
        ) { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }

        let expectedCustomerDeadline = rig.clock.nowMonotonicMs + 5_000
        let expectedShellDeadline = rig.clock.nowMonotonicMs + 3_000

        // Launch 3 concurrent customer requests tagged with session1 + 1 control-plane T&A call
        let customerTasks: [Task<Bool, Never>] = (1...3).map { idx in
            Task {
                do {
                    let req = HTTPRequest(
                        url: URL(string: "https://api.internal.kiosk.example.com/cart/item/\(idx)")!,
                        method: "GET"
                    )
                    _ = try await rig.networkEngine.execute(req, sessionId: session1)
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return Task.isCancelled
                }
            }
        }

        let shellTask = Task<ShiftStatus, Error> {
            try await rig.timeclockClient.fetchShiftStatus(accessToken: "shell-control-token")
        }

        let waitersReady = await rig.clock.waitForCondition(timeoutMs: 5_000) {
            rig.customerTransport.activeCallCount == 3
                && rig.shellTransport.activeCallCount == 1
                && rig.clock.hasPendingWaiter(withDeadlineMs: expectedShellDeadline)
                && rig.clock.hasPendingWaiter(withDeadlineMs: expectedCustomerDeadline)
        }
        guard waitersReady else {
            customerTasks.forEach { $0.cancel() }
            shellTask.cancel()
            rig.clock.cancelAllWaiters()
            XCTFail("Timed out waiting for 3 customer requests and 1 shell T&A request to park on virtual clock")
            return
        }

        // End customer session -> must cancel all 3 customer requests without touching shellHttpClient
        await rig.lifecycle.endSession(.canceled)
        await rig.clock.advanceAndYield(byMs: 3_500, yields: 16)

        var cancelledCount = 0
        for task in customerTasks {
            if await task.value {
                cancelledCount += 1
            }
        }
        XCTAssertEqual(cancelledCount, 3, "All 3 SessionTag-registered customer requests must be canceled on reset")

        let shellResult = try await shellTask.value
        XCTAssertEqual(shellResult, .clockedIn, "Control-plane shellHttpClient T&A request must complete uninterrupted")

        let customerState2 = await rig.lifecycle.customerState
        let session2 = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState2))
        XCTAssertNotEqual(session2, session1, "Next customer session must pre-boot with a distinct sessionId")
    }

    func test_T3_PAIR06_FEAT02_FEAT06_InvalidGrantDuring401RefreshTriggersImmediateLogoutAndPreventsStaleResurrection() async throws {
        // Sub-case A: 401 -> PFed /token returns 400 invalid_grant -> forced associate logout
        let rigA = Tier3KioskRig(initialMonotonicMs: 1_000)
        defer { rigA.clock.cancelAllWaiters() }
        rigA.scriptStandardAuthAndTimeclock(accessToken: "expired-at-a", refreshToken: "revoked-rt-a", shiftStatus: .clockedIn)
        try await rigA.lifecycle.startAssociateLogin()
        await rigA.lifecycle.notifyActivity()
        let customerStateA = await rigA.lifecycle.customerState
        let sessionA = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerStateA))

        rigA.shellTransport.clearRecordedRequests()
        rigA.customerTransport.registerRoute(host: "api.internal.kiosk.example.com") { request in
            ScriptedHTTPTransport.unauthorizedResponse(for: request)
        }
        rigA.setTokenHandler { request in
            ScriptedHTTPTransport.invalidGrantResponse(for: request)
        }

        do {
            let req = HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/checkout")!, method: "POST")
            _ = try await rigA.networkEngine.execute(req, sessionId: sessionA)
            XCTFail("Expected invalid_grant failure to throw")
        } catch {
            // Unrecoverable auth failure (400 invalid_grant) propagated from CustomerNetworkPolicyEngine ->
            // route to KioskLifecycleController.handleUnrecoverableAuthFailure() (LifecycleShiftDelegate)
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected auth invalid_grant error, not mock transport error: \(error)"
            )
            await rigA.lifecycle.handleUnrecoverableAuthFailure()
        }

        await rigA.clock.advanceAndYield(byMs: 50, yields: 16)
        XCTAssertEqual(
            rigA.shellTransport.requests(withPathContaining: "/as/token.oauth2").count,
            1,
            "401 must attempt single-flight PFed /token refresh before failing with invalid_grant",
        )
        let assocStateA = await rigA.lifecycle.associateState
        XCTAssertEqual(assocStateA, .loggedOut, "invalid_grant must force associate logout")
        XCTAssertNil(rigA.tokenStore.loadTokens(), "invalid_grant must wipe tokens from SecureTokenStore")
        XCTAssertGreaterThanOrEqual(rigA.airship.resetAssociateCallCount, 1)

        // Sub-case B: Manual logout during in-flight refresh -> shared authController authGeneration guard prevents stale token writeback
        let rigB = Tier3KioskRig(initialMonotonicMs: 2_000)
        defer { rigB.clock.cancelAllWaiters() }
        rigB.scriptStandardAuthAndTimeclock(accessToken: "initial-at-b", refreshToken: "rt-b", shiftStatus: .clockedIn)
        try await rigB.lifecycle.startAssociateLogin()

        let latePayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: "stale-resurrected-token",
            refreshToken: "stale-rt",
            expiresInSec: 3600
        )
        rigB.setTokenHandler(delayMs: 2_000) { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: latePayload)
        }

        let expectedRefreshDeadline = rigB.clock.nowMonotonicMs + 2_000
        let refreshTask = Task<String?, Never> {
            try? await rigB.authController.refreshAfterUnauthorized(failedAccessToken: "initial-at-b")
        }
        let refreshWaiterReady = await rigB.clock.waitForCondition(timeoutMs: 5_000) {
            rigB.shellTransport.activeCallCount >= 1
                && rigB.clock.hasPendingWaiter(withDeadlineMs: expectedRefreshDeadline)
        }
        guard refreshWaiterReady else {
            refreshTask.cancel()
            rigB.clock.cancelAllWaiters()
            XCTFail("Timed out waiting for in-flight token refresh waiter before logout")
            return
        }

        // Logout while refresh is mid-flight
        await rigB.lifecycle.requestAssociateLogout()
        XCTAssertNil(rigB.tokenStore.loadTokens())

        // Now let the late PFed /token 200 response arrive
        await rigB.clock.advanceAndYield(byMs: 2_500, yields: 16)
        _ = await refreshTask.value

        XCTAssertNil(
            rigB.tokenStore.loadTokens(),
            "authGeneration guard MUST prevent late refresh response from resurrecting tokens after logout",
        )
        let assocStateB = await rigB.lifecycle.associateState
        XCTAssertEqual(assocStateB, .loggedOut)
    }

    func test_T3_PAIR07_FEAT04_FEAT06_DrainingAssociateStateHeaderStampedAndStrippedOnCrossHostRedirect() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 5_000)
        defer { rig.clock.cancelAllWaiters() }
        let profile = E2EConfigFactory.makeAssociateProfile(associateId: "assoc-pair07")
        rig.scriptStandardAuthAndTimeclock(profile: profile, accessToken: "valid-bearer-pair07", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.shiftSync.start(for: profile)
        defer { Task { await rig.shiftSync.stop() } }
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let sid = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))

        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/cart") { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"step":"cart"}"#)
        }
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/checkout") { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"step":"checkout"}"#)
        }
        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com", pathContains: "/receipt-img") { request in
            ScriptedHTTPTransport.redirectResponse(
                for: request,
                statusCode: 302,
                location: URL(string: "https://cdn.public.kiosk.example.com/img/receipt-1.png")!
            )
        }
        rig.customerTransport.registerRoute(host: "cdn.public.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(
                for: request,
                statusCode: 200,
                headers: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"],
                body: Data([0x89, 0x50, 0x4E, 0x47])
            )
        }

        // 1. Request while live lifecycle state is ACTIVE
        _ = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/cart")!, method: "GET"),
            sessionId: sid
        )
        let cartReq = try XCTUnwrap(rig.customerTransport.requests(withPathContaining: "/cart").first)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: cartReq.headers), "Bearer valid-bearer-pair07")
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: cartReq.headers), "ACTIVE")

        // 2. Drive live lifecycle into .draining via T&A CLOCKED_OUT + Airship push while customer session is ACTIVE
        rig.setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"CLOCKED_OUT"}"#)
        }
        rig.airship.simulateSilentPushTickle()
        await rig.clock.advanceAndYield(byMs: 50, yields: 16)

        if case .draining = await rig.lifecycle.associateState {
            // Expected live draining state propagated to CustomerNetworkPolicyEngine via updateAssociateStateHeader(.draining)
        } else {
            XCTFail("Expected live associateState == .draining after CLOCKED_OUT push, got \(await rig.lifecycle.associateState)")
        }

        // Execute customer request WITHOUT manually overriding associateState
        _ = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/checkout")!, method: "GET"),
            sessionId: sid
        )
        let checkoutReq = try XCTUnwrap(rig.customerTransport.requests(withPathContaining: "/checkout").first)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: checkoutReq.headers), "Bearer valid-bearer-pair07")
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: checkoutReq.headers), "DRAINING")

        // 3. 302 cross-host redirect from internal API to public CDN strips BOTH Authorization & X-Kiosk-Associate-State
        let redirectRes = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/receipt-img")!, method: "GET"),
            sessionId: sid
        )
        XCTAssertEqual(redirectRes.statusCode, 200)
        let cdnReq = try XCTUnwrap(rig.customerTransport.requests(forHost: "cdn.public.kiosk.example.com").first)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: cdnReq.headers), "302 cross-host redirect MUST strip Authorization")
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: cdnReq.headers), "302 cross-host redirect MUST strip X-Kiosk-Associate-State")
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.network.redirect_auth_stripped"))
    }

    func test_T3_PAIR08_FEAT06_FEAT07_InternalNoStoreBearerVsPublicCDNDiskCacheNoBearer() async throws {
        let rig = Tier3KioskRig(initialMonotonicMs: 1_000)
        defer { rig.clock.cancelAllWaiters() }
        rig.scriptStandardAuthAndTimeclock(accessToken: "valid-bearer-pair08", shiftStatus: .clockedIn)

        try await rig.lifecycle.startAssociateLogin()
        await rig.lifecycle.notifyActivity()
        let customerState = await rig.lifecycle.customerState
        let sid = try XCTUnwrap(Tier3KioskRig.sessionId(from: customerState))

        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(
                for: request,
                statusCode: 200,
                headers: ["Content-Type": "application/json", "Cache-Control": "public, max-age=3600"],
                body: Data(#"{"sku":"123"}"#.utf8)
            )
        }
        rig.customerTransport.registerRoute(host: "cdn.public.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(
                for: request,
                statusCode: 200,
                headers: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"],
                body: Data([0x01, 0x02, 0x03])
            )
        }

        // 1. Internal API: Bearer injected AND Cache-Control forced to no-store
        let internalRes = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/items")!, method: "GET"),
            sessionId: sid
        )
        let internalReq = try XCTUnwrap(rig.customerTransport.requests(forHost: "api.internal.kiosk.example.com").first)
        XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: internalReq.headers), "Bearer valid-bearer-pair08")
        let internalCacheControl = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: internalRes.headers)?.lowercased() ?? ""
        XCTAssertTrue(internalCacheControl.contains("no-store"), "Internal API response must enforce Cache-Control: no-store")

        // 2. Public CDN: NO Bearer, NO associate state, public Cache-Control preserved
        let cdnRes = try await rig.networkEngine.execute(
            HTTPRequest(url: URL(string: "https://cdn.public.kiosk.example.com/sku/123.png")!, method: "GET"),
            sessionId: sid
        )
        let cdnReq = try XCTUnwrap(rig.customerTransport.requests(forHost: "cdn.public.kiosk.example.com").first)
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "Authorization", in: cdnReq.headers))
        XCTAssertNil(ScriptedHTTPTransport.headerValue(named: "X-Kiosk-Associate-State", in: cdnReq.headers))
        let cdnCacheControl = ScriptedHTTPTransport.headerValue(named: "Cache-Control", in: cdnRes.headers)?.lowercased() ?? ""
        XCTAssertTrue(cdnCacheControl.contains("max-age=86400"), "Public CDN response must preserve public disk-cache headers")

        // 3. Unallowlisted host blocked locally before transport
        do {
            _ = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://evil.external.com/tracker.png")!, method: "GET"),
                sessionId: sid
            )
            XCTFail("Unallowlisted host must be blocked")
        } catch {
            // Expected block error
        }
        XCTAssertTrue(rig.customerTransport.requests(forHost: "evil.external.com").isEmpty)
        XCTAssertTrue(rig.telemetry.containsEvent(named: "kiosk.network.host_blocked"))
    }
}
