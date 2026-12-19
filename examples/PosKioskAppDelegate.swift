#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Example POS consuming application delegate inheriting from `KioskAppDelegate` (PRD §7 Step 1).
///
/// Replace the example hostnames and OAuth client identifier with your environment values.
@main
@available(iOS 16.0, *)
final class PosKioskAppDelegate: KioskAppDelegate {
    override func makeKioskHostConfig() -> KioskHostConfig {
        KioskHostConfig(
            pfed: .init(
                issuerUrl: URL(string: "https://pfed.internal.example.com")!,
                authorizationEndpoint: URL(string: "https://pfed.internal.example.com/as/authorization.oauth2")!,
                tokenEndpoint: URL(string: "https://pfed.internal.example.com/as/token.oauth2")!,
                revocationEndpoint: URL(string: "https://pfed.internal.example.com/as/revoke_token.oauth2")!,
                clientId: "pos-kiosk-ios-public-pkce",
                redirectUri: URL(string: "poskiosk://oauth/callback")!,
                scopes: ["openid", "profile", "offline_access"],
                additionalAllowedAuthHosts: [],
                prefersEphemeralWebBrowserSession: false
            ),
            timeclock: .init(
                statusEndpointUrl: URL(string: "https://timeclock.internal.example.com/v1/shift/status")!,
                deviceBindEndpointUrl: URL(string: "https://timeclock.internal.example.com/v1/device/bind")!,
                pollIntervalMs: 300_000,
                offlineLogoutThresholdMs: 900_000,
                maxDrainDurationMs: 300_000,
                debounceWindowMs: 2_000,
                networkRetryDelayMs: 5_000
            ),
            network: .init(
                allowedInternalDomains: [
                    "api.pos.internal.example.com",
                    "checkout.pos.internal.example.com"
                ],
                allowedPublicAssetDomains: [
                    "cdn.assets.example.com"
                ],
                proactiveRefreshBufferSec: 30,
                maxRetryBodyBytes: 1_048_576
            ),
            customerSession: .init(
                hardIdleTimeoutMs: 60_000,
                screenReaderMultiplier: 2.5,
                maxHoldDurationMs: 90_000,
                crashCircuitBreakerCount: 3,
                crashCircuitBreakerWindowMs: 30_000,
                healthyResetDurationMs: 60_000
            ),
            device: .init(
                storeId: "store-0101",
                kioskId: "kiosk-lane-01",
                terminalId: "emv-term-01",
                environment: .prod
            ),
            onHostMetric: { metricName, attributes in
                // Forward PII-free metrics to your internal telemetry pipeline.
                _ = (metricName, attributes)
            }
        )
    }

    override func initialModuleName() -> String {
        "PosKioskApp"
    }

    override func bundleURL() -> URL? {
        #if DEBUG
        return URL(string: "http://localhost:8081/index.bundle?platform=ios&dev=true")
        #else
        return Bundle.main.url(forResource: "main", withExtension: "jsbundle")
        #endif
    }
}
#endif
