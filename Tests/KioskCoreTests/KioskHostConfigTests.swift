import Foundation
import XCTest
import KioskCore

final class KioskHostConfigTests: XCTestCase {
    // MARK: - Test Fixture Builder

    private func makeValidConfig(
        environment: KioskDeviceConfig.Environment = .prod,
        issuerUrl: URL? = nil,
        authorizationEndpoint: URL? = nil,
        tokenEndpoint: URL? = nil,
        revocationEndpoint: URL? = nil,
        clientId: String = "pos-kiosk-ios",
        redirectUri: URL = URL(string: "com.company.kiosk://oauth/callback")!,
        scopes: [String] = ["openid", "profile", "pos.checkout"],
        additionalAllowedAuthHosts: [String] = [],
        statusEndpointUrl: URL? = nil,
        deviceBindEndpointUrl: URL? = nil,
        pollIntervalMs: Int64 = 300_000,
        offlineLogoutThresholdMs: Int64 = 900_000,
        maxDrainDurationMs: Int64 = 300_000,
        debounceWindowMs: Int64 = 2_000,
        networkRetryDelayMs: Int64 = 5_000,
        allowedInternalDomains: Set<String> = ["api.internal.example.com"],
        allowedPublicAssetDomains: Set<String> = ["cdn.assets.example.com"],
        proactiveRefreshBufferSec: Int64 = 30,
        maxRetryBodyBytes: Int = 1_048_576,
        hardIdleTimeoutMs: Int64 = 60_000,
        screenReaderMultiplier: Double = 2.5,
        maxHoldDurationMs: Int64 = 90_000,
        crashCircuitBreakerCount: Int = 3,
        crashCircuitBreakerWindowMs: Int64 = 30_000,
        healthyResetDurationMs: Int64 = 60_000,
        storeId: String = "store-0102",
        kioskId: String = "kiosk-07",
        terminalId: String = "term-07a",
        onHostMetric: KioskHostMetricHandler? = nil
    ) -> KioskHostConfig {
        let scheme = environment == .dev ? "http" : "https"
        return KioskHostConfig(
            pfed: KioskHostConfig.PFedConfig(
                issuerUrl: issuerUrl ?? URL(string: "\(scheme)://sso.example.com")!,
                authorizationEndpoint: authorizationEndpoint ?? URL(string: "\(scheme)://sso.example.com/as/authorization.oauth2")!,
                tokenEndpoint: tokenEndpoint ?? URL(string: "\(scheme)://sso.example.com/as/token.oauth2")!,
                revocationEndpoint: revocationEndpoint ?? URL(string: "\(scheme)://sso.example.com/as/revoke_token.oauth2")!,
                clientId: clientId,
                redirectUri: redirectUri,
                scopes: scopes,
                additionalAllowedAuthHosts: additionalAllowedAuthHosts
            ),
            timeclock: KioskHostConfig.TimeclockConfig(
                statusEndpointUrl: statusEndpointUrl ?? URL(string: "\(scheme)://ta.internal.example.com/v1/shift/status")!,
                deviceBindEndpointUrl: deviceBindEndpointUrl,
                pollIntervalMs: pollIntervalMs,
                offlineLogoutThresholdMs: offlineLogoutThresholdMs,
                maxDrainDurationMs: maxDrainDurationMs,
                debounceWindowMs: debounceWindowMs,
                networkRetryDelayMs: networkRetryDelayMs
            ),
            network: KioskHostConfig.NetworkConfig(
                allowedInternalDomains: allowedInternalDomains,
                allowedPublicAssetDomains: allowedPublicAssetDomains,
                proactiveRefreshBufferSec: proactiveRefreshBufferSec,
                maxRetryBodyBytes: maxRetryBodyBytes
            ),
            customerSession: KioskHostConfig.CustomerSessionConfig(
                hardIdleTimeoutMs: hardIdleTimeoutMs,
                screenReaderMultiplier: screenReaderMultiplier,
                maxHoldDurationMs: maxHoldDurationMs,
                crashCircuitBreakerCount: crashCircuitBreakerCount,
                crashCircuitBreakerWindowMs: crashCircuitBreakerWindowMs,
                healthyResetDurationMs: healthyResetDurationMs
            ),
            device: KioskDeviceConfig(
                storeId: storeId,
                kioskId: kioskId,
                terminalId: terminalId,
                environment: environment
            ),
            onHostMetric: onHostMetric
        )
    }

    private func assertThrowsConfigError(
        _ config: KioskHostConfig,
        expected: KioskConfigError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            try config.validate()
            XCTFail("Expected KioskConfigError \(expected), but validate() succeeded", file: file, line: line)
        } catch let error as KioskConfigError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Expected KioskConfigError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - PRD Defaults & Helpers

