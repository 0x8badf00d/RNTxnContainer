import Foundation
import XCTest
import KioskCore

final class KioskModelsTests: XCTestCase {
    func testAssociateProfileCodableAndEquatable() throws {
        let profile = AssociateProfile(
            associateId: "assoc-42",
            displayName: "Alex Rivera",
            roles: ["cashier", "lead"],
            permissions: ["pos.void", "pos.refund"],
            storeId: "store-0102"
        )
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(AssociateProfile.self, from: data)
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.hashValue, profile.hashValue)
    }

    func testKioskDeviceConfigCodableAndAllEnvironments() throws {
        XCTAssertEqual(
            Set(KioskDeviceConfig.Environment.allCases),
            Set([.dev, .stage, .prod])
        )
        for env in KioskDeviceConfig.Environment.allCases {
            let device = KioskDeviceConfig(
                storeId: "store-99",
                kioskId: "kiosk-03",
                terminalId: "term-03",
                environment: env
            )
            let data = try JSONEncoder().encode(device)
            let decoded = try JSONDecoder().decode(KioskDeviceConfig.self, from: data)
            XCTAssertEqual(decoded, device)
        }
    }

    func testSessionEndReasonRawValuesAndCodable() throws {
        XCTAssertEqual(SessionEndReason.completed.rawValue, "COMPLETED")
        XCTAssertEqual(SessionEndReason.canceled.rawValue, "CANCELED")
        XCTAssertEqual(SessionEndReason.error.rawValue, "ERROR")
        for reason in SessionEndReason.allCases {
            let data = try JSONEncoder().encode(reason)
            let decoded = try JSONDecoder().decode(SessionEndReason.self, from: data)
            XCTAssertEqual(decoded, reason)
        }
    }

    func testAssociateStateHeaderRawValues() {
        XCTAssertEqual(AssociateStateHeader.headerName, "X-Kiosk-Associate-State")
        XCTAssertEqual(AssociateStateHeader.active.rawValue, "ACTIVE")
        XCTAssertEqual(AssociateStateHeader.draining.rawValue, "DRAINING")
    }

    func testShiftStatusAndShiftSyncTriggerValues() throws {
        XCTAssertEqual(ShiftStatus.clockedIn.rawValue, "CLOCKED_IN")
        XCTAssertEqual(ShiftStatus.clockedOut.rawValue, "CLOCKED_OUT")
        XCTAssertEqual(
            Set(ShiftSyncTrigger.allCases),
            Set([.postLogin, .airshipPush, .foreground, .periodicPoll])
        )
        for status in ShiftStatus.allCases {
            let encoded = try JSONEncoder().encode(status)
            XCTAssertEqual(try JSONDecoder().decode(ShiftStatus.self, from: encoded), status)
        }
    }

    func testAssociateAndCustomerSessionStateEquatableAndSessionId() {
        let profile = AssociateProfile(associateId: "a1", displayName: "A", storeId: "s1")
        XCTAssertEqual(AssociateSessionState.bootingShell, .bootingShell)
        XCTAssertEqual(AssociateSessionState.loggedOut, .loggedOut)
        XCTAssertEqual(AssociateSessionState.authenticating, .authenticating)
        XCTAssertEqual(AssociateSessionState.active(profile), .active(profile))
        XCTAssertEqual(
            AssociateSessionState.draining(profile, drainDeadlineMonotonicMs: 500),
            .draining(profile, drainDeadlineMonotonicMs: 500)
        )
        XCTAssertEqual(AssociateSessionState.loggingOut, .loggingOut)
        XCTAssertEqual(AssociateSessionState.laneClosed(reason: "breaker"), .laneClosed(reason: "breaker"))

        XCTAssertNil(CustomerSessionState.unmounted.sessionId)
        XCTAssertEqual(CustomerSessionState.booting(sessionId: "s1").sessionId, "s1")
        XCTAssertEqual(CustomerSessionState.ready(sessionId: "s2").sessionId, "s2")
        XCTAssertEqual(CustomerSessionState.active(sessionId: "s3", startedMonotonicMs: 100).sessionId, "s3")
        XCTAssertEqual(CustomerSessionState.tearingDown(sessionId: "s4").sessionId, "s4")
    }

    func testOAuthTokensCodableRedactionAcrossAllStringAndDumpPathsAndExpiry() throws {
        let tokens = OAuthTokens(
            accessToken: "secret-access-token-xyz",
            refreshToken: "secret-refresh-token-uvw",
            idToken: "secret-id-token-rst",
            expiresAtMonotonicMs: 100_000,
            scope: "openid pos.checkout"
        )

        // Codable preserves actual values
        let encoded = try JSONEncoder().encode(tokens)
        let decoded = try JSONDecoder().decode(OAuthTokens.self, from: encoded)
        XCTAssertEqual(decoded, tokens)

        // All string/debug/reflection/dump representations MUST redact all tokens with [REDACTED]
        var dumped = ""
        dump(tokens, to: &dumped)
        let surfaces = [
            tokens.description,
            tokens.debugDescription,
            "\(tokens)",
            String(describing: tokens),
            String(reflecting: tokens),
            dumped,
        ]
        for surface in surfaces {
            XCTAssertFalse(surface.contains("secret-access-token-xyz"), "accessToken leaked in: \(surface)")
            XCTAssertFalse(surface.contains("secret-refresh-token-uvw"), "refreshToken leaked in: \(surface)")
            XCTAssertFalse(surface.contains("secret-id-token-rst"), "idToken leaked in: \(surface)")
            XCTAssertTrue(surface.contains("[REDACTED]"), "Expected [REDACTED] marker in: \(surface)")
        }

        // Expiry boundary & overflow safety
        XCTAssertFalse(tokens.isExpiredOrNearExpiry(nowMonotonicMs: 69_999, proactiveRefreshBufferSec: 30))
        XCTAssertTrue(tokens.isExpiredOrNearExpiry(nowMonotonicMs: 70_000, proactiveRefreshBufferSec: 30))
        XCTAssertTrue(tokens.isExpiredOrNearExpiry(nowMonotonicMs: 100_000, proactiveRefreshBufferSec: 0))
        XCTAssertTrue(tokens.isExpiredOrNearExpiry(nowMonotonicMs: Int64.max, proactiveRefreshBufferSec: 30))
        XCTAssertTrue(tokens.isExpiredOrNearExpiry(nowMonotonicMs: 10, proactiveRefreshBufferSec: Int64.max))
    }

    func testCrashRecordCodableAndEquatable() throws {
        let record = CrashRecord(monotonicMs: 12_345, bootSessionId: "boot-uuid-1", reason: "js_fatal")
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(CrashRecord.self, from: data)
        XCTAssertEqual(decoded, record)
    }

    func testHTTPRequestAndResponseCaseInsensitiveHeadersAndOneShotFlag() {
        let url = URL(string: "https://api.internal.example.com/v1/cart")!
        var request = HTTPRequest(
            url: url,
            method: "POST",
            headers: ["authorization": "Bearer stale", "AUTHORIZATION": "Bearer dup", "Content-Type": "application/json"],
            body: Data("{}".utf8),
            isOneShotBody: true
        )
        XCTAssertTrue(request.isOneShotBody)
        XCTAssertNotNil(request.headerValue(forName: "Authorization"))

        request.setHeader("Bearer fresh", forName: "Authorization")
        XCTAssertEqual(request.headerValue(forName: "authorization"), "Bearer fresh")
        XCTAssertEqual(request.headers.keys.filter { $0.lowercased() == "authorization" }.count, 1)

        request.removeHeader(forName: "AUTHORIZATION")
        XCTAssertNil(request.headerValue(forName: "Authorization"))

        let response = HTTPResponse(
            statusCode: 200,
            headers: ["cache-control": "public, max-age=3600"],
            body: Data("ok".utf8),
            finalURL: url
        )
        let updated = response.settingHeader("no-store", forName: "Cache-Control")
        XCTAssertEqual(updated.headerValue(forName: "cache-control"), "no-store")
        XCTAssertEqual(updated.headers.keys.filter { $0.lowercased() == "cache-control" }.count, 1)

        let stripped = updated.removingHeader(forName: "CACHE-CONTROL")
        XCTAssertNil(stripped.headerValue(forName: "Cache-Control"))
    }

    func testAnyKioskCancellableInvokesHandlerExactlyOnceAcrossCancelCloseAndConcurrency() {
        let count = LockedBox(0)
        let cancellable = AnyKioskCancellable {
            count.withLock { $0 += 1 }
        }

        DispatchQueue.concurrentPerform(iterations: 32) { index in
            if index.isMultiple(of: 2) {
                cancellable.cancel()
            } else {
                cancellable.close()
            }
        }

        cancellable.cancel()
        cancellable.close()
        XCTAssertEqual(count.read(), 1)
    }

    func testKioskMetricValueEquatableAndInt64Helper() {
        XCTAssertEqual(KioskMetricValue.string("a"), .string("a"))
        XCTAssertEqual(KioskMetricValue.int(5), .int(5))
        XCTAssertEqual(KioskMetricValue.int64(300_000), .int(300_000))
        XCTAssertEqual(KioskMetricValue.double(2.5), .double(2.5))
        XCTAssertEqual(KioskMetricValue.bool(true), .bool(true))
    }

    func testAll20CanonicalKioskMetricNameConstantsExistAreUniqueAndSurviveRedaction() {
        let expected: Set<String> = [
            "kiosk.session.activated",
            "kiosk.session.ended",
            "kiosk.session.recovery_ms",
            "kiosk.session.idle_timeout",
            "kiosk.session.hold_watchdog_expired",
            "kiosk.associate.login_succeeded",
            "kiosk.associate.login_failed",
            "kiosk.associate.logout",
            "kiosk.timeclock.poll",
            "kiosk.timeclock.drain_started",
            "kiosk.timeclock.drain_expired",
            "kiosk.timeclock.offline_logout",
            "kiosk.auth.token_refresh",
            "kiosk.auth.token_revoke",
            "kiosk.network.host_blocked",
            "kiosk.network.redirect_auth_stripped",
            "kiosk.crash.recorded",
            "kiosk.crash.circuit_breaker_tripped",
            "kiosk.crash.circuit_breaker_cleared",
            "kiosk.crash.circuit_breaker_manual_reset",
        ]

        let actual = KioskMetricName.allCases.map(\.rawValue)
        XCTAssertEqual(actual.count, 20)
        XCTAssertEqual(Set(actual), expected)

        for name in actual {
            XCTAssertEqual(
                KioskRedactor.redact(name),
                name,
                "Canonical metric name '\(name)' must survive redaction unchanged"
            )
        }
    }

    func testAllSevenErrorEnumsHaveNonEmptyDescriptions() {
        let errors: [any LocalizedError] = [
            KioskConfigError.emptyAllowedInternalDomains,
            KioskConfigError.overlappingDomains(["api.example.com"]),
            KioskAuthError.invalidGrant,
            KioskAuthError.staleAuthGeneration,
            KioskAuthError.disallowedNavigation(host: "evil.example.com"),
            KioskTimeclockError.offlineThresholdExceeded(elapsedMs: 900_000, thresholdMs: 900_000),
            KioskNetworkError.blockedHost(host: "evil.example.com"),
            KioskNetworkError.sessionCancelled(sessionId: "sess-1"),
            KioskLifecycleError.laneClosed(reason: "3 crashes in 30s"),
            KioskStorageError.keychainOperationFailed(status: -25300, operation: "load"),
            KioskVerificationError.isolationViolation(summary: "residual cookie"),
        ]

        for error in errors {
            let desc = error.errorDescription
            XCTAssertNotNil(desc)
            XCTAssertFalse((desc ?? "").isEmpty)
        }
    }
}
