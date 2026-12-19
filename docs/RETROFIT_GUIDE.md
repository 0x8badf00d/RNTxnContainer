# Native iOS POS Retrofit Guide (`@internal/kiosk-host`)

This guide walks a React Native POS engineering team through adopting the **Native iOS Transaction Container (`@internal/kiosk-host`)** in **<= 1 sprint** (PRD §7), plus a complete **Local Mac / Xcode / iOS Simulator & Physical Device Build & Test Runbook**.

---

## Step 1: Subclass `KioskAppDelegate` and Supply `KioskHostConfig`

Replace your POS app's root `UIApplicationDelegate` with a subclass of `KioskAppDelegate` (see [`examples/PosKioskAppDelegate.swift`](../examples/PosKioskAppDelegate.swift)).

```swift
import UIKit
import KioskHost

@main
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

    override func initialModuleName() -> String { "PosKioskApp" }
}
```

What `KioskAppDelegate` automatically wires for you:
- **Standard iOS SSO (`KioskASWebAuthSessionController`)**: uses `ASWebAuthenticationSession` (`AuthenticationServices`) for OAuth 2.0 + PKCE login with Okta, PingFederate, or any OIDC/OAuth 2.0 IdP. Configure `pfed.prefersEphemeralWebBrowserSession` (defaults to `false`) to control Safari SSO session sharing, or override `makeAuthPresenter(config:window:)` to inject a custom `OAuthWebViewPresenter`.
- **`KioskWindow`**: intercepts touches, hardware keyboard presses, text input changes, and VoiceOver focus to reset the monotonic 60s idle timer (2.5× = 150s when VoiceOver is enabled).
- **`KioskShellAssembly` & `KioskRCTHostManager`**: manages pre-booted Bridgeless `RCTHost` + `RCTFabricSurface` on `<AttractScreen/>`, 0ms `READY -> ACTIVE` activation, and deterministic non-blocking teardown.
- **`KioskNetworkHook` & `KioskHTTPRequestHandler`**: enforces exact-host allowlisting, `NO_COOKIES`, scoped `Authorization: Bearer` + `X-Kiosk-Associate-State` injection, `Cache-Control: no-store` on internal APIs, isolated public CDN disk `URLCache`, `3xx` cross-host auth stripping, and single-flight `401` refresh.
- **`KioskFabricTextInputHook` & `shouldAllowExtensionPointIdentifier`**: disables autocorrect/spellcheck/smart punctuation/AutoFill/shortcut bar/iOS 17 inline predictions/iOS 18 Writing Tools and blocks all 3rd-party keyboard extensions.
- **`KioskFatalErrorBridge`**: forwards fatal JS/native exceptions to the reboot-safe 3-in-30s `CrashCircuitBreaker`.

---

## Step 2: Enable the `withKioskHost` Metro Guardrail

Wrap your Metro config with `withKioskHost` (see [`examples/metro.config.js`](../examples/metro.config.js)):

```js
const { getDefaultConfig } = require('@react-native/metro-config');
const { withKioskHost } = require('@internal/kiosk-host/metro');

module.exports = withKioskHost(getDefaultConfig(__dirname));
```

`withKioskHost` wraps `resolver.resolveRequest` to:
1. Alias `@react-native-async-storage/async-storage` to `@internal/kiosk-host/memory-storage/async-storage` (ephemeral per-Hermes-runtime `Map` with zero disk I/O).
2. Alias `react-native-mmkv` to `@internal/kiosk-host/memory-storage/mmkv` (v3 + v4 compatible ephemeral `Map`).
3. Throw a hard build error if any module imports `react-native-webview`.

---

## Step 3: Remove Legacy JS Auth / Bearer Interceptors & Adopt Synchronous TurboModules

Delete legacy JS OAuth login screens, refresh-token storage, and `Authorization: Bearer` axios/`fetch` interceptors. The Native Shell injects `Authorization` and `X-Kiosk-Associate-State` automatically on `allowedInternalDomains`.

Install the JS crash guards once at app entry (`index.js`), and read associate/device metadata synchronously without tokens:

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

