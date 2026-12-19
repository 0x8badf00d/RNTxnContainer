#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
import AuthenticationServices
#if canImport(KioskCore)
import KioskCore
#endif

/// Standard iOS SSO (`ASWebAuthenticationSession`) OAuth 2.0 + PKCE presenter conforming to
/// ``OAuthWebViewPresenter``.
///
/// Works with Okta, PingFederate, and any OIDC/OAuth 2.0 identity provider using the system
/// authentication session sheet. Clients control browser session sharing via
/// ``prefersEphemeralWebBrowserSession`` (defaulting to `false`).
@available(iOS 16.0, *)
@MainActor
public final class KioskASWebAuthSessionController: NSObject, OAuthWebViewPresenter, ASWebAuthenticationPresentationContextProviding {
    public typealias PresentationAnchorProvider = @MainActor @Sendable () -> UIWindow?

    private struct ActiveSession {
        let session: ASWebAuthenticationSession
        let anchor: UIWindow
        let continuation: CheckedContinuation<URL, any Error>
    }

    public let prefersEphemeralWebBrowserSession: Bool

    private let presentationAnchorProvider: PresentationAnchorProvider
    private let logger: KioskLogger
    private var activeSession: ActiveSession?

    public init(
        presentationAnchorProvider: @escaping PresentationAnchorProvider,
        prefersEphemeralWebBrowserSession: Bool = false,
        logger: KioskLogger = KioskLogger(category: "KioskIOS.ASWebAuthSession")
    ) {
        self.presentationAnchorProvider = presentationAnchorProvider
        self.prefersEphemeralWebBrowserSession = prefersEphemeralWebBrowserSession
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

        guard isAllowedAuthorizeURL(authorizeURL, allowedHosts: normalizedHosts) else {
            throw KioskAuthError.disallowedNavigation(host: authorizeURL.host)
        }

        guard let anchor = presentationAnchorProvider() else {
            throw KioskAuthError.webViewPresentationFailed(
                reason: "No presentation anchor UIWindow available for associate sign-in."
            )
        }

        guard !Task.isCancelled else {
            throw KioskAuthError.cancelled
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                let session = ASWebAuthenticationSession(
                    url: authorizeURL,
                    callbackURLScheme: normalizedScheme
                ) { [weak self] callbackURL, error in
                    Task { @MainActor [weak self] in
                        self?.handleCompletion(callbackURL: callbackURL, error: error)
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = prefersEphemeralWebBrowserSession

                self.activeSession = ActiveSession(
                    session: session,
                    anchor: anchor,
                    continuation: continuation
                )

                if !session.start() {
                    self.logger.error("ASWebAuthenticationSession failed to start.")
                    self.finishSession(
                        with: .failure(
                            KioskAuthError.webViewPresentationFailed(
                                reason: "ASWebAuthenticationSession failed to start."
                            )
                        )
                    )
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancelActiveSession()
            }
        }
    }

    // MARK: - ASWebAuthenticationPresentationContextProviding

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        _ = session
        return activeSession?.anchor ?? presentationAnchorProvider() ?? ASPresentationAnchor()
    }

    // MARK: - Session Lifecycle

    private func handleCompletion(callbackURL: URL?, error: (any Error)?) {
        if let error {
            if let authError = error as? ASWebAuthenticationSessionError,
               authError.code == ASWebAuthenticationSessionError.canceledLogin {
                finishSession(with: .failure(KioskAuthError.cancelled))
                return
            }
            logger.error(
                "ASWebAuthenticationSession failed during associate sign-in.",
                metadata: ["error": error.localizedDescription]
            )
            finishSession(
                with: .failure(
                    KioskAuthError.webViewPresentationFailed(reason: error.localizedDescription)
                )
            )
            return
        }

        guard let callbackURL else {
            finishSession(with: .failure(KioskAuthError.invalidCallbackURI))
            return
        }

        finishSession(with: .success(callbackURL))
    }

    private func cancelActiveSession() {
        guard let session = activeSession?.session else {
            return
        }
        session.cancel()
        finishSession(with: .failure(KioskAuthError.cancelled))
    }

    private func finishSession(with result: Result<URL, any Error>) {
        guard let active = activeSession else {
            return
        }
        activeSession = nil
        active.session.presentationContextProvider = nil

        switch result {
        case .success(let callbackURL):
            active.continuation.resume(returning: callbackURL)
        case .failure(let error):
            active.continuation.resume(throwing: error)
        }
    }

    // MARK: - URL Policy Validation

    private func isAllowedAuthorizeURL(_ url: URL, allowedHosts: Set<String>) -> Bool {
        if url.user != nil || url.password != nil {
            return false
        }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedHosts.contains(host)
    }
}
#endif
