# Integrate an existing React Native app with `@internal/kiosk-host`

Follow this guide to move an existing React Native iOS app onto `@internal/kiosk-host`. The container isolates associate sessions from customer sessions using standard iOS SSO (`ASWebAuthenticationSession`), split networking, pre-booted Bridgeless `RCTHost` lifecycles, and in-memory storage shims.

## Prerequisites

Confirm your app and workstation meet these requirements before you start:

- React Native `0.76.0` or later with the New Architecture enabled (Bridgeless `RCTHost`, Fabric, TurboModules, and Hermes)
- React `18.2.0` or later
- iOS deployment target `16.0` or later
- Xcode `16` or later with Swift `6.0`
- Node.js `20.0.0` or later (`22` recommended) and CocoaPods

## 1. Audit the existing app

Complete these checks in your React Native repository before installing the package:

1. Locate all OAuth login screens, token storage, and `Authorization: Bearer` interceptors in JavaScript or TypeScript. You will delete them in Step 6 because the native shell manages tokens and injects headers on `allowedInternalDomains`.
2. Check for any imports of `react-native-webview`. Remove them before enabling Metro guardrails because `withKioskHost` fails the bundle when any module imports `react-native-webview`.
3. Review every call to `@react-native-async-storage/async-storage` and `react-native-mmkv`. After integration, both libraries write only to an in-memory `Map` that resets between customer sessions. Move any device-level configuration to `KioskHostConfig` instead of local storage.
4. Confirm your `ios/Podfile` enables the New Architecture and targets iOS `16.0` or later.

## 2. Install the package and CocoaPods

Run these commands from the root of your React Native app:

```bash
npm install /path/to/RNTxnContainer
cd ios
RCT_NEW_ARCH_ENABLED=1 pod install
cd ..
```

Replace `/path/to/RNTxnContainer` with your internal npm registry spec (`@internal/kiosk-host`) if you publish the package to a registry. React Native autolinking reads `react-native.config.js` and links `KioskHost.podspec`, which adds `AuthenticationServices`, `Security`, `AVFoundation`, `CryptoKit`, and the `KioskHostPrivacy` manifest bundle.

## 3. Register the OAuth redirect scheme in `Info.plist`

Standard iOS SSO uses `ASWebAuthenticationSession` to return the authorization code to your app through a custom URL scheme.

Add your redirect URI scheme to `ios/<YourApp>/Info.plist` under `CFBundleURLTypes`:

```xml
<key>CFBundleURLTypes</key>
<array>
	<dict>
		<key>CFBundleURLName</key>
		<string>com.example.poskiosk.oauth</string>
		<key>CFBundleURLSchemes</key>
		<array>
			<string>poskiosk</string>
		</array>
	</dict>
</array>
```

The scheme in `CFBundleURLSchemes` must match the scheme in `pfed.redirectUri` (for example, `poskiosk://oauth/callback`).

## 4. Subclass `KioskAppDelegate`

Replace your root `UIApplicationDelegate` with a subclass of `KioskAppDelegate`. Override `makeKioskHostConfig()`, `initialModuleName()`, and `bundleURL()`. See [PosKioskAppDelegate.swift](../examples/PosKioskAppDelegate.swift) for a complete file.

### Configure PingFederate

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
				allowedInternalDomains: [
					"api.pos.internal.example.com",
					"checkout.pos.internal.example.com"
				],
				allowedPublicAssetDomains: [
					"cdn.assets.example.com"
				]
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

	override func initialModuleName() -> String {
		"YourExistingAppModuleName"
	}

	override func bundleURL() -> URL? {
		#if DEBUG
		return URL(string: "http://localhost:8081/index.bundle?platform=ios&dev=true")
		#else
		return Bundle.main.url(forResource: "main", withExtension: "jsbundle")
		#endif
	}
}
```

### Configure Okta

`KioskHostConfig.PFedConfig` uses standard OAuth 2.0 Authorization Code with `S256` PKCE. To use Okta, supply your Okta authorization server endpoints:

```swift
pfed: .init(
	issuerUrl: URL(string: "https://your-org.okta.com/oauth2/default")!,
	authorizationEndpoint: URL(string: "https://your-org.okta.com/oauth2/default/v1/authorize")!,
	tokenEndpoint: URL(string: "https://your-org.okta.com/oauth2/default/v1/token")!,
	revocationEndpoint: URL(string: "https://your-org.okta.com/oauth2/default/v1/revoke")!,
	clientId: "0oa1234567890abcdef",
	redirectUri: URL(string: "poskiosk://oauth/callback")!,
	scopes: ["openid", "profile", "offline_access"],
	prefersEphemeralWebBrowserSession: false
)
```

### Control Safari SSO session sharing

- Keep `prefersEphemeralWebBrowserSession: false` (the default) to share system Safari cookies and Apple Enterprise SSO sessions across apps on the device.
- Set `prefersEphemeralWebBrowserSession: true` on shared kiosks when you want zero shared browser cookies between associate shifts.
- Override `makeAuthPresenter(config:window:)` on `KioskAppDelegate` if your app uses a custom native SSO SDK that conforms to `OAuthWebViewPresenter`.

### Optional Airship shift push integration

If you use Airship silent pushes to trigger shift checks, override `makeAirshipSDKClient()` and `makeAirshipConfiguration()` on `KioskAppDelegate`. `KioskAirshipAdapter` forces `isChannelCaptureEnabled = false` so Airship never writes channel identifiers to the clipboard.

## 5. Wrap `metro.config.js` with `withKioskHost`

Update `metro.config.js` at your app root (see [examples/metro.config.js](../examples/metro.config.js)):

```js
const { getDefaultConfig } = require('@react-native/metro-config');
const { withKioskHost } = require('@internal/kiosk-host/metro');