    func testExactPRDDefaultsAcrossAllConfigSections() {
        let pfed = KioskHostConfig.PFedConfig(
            issuerUrl: URL(string: "https://sso.example.com")!,
            authorizationEndpoint: URL(string: "https://sso.example.com/as/authorization.oauth2")!,
            tokenEndpoint: URL(string: "https://sso.example.com/as/token.oauth2")!,
            revocationEndpoint: URL(string: "https://sso.example.com/as/revoke_token.oauth2")!,
            clientId: "kiosk-client",
            redirectUri: URL(string: "kioskapp://callback")!,
            scopes: ["openid"]
        )
        XCTAssertEqual(pfed.additionalAllowedAuthHosts, [])
        XCTAssertFalse(pfed.prefersEphemeralWebBrowserSession)

        let timeclock = KioskHostConfig.TimeclockConfig(
            statusEndpointUrl: URL(string: "https://ta.example.com/status")!
        )
        XCTAssertNil(timeclock.deviceBindEndpointUrl)
        XCTAssertEqual(timeclock.pollIntervalMs, 300_000)
        XCTAssertEqual(timeclock.offlineLogoutThresholdMs, 900_000)
        XCTAssertEqual(timeclock.maxDrainDurationMs, 300_000)
        XCTAssertEqual(timeclock.debounceWindowMs, 2_000)
        XCTAssertEqual(timeclock.networkRetryDelayMs, 5_000)

        let network = KioskHostConfig.NetworkConfig(
            allowedInternalDomains: ["api.example.com"]
        )
        XCTAssertEqual(network.allowedPublicAssetDomains, [])
        XCTAssertEqual(network.proactiveRefreshBufferSec, 30)
        XCTAssertEqual(network.maxRetryBodyBytes, 1_048_576)

        let customer = KioskHostConfig.CustomerSessionConfig()
        XCTAssertEqual(customer.hardIdleTimeoutMs, 60_000)
        XCTAssertEqual(customer.screenReaderMultiplier, 2.5)
        XCTAssertEqual(customer.maxHoldDurationMs, 90_000)
        XCTAssertEqual(customer.crashCircuitBreakerCount, 3)
        XCTAssertEqual(customer.crashCircuitBreakerWindowMs, 30_000)
        XCTAssertEqual(customer.healthyResetDurationMs, 60_000)

        let root = KioskHostConfig(
            pfed: pfed,
            timeclock: timeclock,
            network: network,
            device: KioskDeviceConfig(storeId: "s1", kioskId: "k1", terminalId: "t1", environment: .prod)
        )
        XCTAssertEqual(root.customerSession, customer)
        XCTAssertNil(root.onHostMetric)
    }

    func testEffectiveIdleTimeoutWithAndWithoutScreenReader() {
        let defaults = KioskHostConfig.CustomerSessionConfig()
        XCTAssertEqual(defaults.effectiveIdleTimeoutMs(isScreenReaderActive: false), 60_000)
        XCTAssertEqual(defaults.effectiveIdleTimeoutMs(isScreenReaderActive: true), 150_000)

        let custom = KioskHostConfig.CustomerSessionConfig(hardIdleTimeoutMs: 45_000, screenReaderMultiplier: 1.5)
        XCTAssertEqual(custom.effectiveIdleTimeoutMs(isScreenReaderActive: false), 45_000)
        XCTAssertEqual(custom.effectiveIdleTimeoutMs(isScreenReaderActive: true), 67_500)
    }

    func testAllowedAuthHostsCombinesIssuerAuthAndAdditionalHosts() {
        let config = makeValidConfig(
            issuerUrl: URL(string: "https://issuer.example.com")!,
            authorizationEndpoint: URL(string: "https://login.example.com/authorize")!,
            additionalAllowedAuthHosts: ["mfa.example.com", "captcha.example.com"]
        )
        XCTAssertEqual(
            config.pfed.allowedAuthHosts,
            Set(["issuer.example.com", "login.example.com", "mfa.example.com", "captcha.example.com"])
        )
    }

    func testInitializersStoreDomainsVerbatimWithoutSilentNormalization() {
        let pfed = KioskHostConfig.PFedConfig(
            issuerUrl: URL(string: "https://sso.example.com")!,
            authorizationEndpoint: URL(string: "https://sso.example.com/auth")!,
            tokenEndpoint: URL(string: "https://sso.example.com/token")!,
            revocationEndpoint: URL(string: "https://sso.example.com/revoke")!,
            clientId: "cid",
            redirectUri: URL(string: "kiosk://cb")!,
            scopes: ["openid"],
            additionalAllowedAuthHosts: ["MFA.Example.COM"]
        )
        XCTAssertEqual(pfed.additionalAllowedAuthHosts, ["MFA.Example.COM"])

        let ephemeralPfed = KioskHostConfig.PFedConfig(
            issuerUrl: URL(string: "https://sso.example.com")!,
            authorizationEndpoint: URL(string: "https://sso.example.com/auth")!,
            tokenEndpoint: URL(string: "https://sso.example.com/token")!,
            revocationEndpoint: URL(string: "https://sso.example.com/revoke")!,
            clientId: "cid",
            redirectUri: URL(string: "kiosk://cb")!,
            scopes: ["openid"],
            prefersEphemeralWebBrowserSession: true
        )
        XCTAssertTrue(ephemeralPfed.prefersEphemeralWebBrowserSession)

        let network = KioskHostConfig.NetworkConfig(
            allowedInternalDomains: ["API.Example.COM"],
            allowedPublicAssetDomains: ["CDN.Example.COM"]
        )
        XCTAssertTrue(network.allowedInternalDomains.contains("API.Example.COM"))
        XCTAssertTrue(network.allowedPublicAssetDomains.contains("CDN.Example.COM"))
    }

    // MARK: - Valid Configurations Across Environments & Boundary Conditions

    func testValidConfigurationsPassInProdStageAndDev() throws {
        try makeValidConfig(environment: .prod).validate()
        try makeValidConfig(environment: .stage).validate()
        try makeValidConfig(
            environment: .dev,
            issuerUrl: URL(string: "http://127.0.0.1:8080")!,
            authorizationEndpoint: URL(string: "http://localhost:8080/auth")!,
            tokenEndpoint: URL(string: "http://[::1]:8080/token")!,
            revocationEndpoint: URL(string: "http://localhost:8080/revoke")!,
            statusEndpointUrl: URL(string: "http://127.0.0.1:9000/status")!,
            deviceBindEndpointUrl: URL(string: "http://127.0.0.1:9000/bind")!
        ).validate()
    }

