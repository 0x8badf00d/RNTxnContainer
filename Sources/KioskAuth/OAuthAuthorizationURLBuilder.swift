import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Builds OAuth 2.0 Authorization Code + PKCE URLs (Okta, PingFederate, or any OIDC IdP),
/// enforces strict host/scheme allowlisting, and validates OAuth callback URIs.
public enum OAuthAuthorizationURLBuilder: Sendable {
    /// Constructs the PingFederate `/as/authorization.oauth2` URL with mandatory `prompt=login`
    /// and RFC 7636 `S256` PKCE parameters.
    public static func buildAuthorizeURL(
        config: KioskHostConfig.PFedConfig,
        pkce: PKCEChallenge
    ) -> URL {
        var components = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: false)
            ?? URLComponents()

        let managedKeys: Set<String> = [
            "response_type",
            "client_id",
            "redirect_uri",
            "scope",
            "code_challenge",
            "code_challenge_method",
            "state",
            "prompt"
        ]

        var queryItems = (components.queryItems ?? []).filter { !managedKeys.contains($0.name) }
        queryItems.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: config.redirectUri.absoluteString),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: pkce.codeChallengeMethod),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "prompt", value: "login")
        ])
        components.queryItems = queryItems

        return components.url ?? config.authorizationEndpoint
    }

    /// Returns the exact set of lowercased IdP hostnames allowed during interactive OAuth SSO.
    public static func allowedHosts(
        for config: KioskHostConfig.PFedConfig
    ) -> Set<String> {
        config.allowedAuthHosts
    }

    /// Evaluates whether an authorization or callback URL is permitted during interactive associate login.
    ///
    /// Permits:
    /// 1. The configured OAuth callback redirect URI scheme (without userinfo).
    /// 2. `https://` URLs without userinfo whose lowercased host exactly matches `allowedHosts(for:)`.
    public static func isAllowedNavigationURL(
        _ url: URL,
        config: KioskHostConfig.PFedConfig
    ) -> Bool {
        // Reject userinfo spoofing (e.g. https://idp.example.com@attacker.test/)
        if url.user != nil || url.password != nil {
            return false
        }

        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return false
        }

        if let redirectScheme = config.redirectUri.scheme?.lowercased(),
           !redirectScheme.isEmpty,
           redirectScheme != "http",
           redirectScheme != "https",
           scheme == redirectScheme {
            return isCallbackURL(url, config: config)
        }

        // Strict HTTPS only for IdP web pages (blocks HTTP downgrade, javascript:, file:, data:, etc.)
        guard scheme == "https" else {
            return false
        }

        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }

        return allowedHosts(for: config).contains(host)
    }

    /// Returns `true` when `url` matches the configured OAuth redirect URI's scheme, port, and host/path if specified,
    /// while rejecting any embedded userinfo.
    public static func isCallbackURL(
        _ url: URL,
        config: KioskHostConfig.PFedConfig
    ) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let redirectComponents = URLComponents(url: config.redirectUri, resolvingAgainstBaseURL: false) else {
            return false
        }

        // Reject any embedded userinfo (decoded or percent-encoded) to prevent URL authority spoofing.
        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
            || url.user != nil
            || url.password != nil {
            return false
        }

        guard let urlScheme = components.scheme?.lowercased(),
              let redirectScheme = redirectComponents.scheme?.lowercased(),
              !redirectScheme.isEmpty,
              urlScheme == redirectScheme else {
            return false
        }

        if let expectedHost = redirectComponents.host?.lowercased(), !expectedHost.isEmpty {
            guard components.host?.lowercased() == expectedHost else {
                return false
            }
        }

        guard components.port == redirectComponents.port else {
            return false
        }

        let expectedPath = redirectComponents.path
        if !expectedPath.isEmpty && expectedPath != "/" {
            guard components.path == expectedPath else {
                return false
            }
        }

        return true
    }

    /// Validates an OAuth redirect callback URL and extracts the authorization `code`.
    public static func parseCallback(
        url: URL,
        expectedState: String,
        config: KioskHostConfig.PFedConfig
    ) throws -> String {
        guard isCallbackURL(url, config: config) else {
            throw KioskAuthError.invalidCallbackURI
        }

        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            queryItems.first(where: { $0.name == name })?.value
        }

        if let errorCode = queryValue("error")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errorCode.isEmpty {
            throw KioskAuthError.oauthProviderError(code: errorCode)
        }

        guard let receivedState = queryValue("state"),
              !expectedState.isEmpty,
              constantTimeEquals(receivedState, expectedState) else {
            throw KioskAuthError.stateMismatch
        }

        guard let code = queryValue("code")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            throw KioskAuthError.missingAuthorizationCode
        }

        return code
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<lhsBytes.count {
            diff |= lhsBytes[i] ^ rhsBytes[i]
        }
        return diff == 0
    }
}
