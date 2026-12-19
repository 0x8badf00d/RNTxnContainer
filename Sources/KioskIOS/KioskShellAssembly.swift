#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskAuth)
import KioskAuth
#endif
#if canImport(KioskTimeclock)
import KioskTimeclock
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif
#if canImport(KioskVerification)
import KioskVerification
#endif

/// Composition root assembling the full Native iOS Kiosk Shell (Layer 1 core engines +
/// Layer 2 `KioskIOS` platform adapters) for consumption by `KioskAppDelegate` (Layer 3).
@available(iOS 16.0, *)
public final class KioskShellAssembly: @unchecked Sendable {
    public static let defaultCrashStoreSuiteName = "com.internal.kioskhost.crashbreaker"

    public let config: KioskHostConfig
    public let clock: any MonotonicClock
    public let telemetry: any KioskTelemetrySink
    public let logger: KioskLogger

    public let tokenStore: KeychainTokenStore
    public let crashStore: UserDefaultsCrashRecordStore
    public let authPresenter: any OAuthWebViewPresenter
    public let airship: KioskAirshipAdapter
    public let textInputSanitizer: KioskTextInputSanitizer
    public let sanitizer: KioskOSSanitizer
    public let sessionProvider: KioskNetworkingSessionProvider

    public let requestRegistry: SessionRequestRegistry
    public let authController: AssociateAuthController
    public let timeclockClient: TimeclockHTTPClient
    public let networkEngine: CustomerNetworkPolicyEngine
    public let lifecycleController: KioskLifecycleController
    public let shiftSyncCoordinator: ShiftSyncCoordinator
    public let bootSweepCoordinator: BootSweepCoordinator
    public let crashBreaker: CrashCircuitBreaker
    public let sandboxInspector: KioskFilesystemSandboxInspector
    public let sandboxVerifier: SandboxSnapshotVerifier

    public let loginViewController: KioskLoginViewController
    public let laneClosedViewController: KioskLaneClosedViewController

    private let runtimeHost: any CustomerRuntimeHost
    private let foregroundObserverBox = LockedBox<(any KioskCancellable)?>(nil)

    @MainActor
    public init(
        config: KioskHostConfig,
        runtimeHost: any CustomerRuntimeHost,
        authPresenter: (any OAuthWebViewPresenter)? = nil,
        windowProvider: @escaping KioskOSSanitizer.WindowProvider = {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
        },
        clock: any MonotonicClock = SystemMonotonicClock(mode: .systemUptime),
        airshipClient: any KioskAirshipSDKClient = NoOpAirshipSDKClient(),
        airshipConfiguration: KioskAirshipConfiguration? = nil,
        keychainService: String = KeychainTokenStore.defaultService,
        crashStoreSuiteName: String = KioskShellAssembly.defaultCrashStoreSuiteName,
        extraSandboxExcludedSubpaths: Set<String> = []
    ) throws {
        try config.validate()

        self.config = config
        self.runtimeHost = runtimeHost
        self.clock = clock

        let rootLogger = KioskLogger(category: "KioskHost", clock: clock)
        self.logger = rootLogger

        let resolvedTelemetry: any KioskTelemetrySink = config.onHostMetric != nil
            ? KioskMetricDispatcher(config: config, logger: rootLogger)
            : NoOpTelemetrySink()
        self.telemetry = resolvedTelemetry

        let tokenStore = KeychainTokenStore(service: keychainService)
        self.tokenStore = tokenStore

        let crashStore = UserDefaultsCrashRecordStore(suiteName: crashStoreSuiteName)
        self.crashStore = crashStore

        let resolvedAuthPresenter: any OAuthWebViewPresenter = authPresenter ?? KioskASWebAuthSessionController(
            presentationAnchorProvider: windowProvider,
            prefersEphemeralWebBrowserSession: config.pfed.prefersEphemeralWebBrowserSession,
            logger: rootLogger.scoped(category: "KioskIOS.ASWebAuthSession")
        )
        self.authPresenter = resolvedAuthPresenter

        let airshipAdapter = KioskAirshipAdapter(
            client: airshipClient,
            configuration: airshipConfiguration,
            logger: rootLogger.scoped(category: "KioskIOS.Airship")
        )
        self.airship = airshipAdapter

        let textSanitizer = KioskTextInputSanitizer()
        self.textInputSanitizer = textSanitizer

        let osSanitizer = KioskOSSanitizer(
            textInputSanitizer: textSanitizer,
            windowProvider: windowProvider,
            logger: rootLogger.scoped(category: "KioskIOS.OSSanitizer")
        )
        self.sanitizer = osSanitizer

        let allowInsecureHTTP = config.device.environment == .dev
        let sessionProvider = KioskNetworkingSessionProvider(
            networkConfig: config.network,
            allowInsecureHTTP: allowInsecureHTTP
        )
        self.sessionProvider = sessionProvider

        let authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: sessionProvider.shellTransport,
            webViewPresenter: resolvedAuthPresenter,
            airship: airshipAdapter,
            clock: clock,
            telemetry: resolvedTelemetry,
            logger: rootLogger.scoped(category: "KioskAuth.Controller")
        )
        self.authController = authController

        let timeclockClient = TimeclockHTTPClient(
            config: config.timeclock,
            transport: sessionProvider.shellTransport,
            logger: rootLogger.scoped(category: "KioskTimeclock.HTTP")
        )
        self.timeclockClient = timeclockClient

        let requestRegistry = SessionRequestRegistry()
        self.requestRegistry = requestRegistry

