import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Classification of a target URL against the configured kiosk domain allowlists.
public enum DomainClassification: Sendable, Equatable, Hashable {
    /// Exact match in `allowedInternalDomains`: receives Bearer token, associate state header, and `Cache-Control: no-store`.
    case internalDomain
    /// Exact match in `allowedPublicAssetDomains`: unauthenticated, disk-cacheable public asset host.
    case publicAssetDomain
    /// Not allowlisted or failed URL hygiene checks (scheme, userinfo, port, encoding, overlap).
    case blocked
}

/// Policy outcome when evaluating an HTTP `3xx` redirect from a source URL to a destination URL.
public enum RedirectDecision: Sendable, Equatable, Hashable {
    case allowSameHost(classification: DomainClassification)
    case allowCrossHostStripAuth(classification: DomainClassification)
    case block(host: String?)

    public var isAllowed: Bool {
        switch self {
        case .allowSameHost, .allowCrossHostStripAuth:
            return true
        case .block:
            return false
        }
    }

    public var shouldStripAuthHeaders: Bool {
        switch self {
        case .allowSameHost:
            return false
        case .allowCrossHostStripAuth, .block:
            return true
        }
    }

    public var targetClassification: DomainClassification {
        switch self {
        case .allowSameHost(let classification),
             .allowCrossHostStripAuth(let classification):
            return classification
        case .block:
            return .blocked
        }
    }
}

/// Exact-host domain allowlist and redirect security policy for customer session networking.
///
/// Enforces:
/// - Exact lowercased hostname matching (rejecting subdomains, suffix/prefix spoofs, trailing dots).
/// - HTTPS enforcement (HTTP allowed only when `allowInsecureHTTP == true`).
/// - Strict rejection of embedded userinfo (`user:pass@host`), percent-encoded hosts, whitespace/control chars, and invalid ports.
/// - Fail-closed rejection if a host appears in both internal and public asset allowlists.
/// - Cross-origin `3xx` redirect detection requiring `Authorization` and `X-Kiosk-Associate-State` stripping.
public struct DomainAllowlistPolicy: Sendable, Equatable {
    public let allowedInternalDomains: Set<String>
    public let allowedPublicAssetDomains: Set<String>
    public let allowInsecureHTTP: Bool

    public init(
        config: KioskHostConfig.NetworkConfig,
        allowInsecureHTTP: Bool = false
    ) {
        self.init(
            allowedInternalDomains: config.allowedInternalDomains,
            allowedPublicAssetDomains: config.allowedPublicAssetDomains,
            allowInsecureHTTP: allowInsecureHTTP
        )
    }

    public init(
        allowedInternalDomains: Set<String>,
        allowedPublicAssetDomains: Set<String> = [],
        allowInsecureHTTP: Bool = false
    ) {
        self.allowedInternalDomains = Set(
            allowedInternalDomains
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        self.allowedPublicAssetDomains = Set(
            allowedPublicAssetDomains
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        self.allowInsecureHTTP = allowInsecureHTTP
    }

    /// Classifies `url` against the configured exact-host allowlists.
    public func classify(url: URL) -> DomainClassification {
        guard let origin = parseValidatedOrigin(url) else {
            return .blocked
        }
        let isInternal = allowedInternalDomains.contains(origin.host)
        let isPublic = allowedPublicAssetDomains.contains(origin.host)
        if isInternal && isPublic {
            // Fail closed on overlapping misconfiguration.
            return .blocked
        }
        if isInternal {
            return .internalDomain
        }
        if isPublic {
            return .publicAssetDomain
        }
        return .blocked
    }

    /// Evaluates a `3xx` redirect from `sourceURL` to `destinationURL`.
    public func evaluateRedirect(from sourceURL: URL, to destinationURL: URL) -> RedirectDecision {
        let destinationClassification = classify(url: destinationURL)
        guard destinationClassification != .blocked,
              let destinationOrigin = parseValidatedOrigin(destinationURL)
        else {
            return .block(host: extractNormalizedHostForError(destinationURL))
        }

        guard let sourceOrigin = parseValidatedOrigin(sourceURL) else {
            return .allowCrossHostStripAuth(classification: destinationClassification)
        }

        if sourceOrigin == destinationOrigin {
            return .allowSameHost(classification: destinationClassification)
        }
        return .allowCrossHostStripAuth(classification: destinationClassification)
    }

    // MARK: - Private Origin Validation

    private struct ValidatedOrigin: Equatable {
        let scheme: String
        let host: String
        let effectivePort: Int
    }

    private func parseValidatedOrigin(_ url: URL) -> ValidatedOrigin? {
        let raw = url.absoluteString
        guard !raw.isEmpty else { return nil }
        for scalar in raw.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F {
                return nil
            }
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased()
        else {
            return nil
        }

        let defaultPort: Int
        switch scheme {
        case "https":
            defaultPort = 443
        case "http":
            guard allowInsecureHTTP else { return nil }
            defaultPort = 80
        default:
            return nil
        }

        // Reject any embedded userinfo (e.g., https://api.internal@evil.test or https://user@api.internal).
        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
        {
            return nil
        }

        // Reject percent-encoded hostnames or missing hosts.
        if let encodedHost = components.percentEncodedHost, encodedHost.contains("%") {
            return nil
        }

        guard let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }

        // Reject trailing dot FQDN bypasses or whitespace in host.
        if host.hasSuffix(".") || host.hasPrefix(".") {
            return nil
        }

        let effectivePort: Int
        if let port = components.port {
            guard (1...65535).contains(port) else { return nil }
            effectivePort = port
        } else {
            effectivePort = defaultPort
        }

        return ValidatedOrigin(scheme: scheme, host: host, effectivePort: effectivePort)
    }

    private func extractNormalizedHostForError(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return url.host?.lowercased()
        }
        return host
    }
}
