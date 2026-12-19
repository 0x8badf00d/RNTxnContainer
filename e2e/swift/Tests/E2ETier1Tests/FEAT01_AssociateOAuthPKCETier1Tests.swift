import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskAuth
import E2ETestSupport

final class FEAT01_AssociateOAuthPKCETier1Tests: XCTestCase {

    func test_T1_FEAT01_01_PKCEGeneratorProducesValidRFC7636S256ChallengeAndState() {
        let first = PKCEGenerator.generate()
        let second = PKCEGenerator.generate()

        XCTAssertEqual(first.codeChallengeMethod, "S256")
        XCTAssertGreaterThanOrEqual(first.codeVerifier.count, 43)
        XCTAssertLessThanOrEqual(first.codeVerifier.count, 128)
        XCTAssertEqual(
            first.codeChallenge,
            SHA256Hasher.base64URLEncodedHash(of: first.codeVerifier)
        )

        let forbiddenChars = CharacterSet(charactersIn: "+/=")
        XCTAssertNil(first.codeVerifier.rangeOfCharacter(from: forbiddenChars))
        XCTAssertNil(first.codeChallenge.rangeOfCharacter(from: forbiddenChars))
        XCTAssertFalse(first.state.isEmpty)

        XCTAssertNotEqual(first.codeVerifier, second.codeVerifier)
        XCTAssertNotEqual(first.state, second.state)
    }

    func test_T1_FEAT01_02_AuthorizeURLBuilderEnforcesPromptLoginAllowlistAndCallbackParsing() throws {
        let config = E2EConfigFactory.makeConfig()
        let pkce = PKCEGenerator.generate()

        let authorizeURL = OAuthAuthorizationURLBuilder.buildAuthorizeURL(
            config: config.pfed,
            pkce: pkce
        )
        let components = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let value = item.value else { return nil }
                return (item.name, value)
            }
        )

        XCTAssertEqual(query["prompt"], "login")
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["client_id"], config.pfed.clientId)
        XCTAssertEqual(query["redirect_uri"], config.pfed.redirectUri.absoluteString)
        XCTAssertEqual(query["code_challenge"], pkce.codeChallenge)
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["state"], pkce.state)

        XCTAssertTrue(
            OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
                config.pfed.authorizationEndpoint,
                config: config.pfed
            )
        )

        let callbackURL = try XCTUnwrap(
            URL(string: "kiosk-pos-ios://oauth/callback?code=abc&state=\(pkce.state)")
        )
        XCTAssertTrue(
            OAuthAuthorizationURLBuilder.isAllowedNavigationURL(callbackURL, config: config.pfed)
        )

        let code = try OAuthAuthorizationURLBuilder.parseCallback(
            url: callbackURL,
            expectedState: pkce.state,
            config: config.pfed
        )
        XCTAssertEqual(code, "abc")
    }

    func test_T1_FEAT01_03_JWTClaimsParserExtractsAssociateProfileFromIDToken() throws {
        let expected = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-jwt-01",
            displayName: "Taylor Morgan",
            roles: ["CASHIER", "SUPERVISOR"],
            permissions: ["POS_CHECKOUT", "VOID_TXN"],
            storeId: "STORE-777"
        )
        let idToken = E2EConfigFactory.makeAssociateIDToken(profile: expected)
        let accessToken = E2EConfigFactory.makeAccessTokenJWT(
            subject: expected.associateId,
            storeId: expected.storeId
        )

        let parsed = try JWTClaimsParser.parseAssociateProfile(
            idToken: idToken,
            accessToken: accessToken,
            defaultStoreId: "STORE-FALLBACK"
        )

        XCTAssertEqual(parsed, expected)
    }

    func test_T1_FEAT01_04_AssociateAuthControllerCompletesLoginPersistsKeychainAndBindsAirship() async throws {
        let clock = FakeMonotonicClock(initialMonotonicMs: 2_000_000)
        let tokenStore = InMemoryTokenStore()
        let transport = ScriptedHTTPTransport()
        let presenter = FakeOAuthWebViewPresenter()
        let airship = FakeAirshipBridge()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        let expectedProfile = E2EConfigFactory.makeAssociateProfile(
            associateId: "assoc-login-01",
            displayName: "Jordan Lee",
            storeId: config.device.storeId
        )
        let idToken = E2EConfigFactory.makeAssociateIDToken(profile: expectedProfile)
        let accessToken = E2EConfigFactory.makeAccessTokenJWT(subject: expectedProfile.associateId)
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: accessToken,
            refreshToken: "e2e-refresh-token-login",
            idToken: idToken,
            expiresInSec: 300
        )

        presenter.scriptSuccess(authorizationCode: "e2e-auth-code-001")
        transport.enqueueResponse(
            forPathContaining: "/as/token.oauth2",
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: tokenPayload
        )

        let controller = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )

        let profile = try await controller.beginInteractiveLogin()

        XCTAssertEqual(profile, expectedProfile)
        XCTAssertEqual(presenter.invocationCount, 1)
        XCTAssertEqual(presenter.invocations.first?.redirectScheme, "kiosk-pos-ios")

        let tokenRequests = transport.requests(withPathContaining: "/as/token.oauth2")
        XCTAssertEqual(tokenRequests.count, 1)
        XCTAssertEqual(tokenRequests[0].method.uppercased(), "POST")
        let bodyString = String(data: tokenRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(bodyString.contains("grant_type=authorization_code"))
        XCTAssertTrue(bodyString.contains("code_verifier="))

        let savedTokens = try XCTUnwrap(tokenStore.currentTokens)
        XCTAssertEqual(savedTokens.accessToken, accessToken)
        XCTAssertEqual(savedTokens.refreshToken, "e2e-refresh-token-login")
        XCTAssertEqual(savedTokens.expiresAtMonotonicMs, clock.nowMonotonicMs + 300_000)
        XCTAssertEqual(airship.currentAssociateId, expectedProfile.associateId)
        XCTAssertTrue(telemetry.isPIIFree)
    }
}