    func testValidEdgeBoundariesPassValidate() throws {
        // 63-char label & 253-char domain pass
        let label63 = String(repeating: "a", count: 63)
        let domain253 = [
            String(repeating: "a", count: 63),
            String(repeating: "b", count: 63),
            String(repeating: "c", count: 63),
            String(repeating: "d", count: 61),
        ].joined(separator: ".")
        XCTAssertEqual(domain253.utf8.count, 253)

        try makeValidConfig(
            redirectUri: URL(string: "com.company.kiosk:/oauth/callback")!,
            additionalAllowedAuthHosts: [label63 + ".example.com"],
            deviceBindEndpointUrl: URL(string: "https://ta.internal.example.com/v1/bind")!,
            debounceWindowMs: 0,
            networkRetryDelayMs: 0,
            allowedInternalDomains: [domain253],
            allowedPublicAssetDomains: [],
            proactiveRefreshBufferSec: 0,
            screenReaderMultiplier: 1.0,
            crashCircuitBreakerCount: 1
        ).validate()

        // Scheme + opaque path (no //)
        try makeValidConfig(
            redirectUri: URL(string: "com.company.kiosk:callback")!
        ).validate()
    }

    // MARK: - V-01..V-06: Required String Fields & Scopes

    func testValidateRejectsBlankDeviceAndClientIdFields() {
        assertThrowsConfigError(makeValidConfig(storeId: ""), expected: .emptyRequiredField(field: "device.storeId"))
        assertThrowsConfigError(makeValidConfig(storeId: "  \t\n "), expected: .emptyRequiredField(field: "device.storeId"))
        assertThrowsConfigError(makeValidConfig(kioskId: ""), expected: .emptyRequiredField(field: "device.kioskId"))
        assertThrowsConfigError(makeValidConfig(kioskId: "   "), expected: .emptyRequiredField(field: "device.kioskId"))
        assertThrowsConfigError(makeValidConfig(terminalId: ""), expected: .emptyRequiredField(field: "device.terminalId"))
        assertThrowsConfigError(makeValidConfig(terminalId: "\n"), expected: .emptyRequiredField(field: "device.terminalId"))
        assertThrowsConfigError(makeValidConfig(clientId: ""), expected: .emptyRequiredField(field: "pfed.clientId"))
        assertThrowsConfigError(makeValidConfig(clientId: " \t "), expected: .emptyRequiredField(field: "pfed.clientId"))
    }

    func testValidateRejectsEmptyOrBlankScopes() {
        assertThrowsConfigError(makeValidConfig(scopes: []), expected: .emptyScopes)
        assertThrowsConfigError(makeValidConfig(scopes: [""]), expected: .invalidScope(index: 0))
        assertThrowsConfigError(makeValidConfig(scopes: ["openid", "   "]), expected: .invalidScope(index: 1))
        assertThrowsConfigError(makeValidConfig(scopes: ["openid", "pos", "\t\n"]), expected: .invalidScope(index: 2))
    }

    // MARK: - V-07: Endpoint URL Rules

    func testValidateRejectsHTTPEndpointsInProdAndStageForAllSixURLs() {
        let httpURL = URL(string: "http://sso.example.com/endpoint")!
        for env in [KioskDeviceConfig.Environment.prod, .stage] {
            assertThrowsConfigError(
                makeValidConfig(environment: env, issuerUrl: httpURL),
                expected: .insecureURLNotAllowed(field: "pfed.issuerUrl", environment: env)
            )
            assertThrowsConfigError(
                makeValidConfig(environment: env, authorizationEndpoint: httpURL),
                expected: .insecureURLNotAllowed(field: "pfed.authorizationEndpoint", environment: env)
            )
            assertThrowsConfigError(
                makeValidConfig(environment: env, tokenEndpoint: httpURL),
                expected: .insecureURLNotAllowed(field: "pfed.tokenEndpoint", environment: env)
            )
            assertThrowsConfigError(
                makeValidConfig(environment: env, revocationEndpoint: httpURL),
                expected: .insecureURLNotAllowed(field: "pfed.revocationEndpoint", environment: env)
            )
            assertThrowsConfigError(
                makeValidConfig(environment: env, statusEndpointUrl: httpURL),
                expected: .insecureURLNotAllowed(field: "timeclock.statusEndpointUrl", environment: env)
            )
            assertThrowsConfigError(
                makeValidConfig(environment: env, deviceBindEndpointUrl: httpURL),
                expected: .insecureURLNotAllowed(field: "timeclock.deviceBindEndpointUrl", environment: env)
            )
        }
    }

