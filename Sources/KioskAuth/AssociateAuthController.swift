import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Tier 1 Associate Authentication Coordinator conforming to `AssociateAuthControlling`
/// (and `AccessTokenProvider`).
///
/// Orchestrates disposable `WKWebView` OAuth 2.0 Authorization Code + PKCE login,
/// PingFederate token exchange, JWT claims parsing, Keychain persistence, Airship
/// associate binding/reset, optional `deviceBindEndpointUrl` bind/unbind, online token
/// revocation with max-1 offline `PendingRevocationQueue` fallback, boot-time token sweep,
/// and Zero-Leak Shift Handoff logout.
public actor AssociateAuthController: AssociateAuthControlling {
    private let config: KioskHostConfig
    private let tokenStore: any SecureTokenStore
    private let transport: any HTTPTransport
    private let webViewPresenter: any OAuthWebViewPresenter
    private let airship: any AirshipBridge
    private let clock: any MonotonicClock
    private let telemetry: (any KioskTelemetrySink)?
    private let logger: KioskLogger

    private let tokenManager: SingleFlightTokenManager
    private let pendingRevocationQueue: PendingRevocationQueue

    private var isLoginInProgress: Bool = false
    private var activeProfile: AssociateProfile?
    private var loginGeneration: UInt64 = 0

    public init(
        config: KioskHostConfig,
        tokenStore: any SecureTokenStore,
        transport: any HTTPTransport,
        webViewPresenter: any OAuthWebViewPresenter,
        airship: any AirshipBridge,
        clock: any MonotonicClock,
        telemetry: (any KioskTelemetrySink)? = nil,
        logger: KioskLogger = KioskLogger(category: "KioskAuth.Controller")
    ) {
        self.config = config
        self.tokenStore = tokenStore
        self.transport = transport
        self.webViewPresenter = webViewPresenter
        self.airship = airship
        self.clock = clock
        self.telemetry = telemetry
        self.logger = logger
        self.tokenManager = SingleFlightTokenManager(
            config: config,
            tokenStore: tokenStore,
            transport: transport,
            clock: clock,
            telemetry: telemetry,
            logger: logger.scoped(category: "KioskAuth.TokenManager")
        )
        self.pendingRevocationQueue = PendingRevocationQueue(
            tokenStore: tokenStore,
            telemetry: telemetry,
            logger: logger.scoped(category: "KioskAuth.Revocation")
        )
    }

    /// Registers an optional handler invoked asynchronously if a token refresh fails with `invalid_grant`.
    public func setInvalidGrantHandler(_ handler: (@Sendable () async -> Void)?) async {
        await tokenManager.setInvalidGrantHandler(handler)
    }

    /// Returns the currently authenticated associate profile, if any.
    public func currentAssociateProfile() -> AssociateProfile? {
        activeProfile
    }

    // MARK: - AssociateAuthControlling

    public func beginInteractiveLogin() async throws -> AssociateProfile {
        guard !isLoginInProgress else {
            throw KioskAuthError.loginAlreadyInProgress
        }
        isLoginInProgress = true
        defer { isLoginInProgress = false }

        loginGeneration &+= 1
        let expectedGeneration = loginGeneration

        // Best-effort drain of any offline-queued revocation token from a prior associate.
        _ = await pendingRevocationQueue.flushIfPresent(config: config.pfed, transport: transport)

        do {
            guard loginGeneration == expectedGeneration else {
                throw KioskAuthError.staleAuthGeneration
            }

            let pkce = PKCEGenerator.generate()
            let authorizeURL = OAuthAuthorizationURLBuilder.buildAuthorizeURL(
                config: config.pfed,
                pkce: pkce
            )
            let allowedHosts = OAuthAuthorizationURLBuilder.allowedHosts(for: config.pfed)
            let redirectScheme = config.pfed.redirectUri.scheme?.lowercased() ?? ""

            let callbackURL = try await webViewPresenter.authenticate(
                authorizeURL: authorizeURL,
                allowedHosts: allowedHosts,
                redirectScheme: redirectScheme
            )

            guard loginGeneration == expectedGeneration else {
                throw KioskAuthError.staleAuthGeneration
            }

            let authorizationCode = try OAuthAuthorizationURLBuilder.parseCallback(
                url: callbackURL,
                expectedState: pkce.state,
                config: config.pfed
            )

            let tokens = try await exchangeAuthorizationCode(
                code: authorizationCode,
                codeVerifier: pkce.codeVerifier
            )

            guard loginGeneration == expectedGeneration else {
                await revokeOrEnqueueSupersededRefreshToken(tokens.refreshToken)
                throw KioskAuthError.staleAuthGeneration
            }

            let profile: AssociateProfile
            do {
                profile = try JWTClaimsParser.parseAssociateProfile(
                    idToken: tokens.idToken,
                    accessToken: tokens.accessToken,
                    defaultStoreId: config.device.storeId
                )
            } catch {
                // Best-effort revoke newly issued refresh token if JWT claims parsing failed.
                await revokeOrEnqueueSupersededRefreshToken(tokens.refreshToken)
                throw error
            }

            try await tokenManager.installTokens(tokens)
            guard loginGeneration == expectedGeneration else {
                await tokenManager.invalidateSession()
                await revokeOrEnqueueSupersededRefreshToken(tokens.refreshToken)
                throw KioskAuthError.staleAuthGeneration
            }
            activeProfile = profile

            // Associate Airship named user & optional device bind endpoint (non-fatal if push/bind fails).
            do {
                try await airship.identifyAssociate(profile.associateId)
            } catch {
                logger.warning("Airship identifyAssociate failed during login; continuing with polling fallback")
            }

            guard loginGeneration == expectedGeneration else {
                try? await airship.resetAssociate()
                throw KioskAuthError.staleAuthGeneration
            }

            if let bindEndpoint = config.timeclock.deviceBindEndpointUrl {
                let channelId = await airship.channelId ?? ""
                guard loginGeneration == expectedGeneration else {
                    throw KioskAuthError.staleAuthGeneration
                }
                await sendDeviceBindRequest(
                    url: bindEndpoint,
                    action: "bind",
                    associateId: profile.associateId,
                    channelId: channelId,
                    accessToken: tokens.accessToken
                )
                guard loginGeneration == expectedGeneration else {
                    throw KioskAuthError.staleAuthGeneration
                }
            }

            telemetry?.emit(
                metric: .associateLoginSucceeded,
                attributes: [
                    "storeId": .string(profile.storeId)
                ]
            )
            return profile
        } catch {
            telemetry?.emit(
                metric: .associateLoginFailed,
                attributes: [
                    "error": .string(Self.errorCategory(for: error))
                ]
            )
            throw error
        }
    }

    public func logoutAndRevoke(reason: String) async {
        loginGeneration &+= 1
        let existingTokens = try? tokenStore.loadTokens()
        let previousProfile = activeProfile
        activeProfile = nil

        // Immediately advance authGeneration, cancel in-flight refreshes, and wipe active tokens
        // from Keychain while preserving the pendingRevocationToken slot.
        await tokenManager.invalidateSession()

        if let bindEndpoint = config.timeclock.deviceBindEndpointUrl {
            let channelId = await airship.channelId ?? ""
            await sendDeviceBindRequest(
                url: bindEndpoint,
                action: "unbind",
                associateId: previousProfile?.associateId ?? "",
                channelId: channelId,
                accessToken: existingTokens?.accessToken
            )
        }

        try? await airship.resetAssociate()

        if let refreshToken = existingTokens?.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !refreshToken.isEmpty {
            let outcome = await PendingRevocationQueue.sendRevocationRequest(
                refreshToken: refreshToken,
                config: config.pfed,
                transport: transport
            )

            switch outcome {
            case .succeeded(let statusCode):
                telemetry?.emit(
                    metric: .authTokenRevoke,
                    attributes: [
                        "result": .string("success"),
                        "source": .string("logout"),
                        "statusCode": .int(statusCode)
                    ]
                )
                // Also flush any older queued pending revocation token now that we are online.
                _ = await pendingRevocationQueue.flushIfPresent(config: config.pfed, transport: transport)

            case .permanentFailure(let statusCode):
                logger.warning(
                    "Refresh token revocation permanently rejected on logout",
                    metadata: ["statusCode": "\(statusCode)"]
                )
                telemetry?.emit(
                    metric: .authTokenRevoke,
                    attributes: [
                        "result": .string("permanent_failure"),
                        "source": .string("logout"),
                        "statusCode": .int(statusCode)
                    ]
                )

            case .transientFailure(let statusCode):
                pendingRevocationQueue.enqueue(refreshToken)
                var attrs: [String: KioskMetricValue] = [
                    "result": .string("deferred"),
                    "source": .string("logout")
                ]
                if let statusCode {
                    attrs["statusCode"] = .int(statusCode)
                }
                telemetry?.emit(metric: .authTokenRevoke, attributes: attrs)
            }
        }

        telemetry?.emit(
            metric: .associateLogout,
            attributes: [
                "reason": .string(reason)
            ]
        )
    }

    public func performBootTokenSweep() async {
        loginGeneration &+= 1
        activeProfile = nil
        let orphanedRefreshToken = (try? tokenStore.loadTokens())?
            .refreshToken?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        await tokenManager.invalidateSession()

        if let orphanedRefreshToken, !orphanedRefreshToken.isEmpty {
            pendingRevocationQueue.enqueue(orphanedRefreshToken)
        }

        try? await airship.resetAssociate()
        _ = await pendingRevocationQueue.flushIfPresent(config: config.pfed, transport: transport)
    }

    public func drainPendingRevocationIfOnline() async {
        _ = await pendingRevocationQueue.flushIfPresent(config: config.pfed, transport: transport)
    }

    // MARK: - AccessTokenProvider

    public func validAccessToken() async throws -> String {
        try await tokenManager.validAccessToken()
    }

    public func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
        try await tokenManager.refreshAfterUnauthorized(failedAccessToken: failedAccessToken)
    }

    // MARK: - Private Helpers

    private func revokeOrEnqueueSupersededRefreshToken(_ rawRefreshToken: String?) async {
        guard let refreshToken = rawRefreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !refreshToken.isEmpty else {
            return
        }
        let outcome = await PendingRevocationQueue.sendRevocationRequest(
            refreshToken: refreshToken,
            config: config.pfed,
            transport: transport
        )
        if case .transientFailure = outcome {
            pendingRevocationQueue.enqueue(refreshToken)
        }
    }

    private func exchangeAuthorizationCode(
        code: String,
        codeVerifier: String
    ) async throws -> OAuthTokens {
        let body = FormURLEncoder.encode([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("redirect_uri", config.pfed.redirectUri.absoluteString),
            ("client_id", config.pfed.clientId)
        ])

        let request = HTTPRequest(
            url: config.pfed.tokenEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json"
            ],
            body: body
        )

        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            throw KioskAuthError.tokenExchangeFailed(statusCode: 0)
        }

        guard (200...299).contains(response.statusCode) else {
            throw KioskAuthError.tokenExchangeFailed(statusCode: response.statusCode)
        }

        return try OAuthTokenResponseParser.parse(
            data: response.body,
            nowMonotonicMs: clock.nowContinuousMonotonicMs
        )
    }

    private func sendDeviceBindRequest(
        url: URL,
        action: String,
        associateId: String,
        channelId: String,
        accessToken: String?
    ) async {
        let payload: [String: String] = [
            "associateId": associateId,
            "channelId": channelId,
            "kioskId": config.device.kioskId,
            "storeId": config.device.storeId,
            "terminalId": config.device.terminalId,
            "action": action
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }

        var headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        if let accessToken, !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }

        let request = HTTPRequest(
            url: url,
            method: "POST",
            headers: headers,
            body: body
        )

        do {
            let response = try await transport.send(request)
            if !(200...299).contains(response.statusCode) {
                logger.warning(
                    "Device bind/unbind returned non-2xx",
                    metadata: ["action": action, "statusCode": "\(response.statusCode)"]
                )
            }
        } catch {
            logger.warning(
                "Device bind/unbind request failed",
                metadata: ["action": action]
            )
        }
    }

    private static func errorCategory(for error: Error) -> String {
        guard let authError = error as? KioskAuthError else {
            return "unexpected_error"
        }
        switch authError {
        case .cancelled:
            return "cancelled"
        case .disallowedNavigation:
            return "disallowed_navigation"
        case .stateMismatch:
            return "state_mismatch"
        case .missingAuthorizationCode:
            return "missing_authorization_code"
        case .oauthProviderError(let code):
            return "oauth_error_\(code)"
        case .invalidCallbackURI:
            return "invalid_callback_uri"
        case .tokenExchangeFailed(let statusCode):
            return "token_exchange_failed_\(statusCode)"
        case .invalidTokenResponse:
            return "invalid_token_response"
        case .invalidGrant:
            return "invalid_grant"
        case .tokenRefreshFailed:
            return "token_refresh_failed"
        case .notAuthenticated:
            return "not_authenticated"
        case .staleAuthGeneration:
            return "stale_auth_generation"
        case .invalidJWT:
            return "invalid_jwt"
        case .missingRequiredClaim(let claim):
            return "missing_claim_\(claim)"
        case .revocationFailed:
            return "revocation_failed"
        case .loginAlreadyInProgress:
            return "login_already_in_progress"
        case .notClockedIn:
            return "not_clocked_in"
        case .webViewPresentationFailed:
            return "webview_presentation_failed"
        }
    }
}
