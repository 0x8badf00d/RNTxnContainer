#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif
#if canImport(KioskIOS)
import KioskIOS
#endif

/// Subclassable `UIApplicationDelegate` entry point for consuming React Native POS apps (PRD §7).
///
/// Consuming apps inherit from `KioskAppDelegate` and override `makeKioskHostConfig()`,
/// `initialModuleName()`, and `bundleURL()` to adopt the full two-tier Kiosk Session Isolation
/// Platform in a single sprint:
/// - Installs `KioskWindow` (touch, hardware keyboard, text input, and VoiceOver activity tracking)
/// - Wires `KioskShellAssembly`, `KioskRCTHostManager`, and `KioskHostBridge`
/// - Installs `KioskNetworkHook`, `KioskFatalErrorBridge`, and `KioskFabricTextInputHook`
/// - Blocks 3rd-party keyboard extensions (`shouldAllowExtensionPointIdentifier`)
/// - Manages background/app-switcher privacy shield, foreground shift sync, and APNs silent push tickles.
@available(iOS 16.0, *)
@MainActor
open class KioskAppDelegate: UIResponder, UIApplicationDelegate {
    public var window: UIWindow?

    public private(set) var kioskWindow: KioskWindow?
    public private(set) var runtimeHostManager: KioskRCTHostManager?
    public private(set) var assembly: KioskShellAssembly?

    // MARK: - Subclass Hooks

    /// Override in your POS `AppDelegate` to provide the validated `KioskHostConfig`.
    open func makeKioskHostConfig() -> KioskHostConfig {
        fatalError("Subclasses of KioskAppDelegate must override makeKioskHostConfig()")
    }

    /// React Native root module name registered via `AppRegistry.registerComponent(...)`.
    open func initialModuleName() -> String {
        "KioskApp"
    }

    /// URL of the Metro dev server bundle (Debug) or pre-packaged `main.jsbundle` (Release).
    open func bundleURL() -> URL? {
        Bundle.main.url(forResource: "main", withExtension: "jsbundle")
    }

    /// Optional Airship SDK adapter client (defaults to `NoOpAirshipSDKClient`).
    open func makeAirshipSDKClient() -> any KioskAirshipSDKClient {
        NoOpAirshipSDKClient()
    }

    /// Optional Airship configuration (`isChannelCaptureEnabled` is always forced `false`).
    open func makeAirshipConfiguration() -> KioskAirshipConfiguration? {
        nil
    }

    /// Optional custom OAuth/SSO presenter. Defaults to `KioskASWebAuthSessionController`
    /// configured with `config.pfed.prefersEphemeralWebBrowserSession`.
    open func makeAuthPresenter(
        config: KioskHostConfig,
        window: UIWindow
    ) -> (any OAuthWebViewPresenter)? {
        nil
    }

    // MARK: - UIApplicationDelegate

    open func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        _ = application

        let config = makeKioskHostConfig()
        let window = KioskWindow(frame: UIScreen.main.bounds) {
            KioskHost.notifyActivity()
        }
        self.kioskWindow = window
        self.window = window

        let stringLaunchOptions: [String: Any]? = launchOptions?.reduce(into: [:]) { partial, pair in
            partial[pair.key.rawValue] = pair.value
        }

        let hostManager = KioskRCTHostManager(
            window: window,
            moduleName: initialModuleName(),
            bundleURLProvider: { [weak self] in
                MainActor.assumeIsolated {
                    self?.bundleURL()
                }
            },
            launchOptions: stringLaunchOptions
        )
        self.runtimeHostManager = hostManager

        do {
            let shellAssembly = try KioskShellAssembly(
                config: config,
                runtimeHost: hostManager,
                authPresenter: makeAuthPresenter(config: config, window: window),
                windowProvider: { [weak window] in
                    window
                },
                airshipClient: makeAirshipSDKClient(),
                airshipConfiguration: makeAirshipConfiguration()
            )
            hostManager.attachShellViewControllers(
                loginViewController: shellAssembly.loginViewController,
                laneClosedViewController: shellAssembly.laneClosedViewController
            )
            self.assembly = shellAssembly

            KioskHostBridge.shared.bind(assembly: shellAssembly)
            KioskNetworkHook.install()
            KioskFatalErrorBridge.install()
            KioskFabricTextInputHook.install()

            window.rootViewController = shellAssembly.loginViewController
            window.makeKeyAndVisible()

            Task {
                _ = await shellAssembly.start()
            }
            return true
        } catch {
            fatalError("Invalid KioskHostConfig: \(error)")
        }
    }

    /// Blocks 3rd-party keyboard extensions to prevent keylogging / predictive learning (PRD §4 FR-7).
    open func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool {
        if extensionPointIdentifier == .keyboard {
            return false
        }
        return true
    }

    open func applicationWillResignActive(_ application: UIApplication) {
        _ = application
        assembly?.sanitizer.showPrivacyShield()
    }

    open func applicationDidBecomeActive(_ application: UIApplication) {
        _ = application
        assembly?.sanitizer.hidePrivacyShield()
    }

    open func applicationWillEnterForeground(_ application: UIApplication) {
        _ = application
        guard let assembly else { return }
        Task {
            await assembly.shiftSyncCoordinator.triggerCheck(.foreground)
        }
    }

    open func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        _ = application
        let result = assembly?.airship.handleRemoteNotification(userInfo: userInfo) ?? .noData
        completionHandler(result)
    }
}
#endif