        let networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: sessionProvider.customerTransport,
            tokenProvider: authController,
            associateStateHeaderProvider: nil,
            telemetry: resolvedTelemetry,
            requestRegistry: requestRegistry,
            allowInsecureHTTP: allowInsecureHTTP
        )
        self.networkEngine = networkEngine

        let lifecycleController = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: osSanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: resolvedTelemetry
        )
        self.lifecycleController = lifecycleController

        let shiftSyncCoordinator = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airshipAdapter,
            clock: clock,
            delegate: lifecycleController,
            telemetry: resolvedTelemetry,
            logger: rootLogger.scoped(category: "KioskTimeclock.ShiftSync")
        )
        self.shiftSyncCoordinator = shiftSyncCoordinator

        let bootSweepCoordinator = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: osSanitizer,
            transport: sessionProvider.shellTransport,
            airship: airshipAdapter,
            telemetry: resolvedTelemetry
        )
        self.bootSweepCoordinator = bootSweepCoordinator

        let crashBreaker = CrashCircuitBreaker(
            config: config.customerSession,
            store: crashStore,
            clock: clock,
            telemetry: resolvedTelemetry
        )
        self.crashBreaker = crashBreaker

        let sandboxInspector = KioskFilesystemSandboxInspector(
            tokenStore: tokenStore,
            managedSessionsProvider: { [sessionProvider] in
                sessionProvider.managedSessions
            },
            managedCachesProvider: { [sessionProvider] in
                [sessionProvider.publicCDNCache]
            }
        )
        self.sandboxInspector = sandboxInspector

        var excludedSubpaths: Set<String> = [
            sessionProvider.publicCDNCacheSubpath,
            "Library/Preferences",
        ]
        excludedSubpaths.formUnion(extraSandboxExcludedSubpaths)

        self.sandboxVerifier = SandboxSnapshotVerifier(
            inspector: sandboxInspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: excludedSubpaths
        )

        self.loginViewController = KioskLoginViewController(deviceConfig: config.device)
        self.laneClosedViewController = KioskLaneClosedViewController()

        // Bind global lifecycle bridge and defense-in-depth URLProtocol configuration.
        KioskHost.bind(lifecycleController)
        KioskURLProtocol.configure(
            policyEngine: networkEngine,
            allowlistPolicy: sessionProvider.allowlistPolicy,
            maxRetryBodyBytes: config.network.maxRetryBodyBytes
        )

        wireNativeScreenCallbacks()
    }

    deinit {
        foregroundObserverBox.exchange(nil)?.cancel()
    }

    /// Performs asynchronous boot wiring, installs OS input sanitization, runs the Boot Token Sweep,
    /// and routes to either `LANE_CLOSED` (if Crash Circuit Breaker is tripped) or the Login screen.
    @discardableResult
    public func start() async -> BootSweepResult {
        await authController.setInvalidGrantHandler { [weak lifecycleController] in
            await lifecycleController?.handleUnrecoverableAuthFailure()
        }

        await sanitizer.installGlobalInputSanitization()

        let foregroundToken = airship.observeForegroundWakeups { [weak shiftSync = self.shiftSyncCoordinator] in
            guard let shiftSync else { return }
            Task {
                await shiftSync.triggerCheck(.foreground)
            }
        }
        foregroundObserverBox.exchange(foregroundToken)?.cancel()

        let sweepResult = await bootSweepCoordinator.performBootSweep()

        let isLaneClosed = await lifecycleController.evaluateBootCrashBreaker(
            reason: "crash_circuit_breaker_tripped"
        )
        if !isLaneClosed {
            await runtimeHost.showLoginScreen(errorMessage: nil)
        }

        return sweepResult
    }

    /// Executes interactive associate login, verifies active shift status immediately via Timeclock,
    /// and starts periodic shift synchronization only when the associate is clocked in.
    public func performAssociateSignIn() async throws {
        await MainActor.run {
            loginViewController.updateErrorMessage(nil)
            loginViewController.setLoading(true)
        }

        do {
            try await lifecycleController.startAssociateLogin()
            if let profile = lifecycleController.currentSnapshot.activeProfile {
                let initialStatus: ShiftStatus
                do {
                    initialStatus = try await shiftSyncCoordinator.verifyShiftImmediately()
                } catch {
                    if lifecycleController.currentSnapshot.activeProfile != nil {
                        await lifecycleController.requestAssociateLogout()
                    }
                    throw error
                }

                guard initialStatus == .clockedIn else {
                    await lifecycleController.requestAssociateLogout()
                    throw KioskAuthError.notClockedIn
                }

                await shiftSyncCoordinator.start(for: profile)
            }
            await MainActor.run {
                loginViewController.setLoading(false)
            }
        } catch {
            await MainActor.run {
                loginViewController.setLoading(false)
                loginViewController.updateErrorMessage(error.localizedDescription)
            }
            throw error
        }
    }

    /// Stops shift synchronization and triggers graceful/immediate associate logout.
    public func performAssociateLogout() async {
        await shiftSyncCoordinator.stop()
        await lifecycleController.requestAssociateLogout()
    }

    @MainActor
    private func wireNativeScreenCallbacks() {
        loginViewController.onSignInTapped = { [weak self] in
            guard let self else { return }
            Task {
                _ = try? await self.performAssociateSignIn()
            }
        }

        laneClosedViewController.onAssociateRecoveryTapped = { [weak self] in
            guard let self else { return }
            Task {
                await self.lifecycleController.recoverFromLaneClosed()
            }
        }

        laneClosedViewController.onLogoutTapped = { [weak self] in
            guard let self else { return }
            Task {
                await self.performAssociateLogout()
            }
        }
    }
}
#endif
