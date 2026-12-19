#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskIOS)
import KioskIOS
#endif

/// `CustomerRuntimeHost` implementation orchestrating ephemeral Bridgeless `RCTHost` +
/// `RCTFabricSurface` instances via `KioskRCTHostAdapter`, while presenting the strictly 2
/// native shell view controllers (`KioskLoginViewController` and `KioskLaneClosedViewController`).
@available(iOS 16.0, *)
public final class KioskRCTHostManager: CustomerRuntimeHost, @unchecked Sendable {
    private let window: KioskWindow
    private let moduleName: String
    private let bundleURLProvider: @Sendable () -> URL?
    private let launchOptions: [String: Any]?

    @MainActor
    private weak var loginViewController: KioskLoginViewController?

    @MainActor
    private weak var laneClosedViewController: KioskLaneClosedViewController?

    @MainActor
    private var activeAdapters: [String: KioskRCTHostAdapter] = [:]

    @MainActor
    private var mountedSessionId: String?

    @MainActor
    private var privacyMaskView: UIView?

    @MainActor
    public init(
        window: KioskWindow,
        moduleName: String,
        bundleURLProvider: @escaping @Sendable () -> URL?,
        launchOptions: [String: Any]? = nil
    ) {
        self.window = window
        self.moduleName = moduleName
        self.bundleURLProvider = bundleURLProvider
        self.launchOptions = launchOptions
    }

    /// Connects the two native shell view controllers created by `KioskShellAssembly`.
    @MainActor
    public func attachShellViewControllers(
        loginViewController: KioskLoginViewController,
        laneClosedViewController: KioskLaneClosedViewController
    ) {
        self.loginViewController = loginViewController
        self.laneClosedViewController = laneClosedViewController
    }

    // MARK: - CustomerRuntimeHost

    @MainActor
    public func preboot(sessionId: String) async throws {
        if activeAdapters[sessionId] != nil {
            return
        }
        let adapter = KioskRCTHostAdapter(
            sessionId: sessionId,
            moduleName: moduleName,
            bundleURL: bundleURLProvider(),
            launchOptions: launchOptions
        )
        _ = adapter.startPrebootSurface()
        activeAdapters[sessionId] = adapter
    }

    @MainActor
    public func mountReadySurface(sessionId: String) {
        guard let adapter = activeAdapters[sessionId],
              let surfaceView = adapter.surfaceView ?? adapter.startPrebootSurface()
        else {
            return
        }

        let containerVC = UIViewController()
        containerVC.view.backgroundColor = .systemBackground
        surfaceView.frame = containerVC.view.bounds
        surfaceView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        containerVC.view.addSubview(surfaceView)

        KioskFabricTextInputHook.sanitizeViewHierarchy(surfaceView)
        window.rootViewController = containerVC
        mountedSessionId = sessionId
        removePrivacyMask()
    }

    @MainActor
    public func maskCustomerView() {
        window.endEditing(true)
        guard privacyMaskView == nil else { return }
        let mask = UIView(frame: window.bounds)
        mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mask.backgroundColor = .systemBackground
        mask.isUserInteractionEnabled = true
        window.addSubview(mask)
        privacyMaskView = mask
    }

    @MainActor
    public func teardownNonBlocking(sessionId: String, reason: String) {
        _ = reason
        guard let adapter = activeAdapters.removeValue(forKey: sessionId) else {
            return
        }

        // PRD §5.3 deterministic order: stop RCTFabricSurface on the main thread BEFORE
        // handing the retiring RCTHost to the non-blocking RetiringHostReaper.
        adapter.stopSurfaceOnMainThread()
        adapter.retireNonBlocking()

        if mountedSessionId == sessionId {
            mountedSessionId = nil
        }
    }

    @MainActor
    public func showLoginScreen(errorMessage: String?) {
        retireAllAdaptersNonBlocking()
        if let loginVC = loginViewController {
            loginVC.setLoading(false)
            loginVC.updateErrorMessage(errorMessage)
            window.rootViewController = loginVC
        }
        removePrivacyMask()
    }

    @MainActor
    public func showLaneClosedScreen(reason: String) {
        retireAllAdaptersNonBlocking()
        if let laneClosedVC = laneClosedViewController {
            laneClosedVC.updateReason(reason)
            window.rootViewController = laneClosedVC
        }
        removePrivacyMask()
    }

    // MARK: - Helpers

    @MainActor
    private func retireAllAdaptersNonBlocking() {
        let adapters = activeAdapters
        activeAdapters.removeAll()
        mountedSessionId = nil
        for (_, adapter) in adapters {
            adapter.stopSurfaceOnMainThread()
            adapter.retireNonBlocking()
        }
    }

    @MainActor
    private func removePrivacyMask() {
        privacyMaskView?.removeFromSuperview()
        privacyMaskView = nil
    }
}
#endif
