import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KioskCore
@testable import KioskAuth

/// Tier-5 White-Box Adversarial Regression & Coverage Tests for `KioskAuth`.
final class Tier5AdversarialAuthTests: XCTestCase {

    // MARK: - BUG-1: OAuthTokenResponseParser `expires_in` Boundary & Type-Confusion Protection

    func testExpiresInOutOfRangePositiveDoubleClampsToInt64MaxWithoutCrashing() throws {
        let json = Data(#"{"access_token":"tok-huge","expires_in":1e20}"#.utf8)
        let tokens = try OAuthTokenResponseParser.parse(data: json, nowMonotonicMs: 100_000)

        XCTAssertEqual(tokens.accessToken, "tok-huge")
        XCTAssertEqual(tokens.expiresAtMonotonicMs, Int64.max)
    }

    func testExpiresInOutOfRangeNegativeDoubleClampsToZeroWithoutCrashing() throws {
        let json = Data(#"{"access_token":"tok-neg","expires_in":-1e20}"#.utf8)
        let tokens = try OAuthTokenResponseParser.parse(data: json, nowMonotonicMs: 100_000)

        XCTAssertEqual(tokens.accessToken, "tok-neg")
        XCTAssertEqual(tokens.expiresAtMonotonicMs, 100_000)
    }

    func testExpiresInBooleanTrueAndFalseFallBackToDefaultInsteadOfBridgingToOneOrZero() throws {
        let trueJson = Data(#"{"access_token":"tok-bool-true","expires_in":true}"#.utf8)
        let falseJson = Data(#"{"access_token":"tok-bool-false","expires_in":false}"#.utf8)

        let nowMs: Int64 = 50_000
        let defaultSec: Int64 = 300

        let trueTokens = try OAuthTokenResponseParser.parse(
            data: trueJson,
            nowMonotonicMs: nowMs
        )
        let falseTokens = try OAuthTokenResponseParser.parse(
            data: falseJson,
            nowMonotonicMs: nowMs
        )

        XCTAssertEqual(trueTokens.expiresAtMonotonicMs, nowMs + defaultSec * 1_000)
        XCTAssertEqual(falseTokens.expiresAtMonotonicMs, nowMs + defaultSec * 1_000)
    }

    func testExpiresInIntegerZeroAndOneStillParseAsValidNumericValues() throws {
        let zeroJson = Data(#"{"access_token":"tok-zero","expires_in":0}"#.utf8)
        let oneJson = Data(#"{"access_token":"tok-one","expires_in":1}"#.utf8)

        let nowMs: Int64 = 50_000
        let zeroTokens = try OAuthTokenResponseParser.parse(data: zeroJson, nowMonotonicMs: nowMs)
        let oneTokens = try OAuthTokenResponseParser.parse(data: oneJson, nowMonotonicMs: nowMs)

        XCTAssertEqual(zeroTokens.expiresAtMonotonicMs, nowMs)
        XCTAssertEqual(oneTokens.expiresAtMonotonicMs, nowMs + 1_000)
    }

    func testExpiresInNegativeIntAndNegativeStringClampToZero() throws {
        let negIntJson = Data(#"{"access_token":"tok-neg-int","expires_in":-42}"#.utf8)
        let negStrJson = Data(#"{"access_token":"tok-neg-str","expires_in":"-42"}"#.utf8)

        let nowMs: Int64 = 25_000
        let intTokens = try OAuthTokenResponseParser.parse(data: negIntJson, nowMonotonicMs: nowMs)
        let strTokens = try OAuthTokenResponseParser.parse(data: negStrJson, nowMonotonicMs: nowMs)

        XCTAssertEqual(intTokens.expiresAtMonotonicMs, nowMs)
        XCTAssertEqual(strTokens.expiresAtMonotonicMs, nowMs)
    }

    func testExpiresInInt64MaxOverflowsSafelyToInt64Max() throws {
        let maxJson = Data("{\"access_token\":\"tok-max\",\"expires_in\":\(Int64.max)}".utf8)
        let tokens = try OAuthTokenResponseParser.parse(data: maxJson, nowMonotonicMs: 100_000)
        XCTAssertEqual(tokens.expiresAtMonotonicMs, Int64.max)
    }

    // MARK: - BUG-2: AssociateAuthController Actor Reentrancy Generation Fencing

    func testLogoutWhileLoginSuspendedInWebViewPreventsTokenAndProfileResurrection() async throws {
        let config = AuthTestFixtures.makeConfig(
            deviceBindEndpointUrl: URL(string: "https://api.internal.example.com/v1/device/bind")!
        )
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let webViewGate = AsyncGate()

        let transport = MockHTTPTransport { request in
            HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let presenter = MockWebViewPresenter { authorizeURL, _, _ in
            await webViewGate.arriveAndWait()
            let state = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "kiosk-pos-ios://oauth/callback?code=late-code&state=\(state)")!
        }

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        let loginTask = Task<AssociateProfile, Error> {
            try await controller.beginInteractiveLogin()
        }

        await webViewGate.waitUntilArrived()
        await controller.logoutAndRevoke(reason: "concurrent_logout_during_webview")
        await webViewGate.release()

        do {
            _ = try await loginTask.value
            XCTFail("Expected staleAuthGeneration when logoutAndRevoke ran during webViewPresenter.authenticate")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .staleAuthGeneration)
        }

        let currentProfile = await controller.currentAssociateProfile()
        XCTAssertNil(currentProfile)
        XCTAssertNil(try store.loadTokens())
        // Token exchange must never have been attempted after logout superseded login.
        let tokenExchangeRequests = transport.requests.filter {
            $0.url == config.pfed.tokenEndpoint
        }
        XCTAssertTrue(tokenExchangeRequests.isEmpty)
    }

    func testLogoutWhileLoginSuspendedInTokenExchangeRevokesSupersededRefreshTokenAndPreventsBind() async throws {
        let bindURL = URL(string: "https://api.internal.example.com/v1/device/bind")!
        let config = AuthTestFixtures.makeConfig(deviceBindEndpointUrl: bindURL)
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let exchangeGate = AsyncGate()
        let revokedTokens = LockedBox<[String]>([])

        let idToken = AuthTestFixtures.makeJWT(payload: [
            "sub": "assoc-resurrect",
            "name": "Ada Lovelace",
            "roles": ["cashier"],
            "permissions": ["pos.checkout"],
            "store_id": "S100"
        ])
        let tokenBody = try JSONSerialization.data(withJSONObject: [
            "access_token": "minted-access-token",
            "refresh_token": "minted-refresh-token",
            "id_token": idToken,
            "expires_in": 300
        ])

        let transport = MockHTTPTransport { request in
            if request.url == config.pfed.tokenEndpoint {
                await exchangeGate.arriveAndWait()
                return HTTPResponse(statusCode: 200, headers: [:], body: tokenBody, finalURL: request.url)
            }
            if request.url == config.pfed.revocationEndpoint {
                let bodyStr = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                revokedTokens.withLock { $0.append(bodyStr) }
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }

        let presenter = MockWebViewPresenter { authorizeURL, _, _ in
            let state = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-123&state=\(state)")!
        }

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        let loginTask = Task<AssociateProfile, Error> {
            try await controller.beginInteractiveLogin()
        }

        await exchangeGate.waitUntilArrived()
        await controller.logoutAndRevoke(reason: "concurrent_logout_during_exchange")
        await exchangeGate.release()

        do {
            _ = try await loginTask.value
            XCTFail("Expected staleAuthGeneration when logoutAndRevoke ran during token exchange")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .staleAuthGeneration)
        }

        let currentProfile = await controller.currentAssociateProfile()
        XCTAssertNil(currentProfile)
        XCTAssertNil(try store.loadTokens())
        XCTAssertTrue(airship.identifiedIds.isEmpty)

        // The newly minted refresh token must have been revoked so it is not orphaned server-side.
        XCTAssertTrue(
            revokedTokens.read().contains(where: { $0.contains("minted-refresh-token") }),
            "Superseded refresh token must be revoked when logout races with token exchange"
        )

        // No device "bind" request may be sent after logout.
        let bindPayloads = transport.requests
            .filter { $0.url == bindURL }
            .compactMap { $0.body.flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertFalse(
            bindPayloads.contains(where: { $0.contains("\"bind\"") }),
            "Superseded login must never send device bind request"
        )
    }

    func testBootTokenSweepWhileLoginSuspendedFencesLoginWithStaleAuthGeneration() async throws {
        let config = AuthTestFixtures.makeConfig()
        let store = InMemorySecureTokenStore()
        let clock = FakeMonotonicClock()
        let airship = MockAirshipBridge()
        let webViewGate = AsyncGate()

        let transport = MockHTTPTransport { request in
            HTTPResponse(statusCode: 200, headers: [:], body: Data(), finalURL: request.url)
        }
        let presenter = MockWebViewPresenter { authorizeURL, _, _ in
            await webViewGate.arriveAndWait()
            let state = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "kiosk-pos-ios://oauth/callback?code=code-1&state=\(state)")!
        }

        let controller = AssociateAuthController(
            config: config,
            tokenStore: store,
            transport: transport,
            webViewPresenter: presenter,
            airship: airship,
            clock: clock
        )

        let loginTask = Task<AssociateProfile, Error> {
            try await controller.beginInteractiveLogin()
        }

        await webViewGate.waitUntilArrived()
        await controller.performBootTokenSweep()
        await webViewGate.release()

        do {
            _ = try await loginTask.value
            XCTFail("Expected staleAuthGeneration when performBootTokenSweep ran during login")
        } catch let error as KioskAuthError {
            XCTAssertEqual(error, .staleAuthGeneration)
        }

        let currentProfile = await controller.currentAssociateProfile()
        XCTAssertNil(currentProfile)
        XCTAssertNil(try store.loadTokens())
    }

    // MARK: - BUG-5: OAuthAuthorizationURLBuilder Callback Userinfo & Port Hardening

    func testCallbackURLRejectsEmbeddedUserinfoAndUnexpectedPort() throws {
        let config = AuthTestFixtures.makeConfig().pfed

        let userPassURL = try XCTUnwrap(URL(string: "kiosk-pos-ios://evil:pass@oauth/callback?code=c1&state=s1"))
        let userOnlyURL = try XCTUnwrap(URL(string: "kiosk-pos-ios://evil@oauth/callback?code=c1&state=s1"))
        let encodedUserURL = try XCTUnwrap(URL(string: "kiosk-pos-ios://evil%3Apass@oauth/callback?code=c1&state=s1"))
        let unexpectedPortURL = try XCTUnwrap(URL(string: "kiosk-pos-ios://oauth:9999/callback?code=c1&state=s1"))
        let validURL = try XCTUnwrap(URL(string: "kiosk-pos-ios://oauth/callback?code=c1&state=s1"))

        XCTAssertFalse(OAuthAuthorizationURLBuilder.isCallbackURL(userPassURL, config: config))
        XCTAssertFalse(OAuthAuthorizationURLBuilder.isCallbackURL(userOnlyURL, config: config))
        XCTAssertFalse(OAuthAuthorizationURLBuilder.isCallbackURL(encodedUserURL, config: config))
        XCTAssertFalse(OAuthAuthorizationURLBuilder.isCallbackURL(unexpectedPortURL, config: config))
        XCTAssertTrue(OAuthAuthorizationURLBuilder.isCallbackURL(validURL, config: config))

        for badURL in [userPassURL, userOnlyURL, encodedUserURL, unexpectedPortURL] {
            XCTAssertThrowsError(
                try OAuthAuthorizationURLBuilder.parseCallback(url: badURL, expectedState: "s1", config: config)
            ) { error in
                XCTAssertEqual(error as? KioskAuthError, .invalidCallbackURI)
            }
        }

        let code = try OAuthAuthorizationURLBuilder.parseCallback(
            url: validURL,
            expectedState: "s1",
            config: config
        )
        XCTAssertEqual(code, "c1")
    }

    // MARK: - SHA256Hasher FIPS 180-4 Padding Boundaries (55, 56, 63, 64, 119, 120, 128 bytes)

    func testSHA256PureSwiftHashMatchesFIPS180_4AcrossAllBlockPaddingBoundaries() {
        let vectors: [(Int, String)] = [
            (55, "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
            (56, "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"),
            (63, "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34"),
            (64, "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
            (119, "31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb"),
            (120, "2f3d335432c70b580af0e8e1b3674a7c020d683aa5f73aaaedfdc55af904c21c"),
            (128, "6836cf13bac400e9105071cd6af47084dfacad4e5e302c94bfed24e013afb73e"),
        ]

        for (length, expectedHex) in vectors {
            let input = Data(repeating: 0x61, count: length)
            let pureDigest = SHA256Hasher.pureSwiftHash(input)
            let actualHex = pureDigest.map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(
                actualHex,
                expectedHex,
                "SHA256Hasher.pureSwiftHash mismatch at boundary length \(length)"
            )
            XCTAssertEqual(SHA256Hasher.hash(input), pureDigest)
        }
    }
}