    func testValidateRejectsUnsafeSchemesUserinfoFragmentsEmptyHostAndBadPortsOnEndpoints() {
        let badURLs: [URL] = [
            URL(string: "file:///etc/passwd")!,
            URL(string: "javascript:alert(1)")!,
            URL(string: "ftp://sso.example.com/token")!,
            URL(string: "data:text/plain,hello")!,
            URL(string: "/relative/path")!,
            URL(string: "https:///missing-host")!,
            URL(string: "https://user:pass@sso.example.com/token")!,
            URL(string: "https://sso.example.com/token#frag")!,
            URL(string: "https://sso.example.com:0/token")!,
            URL(string: "https://*.example.com/token")!,
            URL(string: "https://bad_host.example.com/token")!,
            URL(string: "https://-bad.example.com/token")!,
        ]
        XCTAssertTrue(KioskHostConfig.isValidExactLowercaseHostname("api.internal.example.com"))
        XCTAssertTrue(KioskHostConfig.isValidExactLowercaseHostname("localhost"))
        XCTAssertTrue(KioskHostConfig.isValidExactLowercaseHostname("127.0.0.1"))

        for badURL in badURLs {
            for env in [KioskDeviceConfig.Environment.prod, .dev] {
                let config = makeValidConfig(environment: env, tokenEndpoint: badURL)
                do {
                    try config.validate()
                    XCTFail("Expected invalidURL for \(badURL.absoluteString) in \(env)")
                } catch KioskConfigError.invalidURL(let field, _) {
                    XCTAssertEqual(field, "pfed.tokenEndpoint")
                } catch {
                    XCTFail("Expected invalidURL for \(badURL.absoluteString), got \(error)")
                }
            }
        }
    }

    // MARK: - V-08: Custom Redirect URI Rules

