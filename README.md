# Native iOS Transaction Container (`@internal/kiosk-host`)

Production-grade **Native iOS Kiosk Session Isolation Platform (v3.0)** for React Native New Architecture (**Bridgeless `RCTHost` + Fabric + TurboModules + Hermes**), implementing a strict two-tier **Associate × Customer** isolation boundary for shared retail POS kiosks.

## Architecture Overview

| Layer | Modules / Paths | Responsibility |
|---|---|---|
| **Layer 1: Pure Swift Core** (Linux + iOS SwiftPM) | `Sources/KioskCore`, `KioskAuth`, `KioskTimeclock`, `KioskNetworking`, `KioskLifecycle`, `KioskVerification` | `KioskHostConfig` + validation, RFC 7636 PKCE OAuth, single-flight `401` refresh, max-1 offline revocation queue, 2s-coalesced T&A shift sync & 15m monotonic offline fail-closed, exact-host allowlist + `3xx` auth stripping + `SessionTag` cancellation, two-tier state machine, non-extendable 90s EMV hold watchdog, reboot-safe 3-in-30s crash circuit breaker, `KioskHost` peripheral API, `SandboxSnapshotVerifier`. |
| **Layer 2: Native iOS Platform Adapters** (`#if os(iOS) && canImport(UIKit)`) | `Sources/KioskIOS` | `KeychainTokenStore` (`ThisDeviceOnly`), standard iOS SSO via `KioskASWebAuthSessionController` (`ASWebAuthenticationSession` with configurable `prefersEphemeralWebBrowserSession`, default `false`), 3-way split `URLSession`s + `KioskURLProtocol`, `KioskAirshipAdapter` (`isChannelCaptureEnabled = false`), `KioskTextInputSanitizer` (8 traits + iOS 17/18) + `KioskOSSanitizer` (privacy shield, clipboard, TTS), `KioskWindow`, 2-screen native shell (`KioskLoginViewController`, `KioskLaneClosedViewController`), `KioskShellAssembly`. |
| **Layer 3: RN Bridgeless ObjC++ Bridge & JS/TS Package** | `ios/KioskReactNative`, `src/`, `KioskHost.podspec`, `react-native.config.js` | `KioskAppDelegate`, `KioskRCTHostManager`, `KioskRCTHostAdapter` + `RetiringHostReaper`, `KioskHTTPRequestHandler` (`handlerPriority = 10`), `KioskNetworkHook`, `KioskFatalErrorBridge`, `KioskFabricTextInputHook`, synchronous zero-deadlock TurboModules (`RCTKioskAssociate`, `RCTKioskConfig`, `RCTKioskSession` with `boundSessionId` fencing), in-memory `AsyncStorage` & `MMKV` (v3+v4) shims, `withKioskHost` Metro guardrail, CI lockfile check. |

## Verification Commands (Linux & macOS)

```bash
# 1. SwiftPM Debug + Release build (zero warnings) & full unit + integration + 1,000-cycle soak tests
swift build -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors
swift test

# 2. Swift 6 parse check for iOS-only React Native bridge & example delegate
swiftc -parse -swift-version 6 ios/KioskReactNative/*.swift examples/PosKioskAppDelegate.swift

# 3. Pure ObjC header & ObjC++20 ARC syntax verification (arm64-apple-ios16.0)
./scripts/verify-objc-syntax.sh

# 4. CocoaPods Podspec validation via cocoapods-core
ruby scripts/verify-podspec.rb

# 5. JS/TS package typecheck, build, Jest suite & CI lockfile check
npm ci
npm run typecheck
npm run build
npm test
node scripts/check-kiosk-lockfile.mjs --podfile-lock __tests__/fixtures/Podfile.clean.lock

# 6. Unified opaque-box E2E suite (Tiers 1–4)
./e2e/run-e2e.sh --tier all
```

## Local Mac / Xcode Quickstart

On a local macOS machine with Xcode 16+ installed:

```bash
# Build native iOS UIKit/AuthenticationServices/Security adapters for iOS Simulator
xcodebuild build \
  -scheme KioskIOS \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO

# Open in Xcode to run on iOS Simulator or physical iPad/iPhone
open Package.swift
```

## Documentation

- [Integration guide for existing apps](docs/INTEGRATION_GUIDE.md): end-to-end steps for adopting `@internal/kiosk-host` in an existing React Native iOS app, covering Okta and PingFederate SSO, `Info.plist`, Metro guardrails, JS and TS migration, peripherals, and troubleshooting.
- [POS retrofit guide and local Mac runbook](docs/RETROFIT_GUIDE.md): quickstart checklist and local Xcode and iOS Simulator verification steps.
