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

final class MultiAssociateShiftHandoffScenarioTests: XCTestCase {

    func test_T4_SCEN08_MultiAssociateShiftHandoffIsolationUnderContinuousPOSLoad() async throws {
        let rig = Tier4KioskRig(initialMonotonicMs: 0)
        defer { rig.clock.cancelAllWaiters() }

        rig.customerTransport.registerRoute(host: "api.internal.kiosk.example.com") { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"ok":true}"#)
        }
        rig.customerTransport.registerRoute(host: "cdn.public.kiosk.example.com") { request in
            ScriptedHTTPTransport.response(
                for: request,
                statusCode: 200,
                headers: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"],
                body: Data([0x89, 0x50, 0x4E, 0x47])
            )
        }

        // Shift 1: Associate A1 ("Alice") runs 5 consecutive customer checkouts
        let profileA1 = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-1",
            displayName: "Alice",
            roles: ["CASHIER"],
            permissions: ["pos.checkout"]
        )
        rig.scriptAssociateLogin(profile: profileA1, accessToken: "tok-A1", refreshToken: "rt-A1", shiftStatus: .clockedIn)
        try await rig.lifecycle.startAssociateLogin()
        rig.sandboxVerifier.captureBaseline()
        XCTAssertEqual(rig.airship.currentAssociateId, "assoc-1")

        for i in 1...5 {
            await rig.lifecycle.notifyActivity()
            let customerState = await rig.lifecycle.customerState
            let sid = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState))
            rig.sandbox.setClipboardHasContent(true)
            rig.sandbox.addCachedURL("https://cdn.public.kiosk.example.com/sku/item-\(i).png")

            _ = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/shift1/order/\(i)")!, method: "POST"),
                sessionId: sid
            )
            _ = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://cdn.public.kiosk.example.com/sku/item-\(i).png")!, method: "GET"),
                sessionId: sid
            )
            await rig.lifecycle.endSession(.completed)
            await rig.clock.advanceAndYield(byMs: 25, yields: 8)
            XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterCustomerTeardown().isClean)
        }

        let shift1InternalReqs = rig.customerTransport.requests(withPathContaining: "/shift1/order/")
        XCTAssertEqual(shift1InternalReqs.count, 5)
        for req in shift1InternalReqs {
            XCTAssertEqual(ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers), "Bearer tok-A1")
        }

        // Manual Shift Handoff: A1 logs out from READY
        rig.shellTransport.clearRecordedRequests()
        await rig.lifecycle.requestAssociateLogout()
        await rig.clock.advanceAndYield(byMs: 50, yields: 12)

        let assocStateAfterLogout = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateAfterLogout, .loggedOut)
        XCTAssertNil(rig.airship.currentAssociateId, "Airship must be unbound after A1 logout")
        let revokeReqs = rig.shellTransport.requests(withPathContaining: "/as/revoke_token.oauth2")
        XCTAssertEqual(revokeReqs.count, 1)
        let revokeBody = String(data: revokeReqs[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(revokeBody.contains("rt-A1"), "A1 logout revocation POST body must include rt-A1")
        XCTAssertNil(rig.tokenStore.loadTokens())
        XCTAssertTrue(rig.tokenStore.snapshotAuthNamespaceKeys().isEmpty)
        XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterAssociateLogout().isClean)

        // Shift 2: Associate A2 ("Bob") logs in and runs 5 consecutive customer checkouts
        let profileA2 = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-2",
            displayName: "Bob",
            roles: ["SUPERVISOR"],
            permissions: ["pos.checkout", "pos.override"]
        )
        rig.scriptAssociateLogin(profile: profileA2, accessToken: "tok-A2", refreshToken: "rt-A2", shiftStatus: .clockedIn)
        try await rig.lifecycle.startAssociateLogin()

        let assocStateA2 = await rig.lifecycle.associateState
        XCTAssertEqual(assocStateA2, .active(profileA2))
        XCTAssertEqual(rig.airship.currentAssociateId, "assoc-2", "Airship must be bound strictly to assoc-2")

        for i in 1...5 {
            await rig.lifecycle.notifyActivity()
            let customerState = await rig.lifecycle.customerState
            let sid = try XCTUnwrap(Tier4KioskRig.sessionId(from: customerState))
            _ = try await rig.networkEngine.execute(
                HTTPRequest(url: URL(string: "https://api.internal.kiosk.example.com/shift2/order/\(i)")!, method: "POST"),
                sessionId: sid
            )
            await rig.lifecycle.endSession(.completed)
            await rig.clock.advanceAndYield(byMs: 25, yields: 8)
            XCTAssertTrue(rig.sandboxVerifier.verifyCleanAfterCustomerTeardown().isClean)
        }

        // Assert zero cross-associate leakage
        let shift2InternalReqs = rig.customerTransport.requests(withPathContaining: "/shift2/order/")
        XCTAssertEqual(shift2InternalReqs.count, 5)
        for req in shift2InternalReqs {
            let authHeader = ScriptedHTTPTransport.headerValue(named: "Authorization", in: req.headers)
            XCTAssertEqual(authHeader, "Bearer tok-A2", "Shift 2 requests must strictly carry tok-A2")
            XCTAssertNotEqual(authHeader, "Bearer tok-A1", "Shift 1 token must NEVER leak into Shift 2")
        }

        // Verify telemetry contains zero PII or tokens from either associate
        let piiViolations = rig.telemetry.findPIIViolations(forbiddenSubstrings: [
            "tok-A1", "rt-A1", "Alice",
            "tok-A2", "rt-A2", "Bob",
        ])
        XCTAssertTrue(piiViolations.isEmpty, "Telemetry must contain zero PII across shift handoff; found: \(piiViolations)")
    }
}