    func testValidateRejectsInvalidRedirectURIs() {
        var badRedirects: [URL] = [
            URL(string: "http://callback.example.com/cb")!,
            URL(string: "https://callback.example.com/cb")!,
            URL(string: "HTTP://callback.example.com/cb")!,
            URL(string: "HTTPS://callback.example.com/cb")!,
            URL(string: "file:///tmp/cb")!,
            URL(string: "javascript:alert(1)")!,
            URL(string: "data:text/html,hi")!,
            URL(string: "vbscript:msgbox(1)")!,
            URL(string: "about:blank")!,
            URL(string: "blob:https://example.com/123")!,
            URL(string: "myapp://")!,
            URL(string: "myapp:///")!,
            URL(string: "myapp:")!,
            URL(string: "myapp://callback#fragment")!,
            URL(string: "myapp://user:pass@callback")!,
            URL(string: "/no-scheme/callback")!,
        ]
        // Apple Foundation's RFC 3986 parser rejects non-RFC-3986 schemes at URL(string:)
        // construction time; swift-corelibs-foundation constructs URLs that validate() must reject.
        for malformedSchemeURI in ["123app://callback", "my_app://callback"] {
            if let url = URL(string: malformedSchemeURI) {
                badRedirects.append(url)
            }
        }

        for badRedirect in badRedirects {
            let config = makeValidConfig(redirectUri: badRedirect)
            do {
                try config.validate()
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString)")
            } catch KioskConfigError.invalidRedirectURI {
                // Expected
            } catch {
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString), got \(error)")
            }
        }
    }

    // MARK: - V-09..V-13: Domain Validation & Disjointness

    func testValidateRejectsEmptyAllowedInternalDomains() {
        assertThrowsConfigError(
            makeValidConfig(allowedInternalDomains: []),
            expected: .emptyAllowedInternalDomains
        )
    }

    func testValidateRejectsUppercaseAndMalformedDomainsAcrossAllThreeDomainLists() {
        let label64 = String(repeating: "a", count: 64) + ".com"
        let domain254 = [
            String(repeating: "a", count: 63),
            String(repeating: "b", count: 63),
            String(repeating: "c", count: 63),
            String(repeating: "d", count: 62),
        ].joined(separator: ".")
        XCTAssertEqual(domain254.utf8.count, 254)

        let invalidDomains = [
            "",
            "API.Example.com",
            "api.EXAMPLE.com",
            " api.example.com",
            "api.example.com ",
            "api .example.com",
            "*.example.com",
            "https://api.example.com",
            "api.example.com/v1",
            "api.example.com:443",
            "api.example.com?a=1",
            "api.example.com#frag",
            "user@api.example.com",
            ".api.example.com",
            "api.example.com.",
            "api..example.com",
            "-api.example.com",
            "api-.example.com",
            "api_bad.example.com",
            label64,
            domain254,
        ]

        for bad in invalidDomains {
            XCTAssertFalse(
                KioskHostConfig.isValidExactLowercaseHostname(bad),
                "Expected isValidExactLowercaseHostname(\"\(bad)\") == false"
            )

            // V-09: additionalAllowedAuthHosts
            do {
                try makeValidConfig(additionalAllowedAuthHosts: [bad]).validate()
                XCTFail("Expected invalidDomain in additionalAllowedAuthHosts for '\(bad)'")
            } catch KioskConfigError.invalidDomain(let field, let domain, _) {
                XCTAssertEqual(field, "pfed.additionalAllowedAuthHosts")
                XCTAssertEqual(domain, bad)
            } catch {
                XCTFail("Unexpected error for additionalAllowedAuthHosts '\(bad)': \(error)")
            }

            // V-11: allowedInternalDomains
            do {
                try makeValidConfig(allowedInternalDomains: [bad]).validate()
                XCTFail("Expected invalidDomain in allowedInternalDomains for '\(bad)'")
            } catch KioskConfigError.invalidDomain(let field, let domain, _) {
                XCTAssertEqual(field, "network.allowedInternalDomains")
                XCTAssertEqual(domain, bad)
            } catch {
                XCTFail("Unexpected error for allowedInternalDomains '\(bad)': \(error)")
            }

            // V-12: allowedPublicAssetDomains
            do {
                try makeValidConfig(allowedPublicAssetDomains: [bad]).validate()
                XCTFail("Expected invalidDomain in allowedPublicAssetDomains for '\(bad)'")
            } catch KioskConfigError.invalidDomain(let field, let domain, _) {
                XCTAssertEqual(field, "network.allowedPublicAssetDomains")
                XCTAssertEqual(domain, bad)
            } catch {
                XCTFail("Unexpected error for allowedPublicAssetDomains '\(bad)': \(error)")
            }
        }
    }

    func testValidateRejectsOverlappingInternalAndPublicDomains() {
        assertThrowsConfigError(
            makeValidConfig(
                allowedInternalDomains: ["api.example.com", "shared.example.com"],
                allowedPublicAssetDomains: ["cdn.example.com", "shared.example.com"]
            ),
            expected: .overlappingDomains(["shared.example.com"])
        )
    }

    // MARK: - V-14..V-27: Numeric Boundaries & Interval Relationship

    func testValidateRejectsInvalidTimeclockNumbersAndIntervalRelationship() {
        assertThrowsConfigError(
            makeValidConfig(pollIntervalMs: 0),
            expected: .invalidNumericValue(field: "timeclock.pollIntervalMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(pollIntervalMs: -1),
            expected: .invalidNumericValue(field: "timeclock.pollIntervalMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(offlineLogoutThresholdMs: 0),
            expected: .invalidNumericValue(field: "timeclock.offlineLogoutThresholdMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(offlineLogoutThresholdMs: -100),
            expected: .invalidNumericValue(field: "timeclock.offlineLogoutThresholdMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(pollIntervalMs: 300_000, offlineLogoutThresholdMs: 300_000),
            expected: .invalidTimeclockIntervalRelationship(pollIntervalMs: 300_000, offlineLogoutThresholdMs: 300_000)
        )
        assertThrowsConfigError(
            makeValidConfig(pollIntervalMs: 600_000, offlineLogoutThresholdMs: 300_000),
            expected: .invalidTimeclockIntervalRelationship(pollIntervalMs: 600_000, offlineLogoutThresholdMs: 300_000)
        )
        assertThrowsConfigError(
            makeValidConfig(maxDrainDurationMs: 0),
            expected: .invalidNumericValue(field: "timeclock.maxDrainDurationMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(debounceWindowMs: -1),
            expected: .invalidNumericValue(field: "timeclock.debounceWindowMs", reason: "Must be >= 0")
        )
        assertThrowsConfigError(
            makeValidConfig(networkRetryDelayMs: -1),
            expected: .invalidNumericValue(field: "timeclock.networkRetryDelayMs", reason: "Must be >= 0")
        )
    }

    func testValidateRejectsInvalidNetworkAndCustomerSessionNumbers() {
        assertThrowsConfigError(
            makeValidConfig(proactiveRefreshBufferSec: -1),
            expected: .invalidNumericValue(field: "network.proactiveRefreshBufferSec", reason: "Must be >= 0")
        )
        assertThrowsConfigError(
            makeValidConfig(maxRetryBodyBytes: 0),
            expected: .invalidNumericValue(field: "network.maxRetryBodyBytes", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(hardIdleTimeoutMs: 0),
            expected: .invalidNumericValue(field: "customerSession.hardIdleTimeoutMs", reason: "Must be > 0")
        )
        for badMultiplier in [0.99, 0.0, -2.5, Double.nan, Double.infinity, -Double.infinity] {
            assertThrowsConfigError(
                makeValidConfig(screenReaderMultiplier: badMultiplier),
                expected: .invalidNumericValue(
                    field: "customerSession.screenReaderMultiplier",
                    reason: "Must be finite and >= 1.0"
                )
            )
        }
        assertThrowsConfigError(
            makeValidConfig(maxHoldDurationMs: 0),
            expected: .invalidNumericValue(field: "customerSession.maxHoldDurationMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(crashCircuitBreakerCount: 0),
            expected: .invalidNumericValue(field: "customerSession.crashCircuitBreakerCount", reason: "Must be >= 1")
        )
        assertThrowsConfigError(
            makeValidConfig(crashCircuitBreakerWindowMs: 0),
            expected: .invalidNumericValue(field: "customerSession.crashCircuitBreakerWindowMs", reason: "Must be > 0")
        )
        assertThrowsConfigError(
            makeValidConfig(healthyResetDurationMs: 0),
            expected: .invalidNumericValue(field: "customerSession.healthyResetDurationMs", reason: "Must be > 0")
        )
    }

    // MARK: - Iteration 2 Regression Tests

    func testValidateRejectsCRLFLFNULAndPercentEncodedControlCharactersInEndpointsAndRedirectURI() {
        var compsWithRawCRLF = URLComponents(string: "https://api.internal.example.com/token")!
        compsWithRawCRLF.path = "/token\r\nX-Injected: 1"

        var compsWithRawQueryLF = URLComponents(string: "https://api.internal.example.com/token")!
        compsWithRawQueryLF.query = "a=1\nb=2"

        let badEndpointURLs: [URL] = [
            URL(string: "https://api.internal.example.com/token\r\nX-Injected: 1")!,
            URL(string: "https://api.internal.example.com/token\nX-Injected:1")!,
            URL(string: "https://api.internal.example.com/token\0evil")!,
            URL(string: "https://api.internal.example.com/token%0D%0AX-Injected:%201")!,
            URL(string: "https://api.internal.example.com/token%0aX-Injected:1")!,
            URL(string: "https://api.internal.example.com/token%00evil")!,
            URL(string: "https://api.internal.example.com/token%09tab")!,
            URL(string: "https://api.internal.example.com/token%7fdel")!,
            URL(string: "https://api.internal.example.com/token?a=1\r\nb=2")!,
            compsWithRawCRLF.url!,
            compsWithRawQueryLF.url!,
        ]

        for badURL in badEndpointURLs {
            for env in [KioskDeviceConfig.Environment.prod, .dev] {
                do {
                    try makeValidConfig(environment: env, tokenEndpoint: badURL).validate()
                    XCTFail("Expected invalidURL for \(badURL.absoluteString) in \(env)")
                } catch KioskConfigError.invalidURL(let field, _) {
                    XCTAssertEqual(field, "pfed.tokenEndpoint")
                } catch {
                    XCTFail("Expected invalidURL for \(badURL.absoluteString), got \(error)")
                }
            }
        }

        var redirectCompsWithRawCRLF = URLComponents(string: "myapp://cb/path")!
        redirectCompsWithRawCRLF.path = "/path\r\nX:1"

        var redirectCompsWithRawQueryLF = URLComponents(string: "myapp://cb/path")!
        redirectCompsWithRawQueryLF.query = "q=a\nb"

        var badRedirectURIs: [URL] = [
            URL(string: "myapp://cb/path\r\nX:1")!,
            URL(string: "myapp://cb/path%0D%0AX:1")!,
            URL(string: "myapp://cb/path%0aX:1")!,
            URL(string: "myapp://cb/path%00evil")!,
            URL(string: "myapp://cb/path%09tab")!,
            URL(string: "myapp://cb/path%7fdel")!,
            URL(string: "myapp://cb/path?q=a\nb")!,
            redirectCompsWithRawCRLF.url!,
            redirectCompsWithRawQueryLF.url!,
        ]
        // Apple Foundation's RFC 3986 parser rejects raw control characters in the authority/host
        // at URL(string:) construction time; swift-corelibs-foundation constructs a URL that
        // KioskHostConfig.validate() must still reject.
        for rawHostControlURI in ["myapp://cb\r\nX:1", "myapp://cb\0/path"] {
            if let url = URL(string: rawHostControlURI) {
                badRedirectURIs.append(url)
            }
        }

        for badRedirect in badRedirectURIs {
            do {
                try makeValidConfig(redirectUri: badRedirect).validate()
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString)")
            } catch KioskConfigError.invalidRedirectURI {
                // Expected
            } catch {
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString), got \(error)")
            }
        }
    }

    func testValidateRedirectURIHostStrictnessAndExpandedUnsafeSchemes() throws {
        let validRedirects: [URL] = [
            URL(string: "myapp-kiosk://oauth/callback")!,
            URL(string: "myapp-kiosk://callback")!,
            URL(string: "com.company.kiosk:/oauth/callback")!,
            URL(string: "com.company.kiosk:callback")!,
            URL(string: "com.example+kiosk-1://cb")!,
        ]
        for validRedirect in validRedirects {
            try makeValidConfig(redirectUri: validRedirect).validate()
        }

        let rejectedRedirects: [URL] = [
            // Malformed / wildcard / percent-encoded / invalid numeric hosts
            URL(string: "myapp://*.evil.com/cb")!,
            URL(string: "myapp://cb%20evil/path")!,
            URL(string: "myapp://cb%2A/path")!,
            URL(string: "myapp://bad_host/cb")!,
            URL(string: "myapp://-bad/cb")!,
            URL(string: "myapp://foo..bar/cb")!,
            URL(string: "myapp://999.999.999.999/cb")!,
            URL(string: "myapp://12345/cb")!,
            // Standard non-custom schemes
            URL(string: "ftp://evil.com/cb")!,
            URL(string: "FTP://evil.com/cb")!,
            URL(string: "ws://evil.com/cb")!,
            URL(string: "wss://evil.com/cb")!,
            URL(string: "WSS://evil.com/cb")!,
            URL(string: "mailto:victim@example.com")!,
            URL(string: "MAILTO:victim@example.com")!,
            URL(string: "tel:+15551234567")!,
            URL(string: "sms:+15551234567")!,
        ]

        for badRedirect in rejectedRedirects {
            do {
                try makeValidConfig(redirectUri: badRedirect).validate()
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString)")
            } catch KioskConfigError.invalidRedirectURI {
                // Expected
            } catch {
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString), got \(error)")
            }
        }
    }

    func testValidateStrictRFC4291IPv6Literals() throws {
        // Valid IPv6 literals pass
        try makeValidConfig(
            environment: .dev,
            tokenEndpoint: URL(string: "http://[::1]:8080/token")!
        ).validate()
        try makeValidConfig(
            environment: .prod,
            tokenEndpoint: URL(string: "https://[2001:db8::1]/token")!
        ).validate()
        try makeValidConfig(
            environment: .prod,
            tokenEndpoint: URL(string: "https://[::ffff:192.0.2.1]/token")!
        ).validate()

        // Malformed IPv6 literals fail in both prod and dev
        let malformedIPv6URLs: [URL] = [
            URL(string: "https://[:]/token")!,
            URL(string: "https://[1::2::3]/token")!,
            URL(string: "https://[::1::2]/token")!,
            URL(string: "https://[1:2:3:4:5:6:7:8:9]/token")!,
            URL(string: "https://[12345::1]/token")!,
            URL(string: "https://[..:..]/token")!,
            URL(string: "https://[::ffff:999.999.999.999]/token")!,
            URL(string: "https://[1:2:3]/token")!,
            URL(string: "https://[fe80::1%25eth0]/token")!,
            URL(string: "https://[::ffff:01.2.3.4]/token")!,
        ]

        for badURL in malformedIPv6URLs {
            for env in [KioskDeviceConfig.Environment.prod, .dev] {
                do {
                    try makeValidConfig(environment: env, tokenEndpoint: badURL).validate()
                    XCTFail("Expected invalidURL for malformed IPv6 \(badURL.absoluteString) in \(env)")
                } catch KioskConfigError.invalidURL(let field, _) {
                    XCTAssertEqual(field, "pfed.tokenEndpoint")
                } catch {
                    XCTFail("Expected invalidURL for \(badURL.absoluteString), got \(error)")
                }
            }
        }
    }

    func testValidateRejectsInvalidAllNumericIPv4HostnamesWhilePreservingValidIPv4() throws {
        for validIPv4 in ["127.0.0.1", "10.0.0.1", "192.168.1.1", "0.0.0.0", "255.255.255.255"] {
            XCTAssertTrue(
                KioskHostConfig.isValidExactLowercaseHostname(validIPv4),
                "Expected valid IPv4 '\(validIPv4)' to pass"
            )
            try makeValidConfig(
                allowedInternalDomains: [validIPv4],
                allowedPublicAssetDomains: ["cdn.assets.example.com"]
            ).validate()
        }

        for invalidNumeric in [
            "999.999.999.999",
            "256.0.0.1",
            "1.2.3",
            "1.2.3.4.5",
            "12345",
            "01.2.3.4",
            "127.00.0.1",
            "1000.0.0.1",
        ] {
            XCTAssertFalse(
                KioskHostConfig.isValidExactLowercaseHostname(invalidNumeric),
                "Expected invalid all-numeric hostname '\(invalidNumeric)' to fail"
            )
            do {
                try makeValidConfig(allowedInternalDomains: [invalidNumeric]).validate()
                XCTFail("Expected invalidDomain for '\(invalidNumeric)'")
            } catch KioskConfigError.invalidDomain(let field, let domain, _) {
                XCTAssertEqual(field, "network.allowedInternalDomains")
                XCTAssertEqual(domain, invalidNumeric)
            } catch {
                XCTFail("Expected invalidDomain for '\(invalidNumeric)', got \(error)")
            }
            if let endpointURL = URL(string: "https://\(invalidNumeric)/token") {
                do {
                    try makeValidConfig(tokenEndpoint: endpointURL).validate()
                    XCTFail("Expected invalidURL for \(endpointURL.absoluteString)")
                } catch KioskConfigError.invalidURL(let field, _) {
                    XCTAssertEqual(field, "pfed.tokenEndpoint")
                } catch {
                    XCTFail("Expected invalidURL for \(endpointURL.absoluteString), got \(error)")
                }
            }
        }
    }

    func testEffectiveIdleTimeoutMsSaturatesOnDoubleOverflowAndPreservesExactInt64ForMultiplierOne() throws {
        // Double overflow saturates to Int64.max (never silently drops multiplier)
        for overflowMultiplier in [1e305, 1e308, Double.greatestFiniteMagnitude] {
            let config = makeValidConfig(hardIdleTimeoutMs: 60_000, screenReaderMultiplier: overflowMultiplier)
            try config.validate()
            XCTAssertEqual(
                config.customerSession.effectiveIdleTimeoutMs(isScreenReaderActive: true),
                Int64.max,
                "Expected saturation to Int64.max for multiplier \(overflowMultiplier)"
            )
            XCTAssertEqual(
                config.customerSession.effectiveIdleTimeoutMs(isScreenReaderActive: false),
                60_000
            )
        }

        let largeTimeoutOverflow = makeValidConfig(
            hardIdleTimeoutMs: Int64.max / 2,
            screenReaderMultiplier: 1e300
        )
        try largeTimeoutOverflow.validate()
        XCTAssertEqual(largeTimeoutOverflow.customerSession.effectiveIdleTimeoutMs(isScreenReaderActive: true), Int64.max)

        // Exact precision preserved when screenReaderMultiplier == 1.0 near Int64.max
        for exactTimeout in [Int64.max - 1024, Int64.max - 1, Int64.max] {
            let exactConfig = makeValidConfig(hardIdleTimeoutMs: exactTimeout, screenReaderMultiplier: 1.0)
            try exactConfig.validate()
            XCTAssertEqual(
                exactConfig.customerSession.effectiveIdleTimeoutMs(isScreenReaderActive: true),
                exactTimeout
            )
        }

        // Unvalidated non-finite or non-positive defensive fallbacks
        let nanConfig = KioskHostConfig.CustomerSessionConfig(hardIdleTimeoutMs: 60_000, screenReaderMultiplier: .nan)
        XCTAssertEqual(nanConfig.effectiveIdleTimeoutMs(isScreenReaderActive: true), 60_000)

        let infConfig = KioskHostConfig.CustomerSessionConfig(hardIdleTimeoutMs: 60_000, screenReaderMultiplier: .infinity)
        XCTAssertEqual(infConfig.effectiveIdleTimeoutMs(isScreenReaderActive: true), 60_000)

        let negConfig = KioskHostConfig.CustomerSessionConfig(hardIdleTimeoutMs: 60_000, screenReaderMultiplier: -2.0)
        XCTAssertEqual(negConfig.effectiveIdleTimeoutMs(isScreenReaderActive: true), 60_000)
    }

    // MARK: - Iteration 3 Regression Tests

    func testValidateRejectsInvalidUTF8PercentEncodingURLComponentsNullificationBypasses() throws {
        // Valid UTF-8 percent-encoded URLs and properly escaped literal '%' still pass
        try makeValidConfig(
            authorizationEndpoint: URL(string: "https://sso.example.com/caf%C3%A9?locale=fr%20CA")!,
            tokenEndpoint: URL(string: "https://sso.example.com/token?x=%25FF")!,
            redirectUri: URL(string: "com.company.kiosk://oauth/caf%C3%A9")!
        ).validate()

        // Endpoint invalid UTF-8 percent-encoding attacks (%FF, %80, %C0%AF, surrogates, combined)
        let badEndpointURLs: [URL] = [
            // Userinfo bypasses
            URL(string: "https://user%FF@api.internal.com/token")!,
            URL(string: "https://user%FF:pass%FF@api.internal.com/token")!,
            URL(string: "https://admin%80@api.internal.com/token")!,
            URL(string: "https://admin%C0%AF@api.internal.com/token")!,
            // Fragment bypasses
            URL(string: "https://api.internal.com/token#frag%FF")!,
            URL(string: "https://api.internal.com/token#frag%80")!,
            // Unicode control/line-separator smuggling via %FF poisoning in path & query
            URL(string: "https://api.internal.com/token%FF%C2%85")!,
            URL(string: "https://api.internal.com/token?a=%FF%C2%85")!,
            URL(string: "https://api.internal.com/token?x=%FF%E2%80%A8")!,
            URL(string: "https://api.internal.com/token%ED%A0%80")!,
            // Combined mega-reproducer
            URL(string: "https://admin%FF:secret%FF@api.internal.com/token%FF%C2%85?x=%FF%E2%80%A8#leak%FF")!,
        ]

        for badURL in badEndpointURLs {
            for env in [KioskDeviceConfig.Environment.prod, .dev] {
                do {
                    try makeValidConfig(environment: env, tokenEndpoint: badURL).validate()
                    XCTFail("Expected invalidURL for \(badURL.absoluteString) in \(env)")
                } catch KioskConfigError.invalidURL(let field, _) {
                    XCTAssertEqual(field, "pfed.tokenEndpoint")
                } catch {
                    XCTFail("Expected invalidURL for \(badURL.absoluteString), got \(error)")
                }
            }
        }

        // Verify enforcement across all 6 endpoint URL slots
        let megaEndpoint = URL(string: "https://admin%FF:secret%FF@api.internal.com/token%FF%C2%85?x=%FF%E2%80%A8#leak%FF")!
        let endpointSlotConfigs: [(String, KioskHostConfig)] = [
            ("pfed.issuerUrl", makeValidConfig(issuerUrl: megaEndpoint)),
            ("pfed.authorizationEndpoint", makeValidConfig(authorizationEndpoint: megaEndpoint)),
            ("pfed.tokenEndpoint", makeValidConfig(tokenEndpoint: megaEndpoint)),
            ("pfed.revocationEndpoint", makeValidConfig(revocationEndpoint: megaEndpoint)),
            ("timeclock.statusEndpointUrl", makeValidConfig(statusEndpointUrl: megaEndpoint)),
            ("timeclock.deviceBindEndpointUrl", makeValidConfig(deviceBindEndpointUrl: megaEndpoint)),
        ]
        for (expectedField, config) in endpointSlotConfigs {
            do {
                try config.validate()
                XCTFail("Expected invalidURL for slot \(expectedField)")
            } catch KioskConfigError.invalidURL(let field, _) {
                XCTAssertEqual(field, expectedField)
            } catch {
                XCTFail("Expected invalidURL for \(expectedField), got \(error)")
            }
        }

        // Redirect URI invalid UTF-8 percent-encoding attacks (userinfo, fragment, wildcard/percent host, path/query, mega)
        let badRedirectURIs: [URL] = [
            URL(string: "myapp://user%FF:pass%FF@callback/path")!,
            URL(string: "myapp://admin%80@callback/path")!,
            URL(string: "myapp://admin%C0%AF@callback/path")!,
            URL(string: "myapp://callback/path#frag%FF")!,
            URL(string: "myapp://*.evil%FF.com/cb")!,
            URL(string: "myapp://cb%FF/path")!,
            URL(string: "myapp://callback/%FF%E2%80%A8")!,
            URL(string: "myapp://callback?a=%FF%C2%85")!,
            URL(string: "myapp://admin%FF:secret%FF@*.evil%FF.com/cb#injected%FF")!,
        ]

        for badRedirect in badRedirectURIs {
            do {
                try makeValidConfig(redirectUri: badRedirect).validate()
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString)")
            } catch KioskConfigError.invalidRedirectURI {
                // Expected
            } catch {
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString), got \(error)")
            }
        }
    }

    func testValidateRedirectURIRejectsEmptyHostWithPortAndWhitespaceOnlyHostlessPaths() throws {
        // Valid hostless paths and valid host+port redirects continue to pass
        for validRedirect in [
            URL(string: "com.company.kiosk:/oauth/callback")!,
            URL(string: "com.company.kiosk:callback")!,
            URL(string: "myapp://callback:8080/cb")!,
        ] {
            try makeValidConfig(redirectUri: validRedirect).validate()
        }

        let rejectedRedirects: [URL] = [
            URL(string: "myapp://:8080/cb")!,
            URL(string: "myapp://:443/cb")!,
            URL(string: "myapp://:0/cb")!,
            URL(string: "myapp:/%20")!,
            URL(string: "myapp:///%20%20")!,
            URL(string: "myapp:///%20/%20")!,
            URL(string: "myapp:/%C2%A0")!,
        ]

        for badRedirect in rejectedRedirects {
            do {
                try makeValidConfig(redirectUri: badRedirect).validate()
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString)")
            } catch KioskConfigError.invalidRedirectURI {
                // Expected
            } catch {
                XCTFail("Expected invalidRedirectURI for \(badRedirect.absoluteString), got \(error)")
            }
        }
    }
}