module.exports = withKioskHost(getDefaultConfig(__dirname));
```

`withKioskHost` applies three build-time rules:

1. Aliases `@react-native-async-storage/async-storage` to `@internal/kiosk-host/memory-storage/async-storage`.
2. Aliases `react-native-mmkv` to `@internal/kiosk-host/memory-storage/mmkv` (compatible with v3 and v4).
3. Throws a build error if any module imports `react-native-webview`.

## 6. Update JavaScript and TypeScript entry code

1. Delete your legacy JS OAuth login screens, refresh-token logic, and `Authorization: Bearer` interceptors on `fetch` or `axios`. The native shell injects `Authorization` and `X-Kiosk-Associate-State` automatically on `allowedInternalDomains`, strips auth headers on cross-host `3xx` redirects, and runs single-flight `401` token refreshes.
2. Call `installKioskErrorGuards()` once in your root entry file (`index.js` or `index.ts`) before registering your root component.
3. Read associate and device metadata synchronously through the TurboModule facades, and call `KioskSession.endSession(...)` when a customer finishes or cancels:

```ts
import { AppRegistry } from 'react-native';
import {
	KioskAssociate,
	KioskConfig,
	KioskSession,
	installKioskErrorGuards,
} from '@internal/kiosk-host';
import App from './src/App';

installKioskErrorGuards();

AppRegistry.registerComponent('YourExistingAppModuleName', () => App);
```

Inside your React components or services:

```ts
import { KioskAssociate, KioskConfig, KioskSession } from '@internal/kiosk-host';

const associate = KioskAssociate.getAssociateProfile();
const device = KioskConfig.getDeviceConfig();
const sessionId = KioskSession.sessionId;

function finishCheckout() {
	KioskSession.endSession('COMPLETED');
}

function cancelCheckout() {
	KioskSession.endSession('CANCELED');
}
```

Your root component mounts in the pre-booted `READY` state while the idle timer stays paused. The first touch, keyboard press, text change, or VoiceOver focus transitions the container to `ACTIVE` with zero reload delay.

## 7. Connect hardware peripherals

If your app drives EMV PIN pads, barcode scanners, or receipt printers, guard critical hardware flows against mid-transaction teardown.

From JavaScript or TypeScript:

```ts
KioskSession.setHoldTeardown(true); // Non-extendable 90-second watchdog
try {
	await runEmvCardPrompt();
} finally {
	KioskSession.setHoldTeardown(false);
}
```

From native Swift peripheral modules:

```swift
KioskHost.setHoldTeardown(true)
let teardownSubscription = KioskHost.addTeardownListener {
	emvTerminal.abortTransactionAndFlushBreadcrumbs()
}

// Reset the idle timer when a hardware scanner reads a barcode:
KioskHost.notifyActivity()
```

Keep a reference to `teardownSubscription` for the lifetime of the listener, and call `teardownSubscription.cancel()` when unloading the peripheral module.

## 8. Add the CI lockfile guardrail

Add this command to your CI workflow to block forbidden persistence, cookie, and WebView pods from entering `ios/Podfile.lock`:

```bash
node node_modules/@internal/kiosk-host/scripts/check-kiosk-lockfile.mjs \
	--podfile-lock ios/Podfile.lock
```

## 9. Build, run, and verify

Start Metro and launch the app on an iOS Simulator:

```bash
npx react-native run-ios --simulator="iPad (10th generation)"
```

To deploy to a physical iPad or iPhone, open `ios/<YourApp>.xcworkspace` in Xcode, select your signing team, and run on the device.

Confirm these four behaviors before shipping:

1. **Associate sign-in.** Tap **Sign In** on the native login screen. Confirm `ASWebAuthenticationSession` opens your Okta or PingFederate login page, completes PKCE sign-in, and presents your React Native attract screen.
2. **Input hygiene.** Focus a `<TextInput>`. Confirm autocorrect, predictive text, inline predictions (iOS 17 and later), Writing Tools (iOS 18 and later), and third-party keyboard switching are disabled.
3. **Customer reset.** Copy text to the clipboard, trigger a slow API request, and call `KioskSession.endSession('CANCELED')`. Confirm the clipboard clears, the request cancels, and the next attract screen has a new `KioskSession.sessionId`.
4. **Privacy shield.** Open the iOS app switcher while a customer session is active. Confirm an opaque cover hides the screen immediately.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `ASWebAuthenticationSession` does not return to the app after login | Redirect URI scheme is missing from `Info.plist` or differs from `pfed.redirectUri` | Add the exact lowercase scheme to `CFBundleURLSchemes` in `Info.plist` |
| API request or `<Image>` fails with a blocked host error | Host is not in `network.allowedInternalDomains` or `network.allowedPublicAssetDomains` | Add the exact hostname (no wildcards) to the matching list in `makeKioskHostConfig()` |
| Metro fails with a `react-native-webview` error | A dependency or screen still imports `react-native-webview` | Remove the import and delete the WebView dependency |
| `pod install` fails or `KioskAppDelegate` does not compile | New Architecture is disabled or iOS deployment target is below `16.0` | Run `RCT_NEW_ARCH_ENABLED=1 pod install` and set `platform :ios, '16.0'` in `ios/Podfile` |
| CI fails on `check-kiosk-lockfile.mjs` | A forbidden persistence, cookie, or WebView pod was added to `ios/Podfile.lock` | Remove the forbidden pod and re-run `pod install` |
