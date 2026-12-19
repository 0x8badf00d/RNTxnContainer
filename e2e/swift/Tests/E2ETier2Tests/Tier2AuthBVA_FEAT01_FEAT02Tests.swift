import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import KioskTimeclock
import KioskNetworking
import KioskLifecycle
import E2ETestSupport

final class Tier2AuthBVA_FEAT01_FEAT02Tests: XCTestCase {

    // MARK: - FEAT-01: OAuth2 PKCE, Navigation Allowlist, JWT Claims BVA

    func test_T2_FEAT01_01_OAuthCallbackRejectsCSRFStateMismatchAndMissingCode() throws {
        let config = E2EConfigFactory.makeConfig()
        let expectedState = "csrf-state-expected-001"

        // Mismatched state must throw
        let wrongStateURL = URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-1&state=csrf-state-tampered")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: wrongStateURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback with mismatched CSRF state must be rejected"
        )

        // Missing state parameter must throw
        let missingStateURL = URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-1")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: missingStateURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback missing CSRF state must be rejected"
        )

        // Missing code parameter must throw
        let missingCodeURL = URL(string: "kiosk-pos-ios://oauth/callback?state=\(expectedState)")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: missingCodeURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback missing authorization code must be rejected"
        )

        // Empty code parameter must throw
        let emptyCodeURL = URL(string: "kiosk-pos-ios://oauth/callback?code=&state=\(expectedState)")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: emptyCodeURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback with empty authorization code must be rejected"
        )

        // OAuth error parameter must throw
        let errorCallbackURL = URL(string: "kiosk-pos-ios://oauth/callback?error=access_denied&state=\(expectedState)")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: errorCallbackURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback containing OAuth error must be rejected"
        )

        // Wrong redirect scheme must throw
        let wrongSchemeURL = URL(string: "evil-scheme://oauth/callback?code=auth-code-1&state=\(expectedState)")!
        XCTAssertThrowsError(
            try OAuthAuthorizationURLBuilder.parseCallback(
                url: wrongSchemeURL,
                expectedState: expectedState,
                config: config.pfed
            ),
            "Callback with non-matching redirect scheme must be rejected"
        )

        // Exact matching scheme, state, and non-empty code succeeds
        let validURL = URL(string: "kiosk-pos-ios://oauth/callback?code=valid-code-123&state=\(expectedState)")!
        let parsedCode = try OAuthAuthorizationURLBuilder.parseCallback(
            url: validURL,
            expectedState: expectedState,
            config: config.pfed
        )
        XCTAssertEqual(parsedCode, "valid-code-123")
    }

    func test_T2_FEAT01_02_NavigationAllowlistBlocksLookalikeHostsAndHTTPDowngrade() {
        let pfed = E2EConfigFactory.makePFedConfig(
            additionalAllowedAuthHosts: ["mfa.kiosk.example.com"]
        )

        // Exact allowed issuer host, additional auth host, and custom redirect scheme pass
        XCTAssertTrue(
            OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
                URL(string: "https://auth.kiosk.example.com/as/authorization.oauth2")!,
                config: pfed
            )
        )
        XCTAssertTrue(
            OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
                URL(string: "https://mfa.kiosk.example.com/challenge")!,
                config: pfed
            )
        )
        XCTAssertTrue(
            OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
                URL(string: "kiosk-pos-ios://oauth/callback?code=abc&state=xyz")!,
                config: pfed
            )
        )

        // HTTP downgrade, subdomain spoof, suffix spoof, prefix spoof, and userinfo spoof must be blocked
        let blockedURLs: [URL] = [
            URL(string: "http://auth.kiosk.example.com/as/authorization.oauth2")!,
            URL(string: "https://evil.auth.kiosk.example.com/login")!,
            URL(string: "https://auth.kiosk.example.com.attacker.test/login")!,
            URL(string: "https://notauth.kiosk.example.com/login")!,
            URL(string: "https://auth.kiosk.example.com@attacker.test/login")!,
            URL(string: "javascript:alert(1)")!,
            URL(string: "file:///etc/passwd")!,
        ]

        for url in blockedURLs {
            XCTAssertFalse(
                OAuthAuthorizationURLBuilder.isAllowedNavigationURL(url, config: pfed),
                "Navigation allowlist must block disallowed URL: \(url.absoluteString)"
            )
        }
    }

    func test_T2_FEAT01_03_JWTClaimsParserRejectsMalformedTokensAndHandlesMissingStoreIdFallback() throws {
        let malformedTokens = [
            "",
            "not-a-jwt",
            "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJhc3NvYy0xIn0",
            "a.b.c.d",
            "eyJhbGciOiJSUzI1NiJ9.!!!invalid_b64!!!.sig",
            "eyJhbGciOiJSUzI1NiJ9.bm90LWpzb24.sig",
            "eyJhbGciOiJSUzI1NiJ9.WzEsMiwzXQ.sig",
        ]

        for bad in malformedTokens {
            XCTAssertThrowsError(
                try JWTClaimsParser.parseAssociateProfile(
                    idToken: bad,
                    accessToken: bad,
                    defaultStoreId: "STORE-FALLBACK"
                ),
                "Malformed JWT must be rejected: \(bad)"
            )
        }

        // Missing or blank `sub` must be rejected
        let missingSub = E2EConfigFactory.makeJWT(payload: [
            "name": "No Subject",
            "roles": ["CASHIER"],
            "permissions": ["pos.checkout"],
            "store_id": "STORE-0042",
        ])
        XCTAssertThrowsError(
            try JWTClaimsParser.parseAssociateProfile(
                idToken: missingSub,
                accessToken: missingSub,
                defaultStoreId: "STORE-FALLBACK"
            )
        )

        let blankSub = E2EConfigFactory.makeJWT(payload: [
            "sub": "   ",
            "name": "Blank Subject",
        ])
        XCTAssertThrowsError(
            try JWTClaimsParser.parseAssociateProfile(
                idToken: blankSub,
                accessToken: blankSub,
                defaultStoreId: "STORE-FALLBACK"
            )
        )

        // Missing `store_id` claim falls back cleanly to defaultStoreId
        let noStoreToken = E2EConfigFactory.makeJWT(payload: [
            "sub": "assoc-777",
            "name": "Fallback Store Associate",
            "roles": ["CASHIER"],
            "permissions": ["pos.checkout"],
        ])
        let profile = try JWTClaimsParser.parseAssociateProfile(
            idToken: noStoreToken,
            accessToken: noStoreToken,
            defaultStoreId: "STORE-FALLBACK-99"
        )
        XCTAssertEqual(profile.associateId, "assoc-777")
        XCTAssertEqual(profile.displayName, "Fallback Store Associate")
        XCTAssertEqual(profile.storeId, "STORE-FALLBACK-99")
    }

    func test_T2_FEAT01_04_PKCEVerifierMeetsRFC7636LengthBoundsAndUniqueness() {
        let allowedCharset = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var seenVerifiers: Set<String> = []
        var seenStates: Set<String> = []

        for _ in 0..<64 {
            let challenge = PKCEGenerator.generate()
            // RFC 7636 §4.1: 43 <= code_verifier.count <= 128
            XCTAssertGreaterThanOrEqual(challenge.codeVerifier.count, 43)
            XCTAssertLessThanOrEqual(challenge.codeVerifier.count, 128)
            XCTAssertTrue(
                challenge.codeVerifier.unicodeScalars.allSatisfy { allowedCharset.contains($0) },
                "PKCE verifier must contain only RFC 7636 unreserved characters"
            )
            XCTAssertEqual(challenge.codeChallengeMethod, "S256")
            XCTAssertEqual(
                challenge.codeChallenge,
                SHA256Hasher.base64URLEncodedHash(of: challenge.codeVerifier),
                "S256 codeChallenge must match SHA-256 base64url(codeVerifier)"
            )
            XCTAssertFalse(challenge.codeChallenge.contains("="), "Base64URL challenge must not contain '=' padding")
            XCTAssertFalse(challenge.state.isEmpty)

            seenVerifiers.insert(challenge.codeVerifier)
            seenStates.insert(challenge.state)
        }

        XCTAssertEqual(seenVerifiers.count, 64, "All 64 generated PKCE verifiers must be unique")
        XCTAssertEqual(seenStates.count, 64, "All 64 generated CSRF states must be unique")
    }

    // MARK: - FEAT-02: Revocation Queue, Offline Retry, invalid_grant, Logout Races

    func test_T2_FEAT02_01_PendingRevocationQueueStrictlyEnforcesSingleSlotOverwrite() async {
        let store = InMemoryTokenStore()
        let queue = PendingRevocationQueue(tokenStore: store)
        let config = E2EConfigFactory.makeConfig()
        let transport = ScriptedHTTPTransport()

        // Enqueue 3 sequential tokens: strictly max-1 slot keeps ONLY the latest
        queue.enqueue("rt-old-1")
        queue.enqueue("rt-old-2")
        queue.enqueue("rt-latest-3")

        XCTAssertEqual(store.loadPendingRevocationToken(), "rt-latest-3")

        transport.enqueueResponse(forPathContaining: "revoke_token", statusCode: 200)
        let flushed = await queue.flushIfPresent(config: config.pfed, transport: transport)

        XCTAssertTrue(flushed)
        XCTAssertNil(store.loadPendingRevocationToken())
        let revokeRequests = transport.requests(withPathContaining: "revoke_token")
        XCTAssertEqual(revokeRequests.count, 1)
        let bodyText = String(data: revokeRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(bodyText.contains("rt-latest-3"), "Flush must revoke only the latest single-slot token")
        XCTAssertFalse(bodyText.contains("rt-old-1"))
        XCTAssertFalse(bodyText.contains("rt-old-2"))
    }

    func test_T2_FEAT02_02_OfflineRevocationFailureRetainsPendingSlotUntilReconnect() async {
        let store = InMemoryTokenStore()
        let queue = PendingRevocationQueue(tokenStore: store)
        let config = E2EConfigFactory.makeConfig()
        let transport = ScriptedHTTPTransport()

        queue.enqueue("rt-offline-pending")

        // First flush fails due to network unavailability -> slot MUST be retained
        transport.enqueueError(ScriptedHTTPTransport.ScriptedTransportError.networkUnavailable("offline"))
        let firstAttempt = await queue.flushIfPresent(config: config.pfed, transport: transport)
        XCTAssertFalse(firstAttempt)
        XCTAssertEqual(store.loadPendingRevocationToken(), "rt-offline-pending")

        // Second flush succeeds when online -> slot MUST be cleared
        transport.enqueueResponse(forPathContaining: "revoke_token", statusCode: 200)
        let secondAttempt = await queue.flushIfPresent(config: config.pfed, transport: transport)
        XCTAssertTrue(secondAttempt)
        XCTAssertNil(store.loadPendingRevocationToken())
    }

    func test_T2_FEAT02_03_InvalidGrantOnRefreshForcesLogoutAndWipesTokens() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                refreshToken: "rt-revoked-001",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 10_000 // inside 30s buffer
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()
        let telemetry = RecordingTelemetrySink()

        transport.registerRoute(pathContains: "token.oauth2") { req in
            ScriptedHTTPTransport.invalidGrantResponse(for: req)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock,
            telemetry: telemetry
        )

        do {
            _ = try await tokenManager.validAccessToken()
            XCTFail("Expected invalid_grant error to be thrown on refresh failure")
        } catch {
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected auth invalid_grant error, not transport mock error: \(error)"
            )
            XCTAssertFalse(String(describing: error).isEmpty)
        }

        XCTAssertNil(store.currentTokens, "Tokens must be wiped upon invalid_grant")
    }

    func test_T2_FEAT02_04_LogoutDuringInFlightRefreshPreventsTokenResurrection() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                refreshToken: "rt-before-logout",
                expiresAtMonotonicMs: clock.nowMonotonicMs + 5_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let config = E2EConfigFactory.makeConfig()

        // Delay the refresh response by 5_000ms on the virtual clock
        transport.enqueue(
            matching: { $0.url.path.contains("token.oauth2") },
            delay: .virtualClock(clock, milliseconds: 5_000)
        ) { req in
            let payload = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: "resurrected-access-token",
                refreshToken: "resurrected-refresh-token"
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: payload)
        }

        let tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: store,
            transport: transport,
            clock: clock
        )

        let refreshTask = Task {
            try await tokenManager.validAccessToken()
        }

        // Wait until refresh is in-flight on virtual clock
        let waited = await clock.waitForPendingWaiters(atLeast: 1)
        XCTAssertTrue(waited, "Refresh request should be suspended waiting on virtual clock")

        // Invalidate/logout while refresh is in-flight
        await tokenManager.invalidateSession()
        XCTAssertNil(store.currentTokens)

        // Complete the in-flight HTTP response
        await clock.advanceAndYield(byMs: 5_000)

        do {
            _ = try await refreshTask.value
            XCTFail("Stale refresh completing after logout must fail, not return resurrected token")
        } catch {
            XCTAssertFalse(
                error is ScriptedHTTPTransport.ScriptedTransportError,
                "Expected logged-out / generation-mismatch error, not transport mock error: \(error)"
            )
            XCTAssertFalse(String(describing: error).isEmpty)
        }

        XCTAssertNil(store.currentTokens, "Logout during in-flight refresh must never resurrect tokens in Keychain")
    }

    func test_T2_FEAT02_05_LogoutWithoutRefreshTokenSkipsRevokeCallAndWipesClean() async {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens(
                refreshToken: nil,
                expiresAtMonotonicMs: clock.nowMonotonicMs + 300_000
            )
        )
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let config = E2EConfigFactory.makeConfig()

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        await authController.logoutAndRevoke(reason: "manual_no_refresh_token")

        XCTAssertEqual(
            transport.requests(withPathContaining: "revoke_token").count,
            0,
            "Logout without a refresh token must skip /as/revoke_token.oauth2"
        )
        XCTAssertNil(store.currentTokens)
        XCTAssertNil(store.currentPendingRevocationToken)
        XCTAssertEqual(airship.resetAssociateCallCount, 1)
    }

    func test_T2_FEAT02_06_ManualLogoutDeferredWhileHoldActiveAndExecutesOnRelease() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 1_000_000)
        let store = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let runtimeHost = FakeCustomerRuntimeHost()
        let sanitizer = FakeOSSanitizer()
        let crashStore = InMemoryCrashRecordStore()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        presenter.scriptSuccess(authorizationCode: "code-hold-logout")
        let idToken = E2EConfigFactory.makeAssociateIDToken()
        transport.registerRoute(pathContains: "token.oauth2") { req in
            let data = E2EConfigFactory.makeTokenEndpointPayloadData(
                accessToken: E2EConfigFactory.makeAccessTokenJWT(),
                refreshToken: "rt-hold-logout",
                idToken: idToken
            )
            return ScriptedHTTPTransport.response(for: req, statusCode: 200, body: data)
        }
        transport.registerRoute(pathContains: "shift/status") { req in
            ScriptedHTTPTransport.jsonResponse(for: req, jsonString: #"{"status":"CLOCKED_IN"}"#)
        }
        transport.registerRoute(pathContains: "revoke_token") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200)
        }

        let authController = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )
        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: authController,
            telemetry: telemetry
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )

        try await lifecycle.startAssociateLogin()
        await lifecycle.notifyActivity()

        // Activate EMV hold
        await lifecycle.setHoldTeardown(true)
        // Request manual associate logout while hold is active -> must be deferred
        await lifecycle.requestAssociateLogout()
        await clock.advanceAndYield(byMs: 1_000)

        let stateWhileHeld = await lifecycle.associateState
        if case .loggedOut = stateWhileHeld {
            XCTFail("Manual associate logout must be deferred while EMV hold is active")
        }

        // Release hold -> deferred logout must now execute
        await lifecycle.setHoldTeardown(false)
        await clock.advanceAndYield(byMs: 100)

        let stateAfterRelease = await lifecycle.associateState
        XCTAssertEqual(stateAfterRelease, .loggedOut)
        XCTAssertNil(store.currentTokens)
    }
}