// Complete or cancel customer transaction:
KioskSession.endSession('COMPLETED'); // or 'CANCELED' | 'ERROR'
```

---

## Step 4: Wire Hardware Peripheral Safety Hooks (`setHoldTeardown` & `addTeardownListener`)

For EMV PIN pad prompts, barcode scanners, or receipt printers that span native hardware callbacks:

- **JS / TypeScript:**
  ```ts
  KioskSession.setHoldTeardown(true);  // Non-extendable 90s watchdog
  try {
    await runEmvCardPrompt();
  } finally {
    KioskSession.setHoldTeardown(false);
  }
  ```
- **Native Swift (`KioskHost`) / Objective-C (`KioskHostBridge`):**
  ```swift
  KioskHost.setHoldTeardown(true)
  let token = KioskHost.addTeardownListener {
      emvTerminal.abortTransactionAndFlushBreadcrumbs()
  }
  // When peripheral activity occurs (e.g. barcode scan):
  KioskHost.notifyActivity()
  ```

---

## Step 5: Add CI Lockfile Guardrail

Add `scripts/check-kiosk-lockfile.mjs` to your POS repository CI to fail builds if forbidden native persistence, cookie, or WebView pods are introduced into `ios/Podfile.lock`:

```bash
node node_modules/@internal/kiosk-host/scripts/check-kiosk-lockfile.mjs \
  --podfile-lock ios/Podfile.lock
```

---

## Local Mac / Xcode / iOS Simulator & Physical Device Runbook

Run the full verification and iOS build pipeline directly on your local macOS machine with Xcode installed:

### Prerequisites
- macOS 14+ with **Xcode 16+** (`xcode-select --install` and `xcodebuild -version`)
- **Node.js 22+** (`node -v`)
- **Ruby 3.2+** & **CocoaPods** (`gem install cocoapods cocoapods-core`)

### 1. Clone & Verify Pure Swift + JS + Podspec + E2E Suites
```bash
git clone https://github.com/0x8badf00d/RNTxnContainer.git
cd RNTxnContainer

# Build & run all Swift unit + PRD §7 integration + 1,000-cycle soak tests
swift build -Xswiftc -warnings-as-errors
swift test

# Build & test JS/TS package (@internal/kiosk-host)
npm ci
npm run typecheck
npm run build
npm test

# Validate KioskHost.podspec
ruby scripts/verify-podspec.rb

# Run the full opaque-box E2E suite (Tiers 1–4)
./e2e/run-e2e.sh --tier all
```

### 2. Build Native iOS Targets (`KioskIOS` & `KioskHost`) in Xcode for iOS Simulator
```bash
# Compile all UIKit / AuthenticationServices / Security / AVFoundation adapters for iOS Simulator
xcodebuild build \
  -scheme KioskIOS \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO

# Or open the Swift package directly in Xcode to run tests on an iOS Simulator:
open Package.swift
```

### 3. Integrate into a Local React Native New Architecture iOS App & Run on Simulator / Device
```bash
# Inside your React Native 0.76+ (Bridgeless / New Architecture) POS app:
npm install /path/to/RNTxnContainer

# Install CocoaPods with New Architecture enabled
cd ios
RCT_NEW_ARCH_ENABLED=1 pod install
cd ..

# Launch on iOS Simulator
npx react-native run-ios --simulator="iPad (10th generation)"

# Or open the workspace in Xcode to deploy to a physical iPad / iPhone (Guided Access / Single App Mode):
open ios/*.xcworkspace
```

### 4. On-Device Smoke Checklist (Physical iPad / Simulator)
1. **Associate Login:** Verify `KioskLoginViewController` opens standard iOS SSO (`ASWebAuthenticationSession`, compatible with Okta, PingFederate, or any OIDC IdP), honors `pfed.prefersEphemeralWebBrowserSession` (default `false`), completes PKCE login, and pre-boots `<AttractScreen/>`.
2. **Input Hygiene:** Tap any Fabric `<TextInput>` and confirm autocorrect bar, predictive text, inline predictions (iOS 17+), Writing Tools (iOS 18+), and 3rd-party keyboard globe switcher are all disabled.
3. **Dirty Customer Reset:** Copy text to clipboard, start a slow API call, tap cancel (`KioskSession.endSession('CANCELED')`), and confirm clipboard is cleared, request is canceled, and next `<AttractScreen/>` boots cleanly with a new `sessionId`.
4. **App Switcher Privacy Shield:** Swipe up to the app switcher and confirm the opaque privacy shield covers customer PII immediately.
