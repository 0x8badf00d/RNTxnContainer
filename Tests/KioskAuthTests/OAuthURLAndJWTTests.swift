import Foundation
import XCTest
import KioskCore
import KioskAuth

final class OAuthURLAndJWTTests: XCTestCase {
    func testBuildAuthorizeURLContainsMandatoryParameters() {
        let config = AuthTestFixtures.makeConfig().pfed
        let pkce = PKCEGenerator.generate()
        let url = OAuthAuthorizationURLBuilder.buildAuthorizeURL(config: config, pkce: pkce)

        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let map = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })

        XCTAssertEqual(map["prompt"], "login")
        XCTAssertEqual(map["response_type"], "code")
        XCTAssertEqual(map["client_id"], config.clientId)
        XCTAssertEqual(map["redirect_uri"], config.redirectUri.absoluteString)
        XCTAssertEqual(map["scope"], "openid profile offline_access")
        XCTAssertEqual(map["code_challenge"], pkce.codeChallenge)
        XCTAssertEqual(map["code_challenge_method"], "S256")
        XCTAssertEqual(map["state"], pkce.state)
    }

    func testIsAllowedNavigationURLStrictAllowlist() {
        let config = AuthTestFixtures.makeConfig().pfed

        // Allowed URLs
        XCTAssertTrue(OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
            URL(string: "https://auth.kiosk.example.com/as/authorization.oauth2")!,
            config: config
        ))
        XCTAssertTrue(OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
            URL(string: "https://mfa.kiosk.example.com/verify")!,
            config: config
        ))
        XCTAssertTrue(OAuthAuthorizationURLBuilder.isAllowedNavigationURL(
            URL(string: "kiosk-pos-ios://oauth/callback?code=abc&state=xyz")!,
            config: config
        ))

        // Blocked URLs
        let blocked = [
            "http://auth.kiosk.example.com/as/authorization.oauth2",          // HTTP downgrade
            "https://evil.auth.kiosk.example.com/login",                      // Subdomain spoof
            "https://auth.kiosk.example.com.attacker.test/login",             // Suffix spoof
            "https://notauth.kiosk.example.com/login",                        // Prefix spoof
            "https://auth.kiosk.example.com@attacker.test/login",             // Userinfo spoof
            "javascript:alert(1)",                                            // JS scheme
            "file:///etc/passwd",                                             // File scheme
            "https://google.com/"                                             // Unallowlisted host
        ]

        for raw in blocked {
            let url = URL(string: raw)!
            XCTAssertFalse(
                OAuthAuthorizationURLBuilder.isAllowedNavigationURL(url, config: config),
                "Expected URL to be blocked: \(raw)"
            )
        }
    }

    func testParseCallbackSuccessAndErrors() throws {
        let config = AuthTestFixtures.makeConfig().pfed

        // Valid callback
        let code = try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-123&state=expected-state")!,
            expectedState: "expected-state",
            config: config
        )
        XCTAssertEqual(code, "auth-code-123")

        // Wrong scheme
        XCTAssertThrowsError(try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "https://evil.test/callback?code=123&state=expected-state")!,
            expectedState: "expected-state",
            config: config
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .invalidCallbackURI)
        }

        // OAuth provider error
        XCTAssertThrowsError(try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "kiosk-pos-ios://oauth/callback?error=access_denied&error_description=User+denied")!,
            expectedState: "expected-state",
            config: config
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .oauthProviderError(code: "access_denied"))
        }

        // State mismatch
        XCTAssertThrowsError(try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-123&state=wrong-state")!,
            expectedState: "expected-state",
            config: config
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .stateMismatch)
        }

        // Missing state
        XCTAssertThrowsError(try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "kiosk-pos-ios://oauth/callback?code=auth-code-123")!,
            expectedState: "expected-state",
            config: config
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .stateMismatch)
        }

        // Missing code
        XCTAssertThrowsError(try OAuthAuthorizationURLBuilder.parseCallback(
            url: URL(string: "kiosk-pos-ios://oauth/callback?state=expected-state")!,
            expectedState: "expected-state",
            config: config
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .missingAuthorizationCode)
        }
    }

    func testJWTClaimsParserValidOpaqueAndErrors() throws {
        let idToken = AuthTestFixtures.makeJWT(payload: [
            "sub": "assoc-1001",
            "name": "Jane Doe",
            "roles": ["cashier", "supervisor"],
            "permissions": ["pos.checkout", "pos.refund"],
            "store_id": "STORE-888"
        ])

        // Tolerates opaque accessToken when idToken is valid JWT
        let profile = try JWTClaimsParser.parseAssociateProfile(
            idToken: idToken,
            accessToken: "opaque-reference-token-not-a-jwt",
            defaultStoreId: "STORE-042"
        )
        XCTAssertEqual(profile.associateId, "assoc-1001")
        XCTAssertEqual(profile.displayName, "Jane Doe")
        XCTAssertEqual(profile.roles, ["cashier", "supervisor"])
        XCTAssertEqual(profile.permissions, ["pos.checkout", "pos.refund"])
        XCTAssertEqual(profile.storeId, "STORE-888")

        // Falls back to accessToken when idToken is nil, and uses defaultStoreId
        let accessJWT = AuthTestFixtures.makeJWT(payload: [
            "sub": "assoc-2002",
            "preferred_username": "jdoe"
        ])
        let fallbackProfile = try JWTClaimsParser.parseAssociateProfile(
            idToken: nil,
            accessToken: accessJWT,
            defaultStoreId: "STORE-042"
        )
        XCTAssertEqual(fallbackProfile.associateId, "assoc-2002")
        XCTAssertEqual(fallbackProfile.displayName, "jdoe")
        XCTAssertEqual(fallbackProfile.storeId, "STORE-042")

        // Rejects malformed JWTs
        let malformed = [
            "",
            "not-a-jwt",
            "header.payload",
            "a.b.c.d",
            "hdr.!!!invalid!!!.sig",
            "hdr.\(SHA256Hasher.base64URLEncode(Data("not json".utf8))).sig",
            "hdr.\(SHA256Hasher.base64URLEncode(Data("[1,2,3]".utf8))).sig"
        ]
        for bad in malformed {
            XCTAssertThrowsError(try JWTClaimsParser.parseAssociateProfile(
                idToken: bad,
                accessToken: "opaque",
                defaultStoreId: "STORE-042"
            )) { error in
                guard case KioskAuthError.invalidJWT = error else {
                    return XCTFail("Expected invalidJWT for '\(bad)', got \(error)")
                }
                // Never leaks raw token in error description
                if !bad.isEmpty {
                    XCTAssertFalse(error.localizedDescription.contains(bad))
                }
            }
        }

        // Rejects missing or whitespace-only sub
        let missingSub = AuthTestFixtures.makeJWT(payload: ["name": "No Sub"])
        XCTAssertThrowsError(try JWTClaimsParser.parseAssociateProfile(
            idToken: missingSub,
            accessToken: "opaque",
            defaultStoreId: "STORE-042"
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .missingRequiredClaim(claim: "sub"))
        }

        let whitespaceSub = AuthTestFixtures.makeJWT(payload: ["sub": "   "])
        XCTAssertThrowsError(try JWTClaimsParser.parseAssociateProfile(
            idToken: whitespaceSub,
            accessToken: "opaque",
            defaultStoreId: "STORE-042"
        )) { error in
            XCTAssertEqual(error as? KioskAuthError, .missingRequiredClaim(claim: "sub"))
        }
    }
}
