#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
import WebKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Disposable in-process `WKWebView` OAuth 2.0 + PKCE presenter conforming to ``OAuthWebViewPresenter``.
///
/// Designed for Guided Access / Single App Mode where out-of-process authentication sheets are
/// blocked or leave shared Safari state behind:
/// - Always uses `WKWebsiteDataStore.nonPersistent()` (zero persistent cookies or storage).
/// - Enforces strict navigation allowlisting (`https` + exact `allowedHosts` match, or `redirectScheme` callback).
/// - Blocks all popups / new windows (`WKUIDelegate` returns `nil`, `targetFrame == nil` is cancelled).
/// - Unconditionally tears down and deallocates the `WKWebView` before returning or throwing.
@available(iOS 16.0, *)
@MainActor
public final class KioskWKWebViewAuthController: NSObject, OAuthWebViewPresenter {
    public typealias PresentingViewControllerProvider = @MainActor @Sendable () -> UIViewController?

    private struct ActiveSession {
        let allowedHosts: Set<String>
        let redirectScheme: String
        let continuation: CheckedContinuation<URL, any Error>
        var webView: WKWebView?
        var presentedController: UIViewController?
    }

    private let presentingViewControllerProvider: PresentingViewControllerProvider
    private let logger: KioskLogger
    private var activeSession: ActiveSession?

    public init(
        presentingViewControllerProvider: @escaping PresentingViewControllerProvider,
        logger: KioskLogger = KioskLogger(category: "KioskIOS.WKWebViewAuth")
    ) {
        self.presentingViewControllerProvider = presentingViewControllerProvider
        self.logger = logger
        super.init()
    }

    @MainActor
    public func authenticate(
        authorizeURL: URL,
        allowedHosts: Set<String>,
        redirectScheme: String
    ) async throws -> URL {
        guard activeSession == nil else {
            throw KioskAuthError.loginAlreadyInProgress
        }

        let normalizedHosts = Set(allowedHosts.map { $0.lowercased() })
        let normalizedScheme = redirectScheme.lowercased()

        guard isAllowedNavigationURL(
            authorizeURL,
            allowedHosts: normalizedHosts,
            redirectScheme: normalizedScheme
        ) else {
            throw KioskAuthError.disallowedNavigation(host: authorizeURL.host)
        }

        guard let presenter = presentingViewControllerProvider() else {
            throw KioskAuthError.webViewPresentationFailed(
                reason: "No presenting UIViewController available for associate sign-in."
            )
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = WKWebsiteDataStore.nonPersistent()
                configuration.preferences.javaScriptCanOpenWindowsAutomatically = false

                let webView = WKWebView(frame: .zero, configuration: configuration)
                webView.translatesAutoresizingMaskIntoConstraints = false
                webView.navigationDelegate = self
                webView.uiDelegate = self
                webView.allowsBackForwardNavigationGestures = false

                let containerVC = UIViewController()
                containerVC.title = "Associate Sign In"
                containerVC.view.backgroundColor = .systemBackground
                containerVC.view.addSubview(webView)
                NSLayoutConstraint.activate([
                    webView.topAnchor.constraint(equalTo: containerVC.view.safeAreaLayoutGuide.topAnchor),
                    webView.leadingAnchor.constraint(equalTo: containerVC.view.leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: containerVC.view.trailingAnchor),
                    webView.bottomAnchor.constraint(equalTo: containerVC.view.bottomAnchor),
                ])

                containerVC.navigationItem.leftBarButtonItem = UIBarButtonItem(
                    barButtonSystemItem: .cancel,
                    target: self,
                    action: #selector(handleCancelTapped)
                )

                let navController = UINavigationController(rootViewController: containerVC)
                navController.modalPresentationStyle = .fullScreen
                navController.isModalInPresentation = true

                self.activeSession = ActiveSession(
                    allowedHosts: normalizedHosts,
                    redirectScheme: normalizedScheme,
                    continuation: continuation,
                    webView: webView,
                    presentedController: navController
                )

                presenter.present(navController, animated: false) { [weak self, weak webView] in
                    guard let self, let webView, self.activeSession?.webView === webView else {
                        return
                    }
                    var request = URLRequest(
                        url: authorizeURL,
                        cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                        timeoutInterval: 30
                    )
                    request.httpShouldHandleCookies = false
                    webView.load(request)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishSession(with: .failure(KioskAuthError.cancelled))
            }
        }
    }

    // MARK: - Actions & Teardown

    @objc
    private func handleCancelTapped() {
        finishSession(with: .failure(KioskAuthError.cancelled))
    }

    private func finishSession(with result: Result<URL, any Error>) {
        guard let session = activeSession else {
            return
        }
        activeSession = nil

        if let webView = session.webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }

        if let presented = session.presentedController {
            if presented.isBeingPresented {
                if let coordinator = presented.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in
                        presented.dismiss(animated: false)
                    }
                } else {
                    Task { @MainActor in
                        presented.dismiss(animated: false)
                    }
                }
            } else if presented.presentingViewController != nil {
                presented.dismiss(animated: false)
            }
        }

        switch result {
        case .success(let callbackURL):
            session.continuation.resume(returning: callbackURL)
        case .failure(let error):
            session.continuation.resume(throwing: error)
        }
    }

    // MARK: - URL Policy Validation

    private func isCallbackURL(_ url: URL, redirectScheme: String) -> Bool {
        guard !redirectScheme.isEmpty,
              redirectScheme != "http",
              redirectScheme != "https",
              let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == redirectScheme
    }

    private func isAllowedNavigationURL(
        _ url: URL,
        allowedHosts: Set<String>,
        redirectScheme: String
    ) -> Bool {
        if url.user != nil || url.password != nil {
            return false
        }
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return false
        }
        if isCallbackURL(url, redirectScheme: redirectScheme) {
            return true
        }
        guard scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedHosts.contains(host)
    }
}

@available(iOS 16.0, *)
extension KioskWKWebViewAuthController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let session = activeSession,
              let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        if isCallbackURL(url, redirectScheme: session.redirectScheme) {
            decisionHandler(.cancel)
            finishSession(with: .success(url))
            return
        }

        if navigationAction.targetFrame == nil {
            logger.warning("Blocked WKWebView popup navigation attempt.")
            decisionHandler(.cancel)
            return
        }

        if isAllowedNavigationURL(
            url,
            allowedHosts: session.allowedHosts,
            redirectScheme: session.redirectScheme
        ) {
            decisionHandler(.allow)
        } else {
            logger.warning(
                "Blocked disallowed WKWebView navigation.",
                metadata: ["host": url.host ?? "unknown"]
            )
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame == true {
                finishSession(with: .failure(KioskAuthError.disallowedNavigation(host: url.host)))
            }
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        handleNavigationError(error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        handleNavigationError(error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        logger.error("WKWebView WebContent process terminated during associate sign-in.")
        finishSession(
            with: .failure(
                KioskAuthError.webViewPresentationFailed(
                    reason: "OAuth WebView content process terminated unexpectedly."
                )
            )
        )
    }

    private func handleNavigationError(_ error: any Error) {
        let nsError = error as NSError
        // Ignore expected cancellations caused by policy-handler redirect interception.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        finishSession(with: .failure(KioskAuthError.webViewPresentationFailed(reason: error.localizedDescription)))
    }
}

@available(iOS 16.0, *)
extension KioskWKWebViewAuthController: WKUIDelegate {
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Strictly block all popups and new windows inside the kiosk auth WebView.
        return nil
    }
}
#endif
