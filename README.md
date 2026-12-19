# Native iOS Transaction Container (`@internal/kiosk-host`)

Drop-in iOS session isolation container for bringing existing React Native New Architecture apps (Bridgeless `RCTHost`, Fabric, TurboModules, and Hermes) onto shared retail POS kiosks. It enforces a two-tier Associate and Customer isolation boundary with standard iOS SSO (`ASWebAuthenticationSession`), split networking, pre-booted runtime resets, and in-memory storage shims.

## Documentation and references

| Document | Purpose |
|---|---|
| [Integration Guide](docs/INTEGRATION_GUIDE.md) | Step-by-step guide to integrate an existing React Native iOS app (Okta and PingFederate SSO, `Info.plist`, Metro, TurboModules, peripherals, troubleshooting) |
| [POS Retrofit Guide and Mac Runbook](docs/RETROFIT_GUIDE.md) | Sprint retrofit checklist and local Xcode and iOS Simulator smoke tests |
| [PRD and Feature Inventory](PROJECT.md#feature-inventory) | Product requirements mapping (`FEAT-01` through `FEAT-16`), SLOs, and milestone coverage |
| [Architecture and Interface Contracts](PROJECT.md#architecture) | 3-layer modular architecture, Swift protocols, TypeScript facades, and code layout |
| [Design Decisions](PROJECT.md#key-architectural-decisions-synthesized-from-step-0-survey) | Rationale for RFC 8252 `ASWebAuthenticationSession`, split `URLSession`s, zero-deadlock TurboModules, and Bridgeless teardown |
| [Test Infrastructure](TEST_INFRA.md) and [Verification Matrix](TEST_READY.md) | Opaque-box E2E test runner, tier coverage, and soak testing setup |

## Requirements

- React Native `0.76.0` or later with the New Architecture enabled
- React `18.2.0` or later
- iOS `16.0` or later
- Xcode `16` or later and Swift `6.0`
- Node.js `20.0.0` or later (`22` recommended) and CocoaPods

## Quick start: integrate your React Native app

For the complete migration walkthrough, Okta and PingFederate examples, Airship push hooks, and troubleshooting, read the [Integration Guide](docs/INTEGRATION_GUIDE.md).

### 1. Install the package and iOS pods

```bash
npm install /path/to/RNTxnContainer
cd ios
RCT_NEW_ARCH_ENABLED=1 pod install
cd ..
```

React Native autolinking reads `react-native.config.js` and links `KioskHost.podspec`.

### 2. Register your OAuth redirect scheme

Add the custom URL scheme from `pfed.redirectUri` (for example, `poskiosk`) to `CFBundleURLTypes` in `ios/<YourApp>/Info.plist` so `ASWebAuthenticationSession` can return the authorization callback to your app.

### 3. Subclass `KioskAppDelegate`

Replace your root `UIApplicationDelegate` with a subclass of `KioskAppDelegate` (full example in [examples/PosKioskAppDelegate.swift](examples/PosKioskAppDelegate.swift)):

```swift
import UIKit
import KioskHost

@main
final class PosKioskAppDelegate: KioskAppDelegate {
	override func makeKioskHostConfig() -> KioskHostConfig {
		KioskHostConfig(
			pfed: .init(
				issuerUrl: URL(string: "https://your-idp.example.com")!,
				authorizationEndpoint: URL(string: "https://your-idp.example.com/oauth2/authorize")!,
				tokenEndpoint: URL(string: "https://your-idp.example.com/oauth2/token")!,
				revocationEndpoint: URL(string: "https://your-idp.example.com/oauth2/revoke")!,
				clientId: "pos-kiosk-ios-public-pkce",
				redirectUri: URL(string: "poskiosk://oauth/callback")!,
				scopes: ["openid", "profile", "offline_access"],
				prefersEphemeralWebBrowserSession: false
			),
			timeclock: .init(
				statusEndpointUrl: URL(string: "https://timeclock.internal.example.com/v1/shift/status")!,
				deviceBindEndpointUrl: URL(string: "https://timeclock.internal.example.com/v1/device/bind")!
			),
			network: .init(
				allowedInternalDomains: ["api.pos.internal.example.com"],
				allowedPublicAssetDomains: ["cdn.assets.example.com"]
			),
			customerSession: .init(),
			device: .init(
				storeId: "store-0101",
				kioskId: "kiosk-lane-01",
				terminalId: "emv-term-01",
				environment: .prod
			)
		)
	}

	override func initialModuleName() -> String { "YourRNModuleName" }
}
```

Works with Okta, PingFederate, or any OIDC/OAuth 2.0 provider. Set `prefersEphemeralWebBrowserSession: true` if you want zero shared Safari cookies between associate shifts, or override `makeAuthPresenter(config:window:)` to plug in a custom SSO presenter.

### 4. Wrap Metro with `withKioskHost`

Update `metro.config.js` (see [examples/metro.config.js](examples/metro.config.js)):

```js
const { getDefaultConfig } = require('@react-native/metro-config');
const { withKioskHost } = require('@internal/kiosk-host/metro');

module.exports = withKioskHost(getDefaultConfig(__dirname));
```

This aliases `@react-native-async-storage/async-storage` and `react-native-mmkv` to ephemeral in-memory per-runtime `Map` shims and fails the bundle if any module imports `react-native-webview`.

### 5. Update JS/TS entry and adopt TurboModules

Remove legacy JS OAuth login screens, token storage, and `Authorization: Bearer` interceptors. Install error guards once in `index.js`, read metadata synchronously, and signal customer session completion:

```ts
import {
	KioskAssociate,
	KioskConfig,
	KioskSession,
	installKioskErrorGuards,
} from '@internal/kiosk-host';

installKioskErrorGuards();

const associate = KioskAssociate.getAssociateProfile();
const device = KioskConfig.getDeviceConfig();
const sessionId = KioskSession.sessionId;

KioskSession.endSession('COMPLETED'); // or 'CANCELED' | 'ERROR'
```

### 6. Wire peripherals and CI guardrails

- **Hardware peripherals:** Call `KioskSession.setHoldTeardown(true)` in JS or `KioskHost.setHoldTeardown(true)`, `KioskHost.addTeardownListener`, and `KioskHost.notifyActivity()` in native Swift during EMV PIN pad prompts or scanner events.
- **CI lockfile check:** Run `node node_modules/@internal/kiosk-host/scripts/check-kiosk-lockfile.mjs --podfile-lock ios/Podfile.lock` in CI to block forbidden persistence, cookie, and WebView pods.

## What the container provides

- **Standard iOS SSO:** `ASWebAuthenticationSession` (`AuthenticationServices`) with RFC 7636 `S256` PKCE, Keychain `ThisDeviceOnly` token storage, single-flight `401` refresh, and offline token revocation queue.
- **Two-tier session lifecycle:** Pre-booted Bridgeless `RCTHost` on your attract screen, 0ms `READY` to `ACTIVE` activation, monotonic idle timeout (with 2.5x VoiceOver multiplier), and non-blocking teardown between customers.
- **Split networking:** Exact-host allowlist, `NO_COOKIES`, automatic `Authorization: Bearer` and `X-Kiosk-Associate-State` injection on internal APIs, `3xx` cross-host auth stripping, `Cache-Control: no-store` on internal calls, and isolated disk `URLCache` for public asset CDNs.
- **Input and OS hygiene:** Disables autocorrect, spellcheck, smart punctuation, AutoFill, shortcut bar, iOS 17 inline predictions, iOS 18 Writing Tools, and third-party keyboards; wipes clipboard and stops TTS on reset; masks customer UI in the app switcher.
- **Crash recovery:** Forwards JS and native fatal errors to a reboot-safe 3-in-30s circuit breaker that presents a native Lane Closed screen with associate recovery.

## Architecture overview

See [PROJECT.md](PROJECT.md#architecture) for diagrams, interface contracts, and [Design Decisions](PROJECT.md#key-architectural-decisions-synthesized-from-step-0-survey).

| Layer | Modules and paths | Responsibility |
|---|---|---|
| **Layer 1: Pure Swift Core** (Linux and iOS SwiftPM) | `Sources/KioskCore`, `KioskAuth`, `KioskTimeclock`, `KioskNetworking`, `KioskLifecycle`, `KioskVerification` | `KioskHostConfig` validation, PKCE OAuth, single-flight `401` refresh, offline revocation queue, T&A shift sync and 15m monotonic offline fail-closed, exact-host allowlist and `SessionTag` cancellation, two-tier state machine, 90s hold watchdog, crash circuit breaker, `KioskHost` peripheral API, `SandboxSnapshotVerifier`. |
| **Layer 2: Native iOS Adapters** (`#if os(iOS) && canImport(UIKit)`) | `Sources/KioskIOS` | `KeychainTokenStore`, `KioskASWebAuthSessionController` (`ASWebAuthenticationSession`), 3-way split `URLSession`s and `KioskURLProtocol`, `KioskAirshipAdapter`, `KioskTextInputSanitizer`, `KioskOSSanitizer`, `KioskWindow`, `KioskLoginViewController`, `KioskLaneClosedViewController`, `KioskShellAssembly`. |
| **Layer 3: RN Bridgeless Bridge and JS/TS Package** | `ios/KioskReactNative`, `src/`, `KioskHost.podspec`, `react-native.config.js` | `KioskAppDelegate`, `KioskRCTHostManager`, `KioskRCTHostAdapter` and `RetiringHostReaper`, `KioskHTTPRequestHandler`, `KioskNetworkHook`, `KioskFatalErrorBridge`, `KioskFabricTextInputHook`, synchronous TurboModules (`RCTKioskAssociate`, `RCTKioskConfig`, `RCTKioskSession`), in-memory `AsyncStorage` and `MMKV` shims, `withKioskHost` Metro guardrail, CI lockfile check. |

## Examples

- [examples/PosKioskAppDelegate.swift](examples/PosKioskAppDelegate.swift): production-shaped `KioskAppDelegate` subclass.
- [examples/metro.config.js](examples/metro.config.js): Metro configuration wrapped with `withKioskHost`.
- [examples/KioskDemoApp](examples/KioskDemoApp): standalone Xcode demo exercising the native login, active session, and lane-closed views.

## Development and verification

```bash
# SwiftPM Debug and Release builds (zero warnings) and full unit, integration, and soak tests
swift build -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors
swift test

# Native iOS Simulator build (macOS with Xcode 16+)
xcodebuild build \
	-scheme KioskIOS \
	-destination 'generic/platform=iOS Simulator' \
	CODE_SIGNING_ALLOWED=NO

# Swift 6 parse check for iOS-only RN bridge and example delegate
swiftc -parse -swift-version 6 ios/KioskReactNative/*.swift examples/PosKioskAppDelegate.swift

# ObjC header and ObjC++20 ARC syntax verification (arm64-apple-ios16.0)
./scripts/verify-objc-syntax.sh

# CocoaPods Podspec validation
ruby scripts/verify-podspec.rb

# JS/TS typecheck, build, Jest suite, and CI lockfile check
npm ci
npm run typecheck
npm run build
npm test
node scripts/check-kiosk-lockfile.mjs --podfile-lock __tests__/fixtures/Podfile.clean.lock

# Unified opaque-box E2E suite (Tiers 1 to 4)
./e2e/run-e2e.sh --tier all
```

## License

See [LICENSE](LICENSE).
