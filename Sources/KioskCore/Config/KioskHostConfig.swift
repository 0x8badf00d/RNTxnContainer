import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct KioskHostConfig: Sendable {
    public struct PFedConfig: Sendable, Equatable {
        public let issuerUrl: URL
        public let authorizationEndpoint: URL
        public let tokenEndpoint: URL
        public let revocationEndpoint: URL
        public let clientId: String
        public let redirectUri: URL
        public let scopes: [String]
        public let additionalAllowedAuthHosts: [String]
        public let prefersEphemeralWebBrowserSession: Bool

        public init(
            issuerUrl: URL,
            authorizationEndpoint: URL,
            tokenEndpoint: URL,
            revocationEndpoint: URL,
            clientId: String,
            redirectUri: URL,
            scopes: [String],
            additionalAllowedAuthHosts: [String] = [],
            prefersEphemeralWebBrowserSession: Bool = false
        ) {
            self.issuerUrl = issuerUrl
            self.authorizationEndpoint = authorizationEndpoint
            self.tokenEndpoint = tokenEndpoint
            self.revocationEndpoint = revocationEndpoint
            self.clientId = clientId
            self.redirectUri = redirectUri
            self.scopes = scopes
            self.additionalAllowedAuthHosts = additionalAllowedAuthHosts
            self.prefersEphemeralWebBrowserSession = prefersEphemeralWebBrowserSession
        }

        /// Lowercased set of hosts permitted during the interactive OAuth SSO flow
        /// (`issuerUrl` host + `authorizationEndpoint` host + `additionalAllowedAuthHosts`).
        public var allowedAuthHosts: Set<String> {
            var hosts = Set<String>()
            if let issuerHost = issuerUrl.host?.lowercased(), !issuerHost.isEmpty {
                hosts.insert(issuerHost)
            }
            if let authHost = authorizationEndpoint.host?.lowercased(), !authHost.isEmpty {
                hosts.insert(authHost)
            }
            for extra in additionalAllowedAuthHosts where !extra.isEmpty {
                hosts.insert(extra.lowercased())
            }
            return hosts
        }
    }

    public struct TimeclockConfig: Sendable, Equatable {
        public let statusEndpointUrl: URL
        public let deviceBindEndpointUrl: URL?
        public let pollIntervalMs: Int64
        public let offlineLogoutThresholdMs: Int64
        public let maxDrainDurationMs: Int64
        public let debounceWindowMs: Int64
        public let networkRetryDelayMs: Int64

        public init(
            statusEndpointUrl: URL,
            deviceBindEndpointUrl: URL? = nil,
            pollIntervalMs: Int64 = 300_000,
            offlineLogoutThresholdMs: Int64 = 900_000,
            maxDrainDurationMs: Int64 = 300_000,
            debounceWindowMs: Int64 = 2_000,
            networkRetryDelayMs: Int64 = 5_000
        ) {
            self.statusEndpointUrl = statusEndpointUrl
            self.deviceBindEndpointUrl = deviceBindEndpointUrl
            self.pollIntervalMs = pollIntervalMs
            self.offlineLogoutThresholdMs = offlineLogoutThresholdMs
            self.maxDrainDurationMs = maxDrainDurationMs
            self.debounceWindowMs = debounceWindowMs
            self.networkRetryDelayMs = networkRetryDelayMs
        }
    }

    public struct NetworkConfig: Sendable, Equatable {
        public let allowedInternalDomains: Set<String>
        public let allowedPublicAssetDomains: Set<String>
        public let proactiveRefreshBufferSec: Int64
        public let maxRetryBodyBytes: Int

        public init(
            allowedInternalDomains: Set<String>,
            allowedPublicAssetDomains: Set<String> = [],
            proactiveRefreshBufferSec: Int64 = 30,
            maxRetryBodyBytes: Int = 1_048_576
        ) {
            self.allowedInternalDomains = allowedInternalDomains
            self.allowedPublicAssetDomains = allowedPublicAssetDomains
            self.proactiveRefreshBufferSec = proactiveRefreshBufferSec
            self.maxRetryBodyBytes = maxRetryBodyBytes
        }
    }

    public struct CustomerSessionConfig: Sendable, Equatable {
        public let hardIdleTimeoutMs: Int64
        public let screenReaderMultiplier: Double
        public let maxHoldDurationMs: Int64
        public let crashCircuitBreakerCount: Int
        public let crashCircuitBreakerWindowMs: Int64
        public let healthyResetDurationMs: Int64

        public init(
            hardIdleTimeoutMs: Int64 = 60_000,
            screenReaderMultiplier: Double = 2.5,
            maxHoldDurationMs: Int64 = 90_000,
            crashCircuitBreakerCount: Int = 3,
            crashCircuitBreakerWindowMs: Int64 = 30_000,
            healthyResetDurationMs: Int64 = 60_000
        ) {
            self.hardIdleTimeoutMs = hardIdleTimeoutMs
            self.screenReaderMultiplier = screenReaderMultiplier
            self.maxHoldDurationMs = maxHoldDurationMs
            self.crashCircuitBreakerCount = crashCircuitBreakerCount
            self.crashCircuitBreakerWindowMs = crashCircuitBreakerWindowMs
            self.healthyResetDurationMs = healthyResetDurationMs
        }

        /// Computes effective idle timeout in milliseconds, applying `screenReaderMultiplier`
        /// (default 2.5x -> 150,000 ms) when VoiceOver / OS screen reader is active.
        public func effectiveIdleTimeoutMs(isScreenReaderActive: Bool) -> Int64 {
            guard isScreenReaderActive, hardIdleTimeoutMs > 0 else { return hardIdleTimeoutMs }
            guard screenReaderMultiplier.isFinite, screenReaderMultiplier > 0 else { return hardIdleTimeoutMs }
            if screenReaderMultiplier == 1.0 { return hardIdleTimeoutMs }
            let scaled = Double(hardIdleTimeoutMs) * screenReaderMultiplier
            if !scaled.isFinite || scaled >= Double(Int64.max) { return Int64.max }
            return Int64(scaled.rounded())
        }
    }

    public let pfed: PFedConfig
    public let timeclock: TimeclockConfig
    public let network: NetworkConfig
    public let customerSession: CustomerSessionConfig
    public let device: KioskDeviceConfig
    public let onHostMetric: KioskHostMetricHandler?

    public init(
        pfed: PFedConfig,
        timeclock: TimeclockConfig,
        network: NetworkConfig,
        customerSession: CustomerSessionConfig = CustomerSessionConfig(),
        device: KioskDeviceConfig,
        onHostMetric: KioskHostMetricHandler? = nil
    ) {
        self.pfed = pfed
        self.timeclock = timeclock
        self.network = network
        self.customerSession = customerSession
        self.device = device
        self.onHostMetric = onHostMetric
    }

    /// Fail-fast validation of all configuration fields, URLs, domains, disjointness, and numeric bounds.
    public func validate() throws {
        // V-01..V-04: Required non-blank identity fields
        try Self.requireNonBlank(device.storeId, field: "device.storeId")
        try Self.requireNonBlank(device.kioskId, field: "device.kioskId")
        try Self.requireNonBlank(device.terminalId, field: "device.terminalId")
        try Self.requireNonBlank(pfed.clientId, field: "pfed.clientId")

        // V-05..V-06: OAuth scopes
        guard !pfed.scopes.isEmpty else {
            throw KioskConfigError.emptyScopes
        }
        for (index, scope) in pfed.scopes.enumerated() {
            if scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw KioskConfigError.invalidScope(index: index)
            }
        }

        // V-07: Endpoint URLs
        let env = device.environment
        try Self.validateEndpointURL(pfed.issuerUrl, field: "pfed.issuerUrl", environment: env)
        try Self.validateEndpointURL(pfed.authorizationEndpoint, field: "pfed.authorizationEndpoint", environment: env)
        try Self.validateEndpointURL(pfed.tokenEndpoint, field: "pfed.tokenEndpoint", environment: env)
        try Self.validateEndpointURL(pfed.revocationEndpoint, field: "pfed.revocationEndpoint", environment: env)
        try Self.validateEndpointURL(timeclock.statusEndpointUrl, field: "timeclock.statusEndpointUrl", environment: env)
        if let bindURL = timeclock.deviceBindEndpointUrl {
            try Self.validateEndpointURL(bindURL, field: "timeclock.deviceBindEndpointUrl", environment: env)
        }

        // V-08: Custom Redirect URI
        try Self.validateRedirectURI(pfed.redirectUri)

        // V-09: Optional additional auth hosts
        for host in pfed.additionalAllowedAuthHosts {
            if let reason = Self.validateDomainReason(host) {
                throw KioskConfigError.invalidDomain(
                    field: "pfed.additionalAllowedAuthHosts",
                    domain: host,
                    reason: reason
                )
            }
        }

        // V-10..V-13: Network allowlists & strict disjointness
        guard !network.allowedInternalDomains.isEmpty else {
            throw KioskConfigError.emptyAllowedInternalDomains
        }
        for domain in network.allowedInternalDomains.sorted() {
            if let reason = Self.validateDomainReason(domain) {
                throw KioskConfigError.invalidDomain(
                    field: "network.allowedInternalDomains",
                    domain: domain,
                    reason: reason
                )
            }
        }
        for domain in network.allowedPublicAssetDomains.sorted() {
            if let reason = Self.validateDomainReason(domain) {
                throw KioskConfigError.invalidDomain(
                    field: "network.allowedPublicAssetDomains",
                    domain: domain,
                    reason: reason
                )
            }
        }
        let overlap = network.allowedInternalDomains.intersection(network.allowedPublicAssetDomains)
        if !overlap.isEmpty {
            throw KioskConfigError.overlappingDomains(overlap.sorted())
        }

        // V-14..V-19: Timeclock numeric bounds & interval relationship
        guard timeclock.pollIntervalMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "timeclock.pollIntervalMs",
                reason: "Must be > 0"
            )
        }
        guard timeclock.offlineLogoutThresholdMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "timeclock.offlineLogoutThresholdMs",
                reason: "Must be > 0"
            )
        }
        guard timeclock.pollIntervalMs < timeclock.offlineLogoutThresholdMs else {
            throw KioskConfigError.invalidTimeclockIntervalRelationship(
                pollIntervalMs: timeclock.pollIntervalMs,
                offlineLogoutThresholdMs: timeclock.offlineLogoutThresholdMs
            )
        }
        guard timeclock.maxDrainDurationMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "timeclock.maxDrainDurationMs",
                reason: "Must be > 0"
            )
        }
        guard timeclock.debounceWindowMs >= 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "timeclock.debounceWindowMs",
                reason: "Must be >= 0"
            )
        }
        guard timeclock.networkRetryDelayMs >= 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "timeclock.networkRetryDelayMs",
                reason: "Must be >= 0"
            )
        }

        // V-20..V-21: Network numeric bounds
        guard network.proactiveRefreshBufferSec >= 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "network.proactiveRefreshBufferSec",
                reason: "Must be >= 0"
            )
        }
        guard network.maxRetryBodyBytes > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "network.maxRetryBodyBytes",
                reason: "Must be > 0"
            )
        }

        // V-22..V-27: Customer session numeric bounds
        guard customerSession.hardIdleTimeoutMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.hardIdleTimeoutMs",
                reason: "Must be > 0"
            )
        }
        guard customerSession.screenReaderMultiplier.isFinite && customerSession.screenReaderMultiplier >= 1.0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.screenReaderMultiplier",
                reason: "Must be finite and >= 1.0"
            )
        }
        guard customerSession.maxHoldDurationMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.maxHoldDurationMs",
                reason: "Must be > 0"
            )
        }
        guard customerSession.crashCircuitBreakerCount >= 1 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.crashCircuitBreakerCount",
                reason: "Must be >= 1"
            )
        }
        guard customerSession.crashCircuitBreakerWindowMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.crashCircuitBreakerWindowMs",
                reason: "Must be > 0"
            )
        }
        guard customerSession.healthyResetDurationMs > 0 else {
            throw KioskConfigError.invalidNumericValue(
                field: "customerSession.healthyResetDurationMs",
                reason: "Must be > 0"
            )
        }
    }

    /// Reusable exact lowercase RFC hostname predicate (also usable by `DomainAllowlistPolicy`).
    public static func isValidExactLowercaseHostname(_ domain: String) -> Bool {
        validateDomainReason(domain) == nil
    }

    // MARK: - Private Validation Helpers

    private static let unsafeRedirectSchemes: Set<String> = [
        "file",
        "javascript",
        "data",
        "vbscript",
        "about",
        "blob",
        "ftp",
        "ws",
        "wss",
        "mailto",
        "tel",
        "sms",
    ]

    private static func requireNonBlank(_ value: String, field: String) throws {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw KioskConfigError.emptyRequiredField(field: field)
        }
    }

    private static func containsControlOrWhitespace(_ value: String) -> Bool {
        if value.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7F }) {
            return true
        }
        return value.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
            || value.rangeOfCharacter(from: .controlCharacters) != nil
    }

    private static func containsControlCharacter(_ value: String) -> Bool {
        if value.utf8.contains(where: { $0 <= 0x1F || $0 == 0x7F }) {
            return true
        }
        return value.rangeOfCharacter(from: .controlCharacters) != nil
            || value.rangeOfCharacter(from: .newlines) != nil
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private static func containsPercentEncodedControlCharacter(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 3 else { return false }
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0x25, // '%'
               let hi = hexNibble(bytes[index + 1]),
               let lo = hexNibble(bytes[index + 2])
            {
                let decoded = (hi << 4) | lo
                if decoded <= 0x1F || decoded == 0x7F {
                    return true
                }
                index += 3
            } else {
                index += 1
            }
        }
        return false
    }

    private static func hasMalformedOrNonUTF8PercentEncoding(_ value: String) -> Bool {
        guard value.utf8.contains(0x25) else { return false }
        let bytes = Array(value.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25 { // '%'
                guard index + 2 < bytes.count,
                      let hi = hexNibble(bytes[index + 1]),
                      let lo = hexNibble(bytes[index + 2])
                else {
                    return true
                }
                decoded.append((hi << 4) | lo)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return String(bytes: decoded, encoding: .utf8) == nil
    }

    private static func hasUndecodablePercentEncoding(_ components: URLComponents) -> Bool {
        if components.percentEncodedUser != nil && components.user == nil {
            return true
        }
        if components.percentEncodedPassword != nil && components.password == nil {
            return true
        }
        if components.percentEncodedHost != nil && components.host == nil {
            return true
        }
        if !components.percentEncodedPath.isEmpty && components.path.isEmpty {
            return true
        }
        if components.percentEncodedQuery != nil && components.query == nil {
            return true
        }
        if components.percentEncodedFragment != nil && components.fragment == nil {
            return true
        }
        return false
    }

    private static func componentsContainControlCharacters(_ components: URLComponents) -> Bool {
        if let host = components.host, containsControlCharacter(host) {
            return true
        }
        if containsControlCharacter(components.path) {
            return true
        }
        if let query = components.query, containsControlCharacter(query) {
            return true
        }
        return false
    }

    private static func validateEndpointURL(
        _ url: URL,
        field: String,
        environment: KioskDeviceConfig.Environment
    ) throws {
        let raw = url.absoluteString
        if raw.isEmpty || containsControlOrWhitespace(raw) || containsPercentEncodedControlCharacter(raw) {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "URL must not be empty or contain control or whitespace characters"
            )
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw KioskConfigError.invalidURL(field: field, reason: "Malformed URL")
        }
        if hasMalformedOrNonUTF8PercentEncoding(raw) || hasUndecodablePercentEncoding(components) {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "URL contains malformed or non-UTF-8 percent-encoding"
            )
        }
        if componentsContainControlCharacters(components) {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "URL components must not contain control characters"
            )
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            throw KioskConfigError.invalidURL(field: field, reason: "URL must specify a scheme")
        }
        if scheme == "http" {
            guard environment == .dev else {
                throw KioskConfigError.insecureURLNotAllowed(field: field, environment: environment)
            }
        } else if scheme != "https" {
            let expected = environment == .dev ? "https or http" : "https"
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "Unsupported scheme '\(scheme)'; expected \(expected)"
            )
        }
        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
        {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "URL must not contain userinfo credentials"
            )
        }
        if components.fragment != nil || components.percentEncodedFragment != nil {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "Endpoint URL must not contain a fragment"
            )
        }
        if let encodedHost = components.percentEncodedHost, encodedHost.contains("%") {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "Host must not contain percent-encoding"
            )
        }
        guard let host = components.host, !host.isEmpty else {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "URL must include a non-empty host"
            )
        }
        if host.contains(":") {
            guard isValidIPv6Literal(host) else {
                throw KioskConfigError.invalidURL(
                    field: field,
                    reason: "Host '\(host)' is not a valid IPv6 literal"
                )
            }
        } else if let hostError = validateDomainReason(host.lowercased()) {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "Host '\(host)' is invalid: \(hostError)"
            )
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw KioskConfigError.invalidURL(
                field: field,
                reason: "Port \(port) is out of valid range 1...65535"
            )
        }
    }

    private static func validateRedirectURI(_ url: URL) throws {
        let raw = url.absoluteString
        if raw.isEmpty || containsControlOrWhitespace(raw) || containsPercentEncodedControlCharacter(raw) {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI must not be empty or contain control or whitespace characters"
            )
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw KioskConfigError.invalidRedirectURI(reason: "Malformed URI")
        }
        if hasMalformedOrNonUTF8PercentEncoding(raw) || hasUndecodablePercentEncoding(components) {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI contains malformed or non-UTF-8 percent-encoding"
            )
        }
        if componentsContainControlCharacters(components) {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI components must not contain control characters"
            )
        }
        guard let rawScheme = components.scheme, !rawScheme.isEmpty else {
            throw KioskConfigError.invalidRedirectURI(reason: "Missing custom scheme")
        }
        guard isValidRFC3986Scheme(rawScheme) else {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Scheme '\(rawScheme)' does not conform to RFC 3986"
            )
        }
        let scheme = rawScheme.lowercased()
        if scheme == "http" || scheme == "https" {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI must use a custom scheme, not '\(scheme)'"
            )
        }
        if unsafeRedirectSchemes.contains(scheme) {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Unsafe redirect URI scheme '\(scheme)'"
            )
        }
        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
        {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI must not contain userinfo credentials"
            )
        }
        if components.fragment != nil || components.percentEncodedFragment != nil {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI must not contain a fragment"
            )
        }
        if let encodedHost = components.percentEncodedHost, encodedHost.contains("%") {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI host must not contain percent-encoding"
            )
        }
        if let port = components.port {
            guard (1...65535).contains(port) else {
                throw KioskConfigError.invalidRedirectURI(
                    reason: "Redirect URI port \(port) is out of valid range 1...65535"
                )
            }
            if (components.host ?? "").isEmpty {
                throw KioskConfigError.invalidRedirectURI(
                    reason: "Redirect URI with an explicit port must include a non-empty host"
                )
            }
        }
        if let host = components.host, !host.isEmpty {
            if containsControlOrWhitespace(host)
                || host.contains("%")
                || host.contains("*")
            {
                throw KioskConfigError.invalidRedirectURI(
                    reason: "Redirect URI host '\(host)' contains disallowed characters"
                )
            }
            if let hostError = validateDomainReason(host.lowercased()) {
                throw KioskConfigError.invalidRedirectURI(
                    reason: "Redirect URI host '\(host)' is invalid: \(hostError)"
                )
            }
        }
        let hasHost = !(components.host ?? "").isEmpty
        let pathTrimSet = CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines)
        let hasNonEmptyPath = !components.path.trimmingCharacters(in: pathTrimSet).isEmpty
        guard hasHost || hasNonEmptyPath else {
            throw KioskConfigError.invalidRedirectURI(
                reason: "Redirect URI must include a non-empty host or path"
            )
        }
    }

    private static func isValidRFC3986Scheme(_ scheme: String) -> Bool {
        let bytes = Array(scheme.utf8)
        guard let first = bytes.first else { return false }
        let isAlpha: (UInt8) -> Bool = { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }
        guard isAlpha(first) else { return false }
        for byte in bytes.dropFirst() {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isSymbol = byte == 0x2B || byte == 0x2D || byte == 0x2E // +, -, .
            if !isAlpha(byte) && !isDigit && !isSymbol {
                return false
            }
        }
        return true
    }

    private static func isValidIPv6Literal(_ host: String) -> Bool {
        let hasOpeningBracket = host.hasPrefix("[")
        let hasClosingBracket = host.hasSuffix("]")
        guard hasOpeningBracket == hasClosingBracket else {
            return false
        }
        let stripped: String
        if hasOpeningBracket {
            stripped = String(host.dropFirst().dropLast())
        } else {
            stripped = host
        }
        guard !stripped.isEmpty, stripped.contains(":") else {
            return false
        }
        for byte in stripped.utf8 {
            let isHexDigit = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
            let isAllowedPunctuation = byte == 0x3A || byte == 0x2E // : or .
            if !isHexDigit && !isAllowedPunctuation {
                return false
            }
        }
        if stripped.contains(".") {
            guard let lastColon = stripped.lastIndex(of: ":") else {
                return false
            }
            let ipv6Prefix = stripped[..<lastColon]
            let ipv4Suffix = String(stripped[stripped.index(after: lastColon)...])
            guard !ipv6Prefix.contains("."), isValidStrictIPv4DottedQuad(ipv4Suffix) else {
                return false
            }
        }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        var addr = in6_addr()
        return stripped.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr) == 1
        }
        #else
        return false
        #endif
    }

    private static func isValidStrictIPv4DottedQuad(_ address: String) -> Bool {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else {
            return false
        }
        for octet in octets {
            guard !octet.isEmpty,
                  octet.utf8.count <= 3,
                  octet.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  !(octet.utf8.count > 1 && octet.hasPrefix("0")),
                  let value = Int(octet),
                  (0...255).contains(value)
            else {
                return false
            }
        }
        return true
    }

    private static func validateDomainReason(_ domain: String) -> String? {
        if domain.isEmpty {
            return "Domain must not be empty"
        }
        if containsControlOrWhitespace(domain) {
            return "Domain must not contain whitespace"
        }
        if domain.contains("://")
            || domain.contains("/")
            || domain.contains(":")
            || domain.contains("?")
            || domain.contains("#")
            || domain.contains("@")
        {
            return "Domain must be a bare hostname without scheme, userinfo, port, path, query, or fragment"
        }
        if domain.contains("*") {
            return "Domain must not contain wildcards"
        }
        if domain.utf8.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) {
            return "Domain must be lowercase"
        }
        if domain.utf8.count > 253 {
            return "Domain exceeds maximum length of 253 characters"
        }
        if domain.hasPrefix(".") || domain.hasSuffix(".") {
            return "Domain must not start or end with a dot"
        }
        for byte in domain.utf8 {
            let isLowerAlpha = byte >= 0x61 && byte <= 0x7A
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isHyphenOrDot = byte == 0x2D || byte == 0x2E
            if !isLowerAlpha && !isDigit && !isHyphenOrDot {
                return "Domain contains invalid characters; only lowercase ASCII letters, digits, hyphens, and dots are permitted"
            }
        }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            if label.isEmpty {
                return "Domain must not contain empty labels ('..')"
            }
            if label.utf8.count > 63 {
                return "Domain label exceeds maximum length of 63 characters"
            }
            if label.hasPrefix("-") || label.hasSuffix("-") {
                return "Domain label must not start or end with a hyphen"
            }
        }
        let allNumeric = domain.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }
        if allNumeric {
            guard labels.count == 4 else {
                return "All-numeric domain must be a valid dotted-quad IPv4 address"
            }
            for label in labels {
                if label.utf8.count > 3 || (label.utf8.count > 1 && label.hasPrefix("0")) {
                    return "IPv4 octet '\(label)' is invalid"
                }
                guard let octet = Int(label), (0...255).contains(octet) else {
                    return "IPv4 octet '\(label)' is out of range 0...255"
                }
            }
        }
        return nil
    }
}
