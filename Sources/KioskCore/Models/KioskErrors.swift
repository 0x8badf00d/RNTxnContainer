import Foundation

public enum KioskConfigError: Error, Sendable, Equatable, LocalizedError {
    case emptyRequiredField(field: String)
    case emptyScopes
    case invalidScope(index: Int)
    case invalidURL(field: String, reason: String)
    case insecureURLNotAllowed(field: String, environment: KioskDeviceConfig.Environment)
    case invalidRedirectURI(reason: String)
    case emptyAllowedInternalDomains
    case invalidDomain(field: String, domain: String, reason: String)
    case overlappingDomains([String])
    case invalidNumericValue(field: String, reason: String)
    case invalidTimeclockIntervalRelationship(pollIntervalMs: Int64, offlineLogoutThresholdMs: Int64)

    public var errorDescription: String? {
        switch self {
        case .emptyRequiredField(let field):
            return "Required configuration field '\(field)' must not be empty."
        case .emptyScopes:
            return "PFed configuration scopes must contain at least one scope."
        case .invalidScope(let index):
            return "PFed configuration scope at index \(index) must not be empty or whitespace."
        case .invalidURL(let field, let reason):
            return "Configuration URL '\(field)' is invalid: \(reason)."
        case .insecureURLNotAllowed(let field, let environment):
            return "Insecure HTTP URL for '\(field)' is not allowed in '\(environment.rawValue)' environment; HTTPS is required."
        case .invalidRedirectURI(let reason):
            return "PFed redirectUri is invalid: \(reason)."
        case .emptyAllowedInternalDomains:
            return "Network configuration 'allowedInternalDomains' must not be empty."
        case .invalidDomain(let field, let domain, let reason):
            return "Invalid domain '\(domain)' in '\(field)': \(reason)."
        case .overlappingDomains(let domains):
            return "Internal and public asset domain allowlists must be disjoint; overlapping domains: \(domains.joined(separator: ", "))."
        case .invalidNumericValue(let field, let reason):
            return "Configuration value '\(field)' is invalid: \(reason)."
        case .invalidTimeclockIntervalRelationship(let pollIntervalMs, let offlineLogoutThresholdMs):
            return "timeclock.pollIntervalMs (\(pollIntervalMs)) must be strictly less than timeclock.offlineLogoutThresholdMs (\(offlineLogoutThresholdMs))."
        }
    }
}

public enum KioskAuthError: Error, Sendable, Equatable, LocalizedError {
    case cancelled
    case disallowedNavigation(host: String?)
    case stateMismatch
    case missingAuthorizationCode
    case oauthProviderError(code: String)
    case invalidCallbackURI
    case tokenExchangeFailed(statusCode: Int)
    case invalidTokenResponse(reason: String)
    case invalidGrant
    case tokenRefreshFailed(reason: String)
    case notAuthenticated
    case staleAuthGeneration
    case invalidJWT(reason: String)
    case missingRequiredClaim(claim: String)
    case revocationFailed(statusCode: Int?)
    case loginAlreadyInProgress
    case notClockedIn
    case webViewPresentationFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Associate authentication was cancelled."
        case .disallowedNavigation(let host):
            return "Disallowed OAuth WebView navigation to host '\(host ?? "<none>")'."
        case .stateMismatch:
            return "OAuth callback state parameter did not match expected CSRF state."
        case .missingAuthorizationCode:
            return "OAuth callback did not contain an authorization code."
        case .oauthProviderError(let code):
            return "Identity provider returned OAuth error code '\(code)'."
        case .invalidCallbackURI:
            return "OAuth callback URI was malformed or did not match configured redirect URI."
        case .tokenExchangeFailed(let statusCode):
            return "OAuth token exchange failed with HTTP status \(statusCode)."
        case .invalidTokenResponse(let reason):
            return "OAuth token response was invalid: \(reason)."
        case .invalidGrant:
            return "OAuth refresh grant was rejected by identity provider (invalid_grant)."
        case .tokenRefreshFailed(let reason):
            return "OAuth token refresh failed: \(reason)."
        case .notAuthenticated:
            return "No associate is currently authenticated."
        case .staleAuthGeneration:
            return "OAuth operation was superseded by a newer associate authentication generation."
        case .invalidJWT(let reason):
            return "JWT parsing failed: \(reason)."
        case .missingRequiredClaim(let claim):
            return "Required JWT claim '\(claim)' was missing or empty."
        case .revocationFailed(let statusCode):
            if let statusCode {
                return "OAuth token revocation failed with HTTP status \(statusCode)."
            }
            return "OAuth token revocation failed due to network error."
        case .loginAlreadyInProgress:
            return "An interactive associate login is already in progress."
        case .notClockedIn:
            return "Associate is not currently clocked in according to Time & Attendance."
        case .webViewPresentationFailed(let reason):
            return "Unable to present disposable OAuth WebView: \(reason)."
        }
    }
}

public enum KioskTimeclockError: Error, Sendable, Equatable, LocalizedError {
    case unauthorized
    case httpError(statusCode: Int)
    case invalidResponse(reason: String)
    case networkUnavailable(reason: String)
    case deviceBindFailed(statusCode: Int?)
    case offlineThresholdExceeded(elapsedMs: Int64, thresholdMs: Int64)

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Timeclock status request was rejected with HTTP 401 Unauthorized."
        case .httpError(let statusCode):
            return "Timeclock status request failed with HTTP status \(statusCode)."
        case .invalidResponse(let reason):
            return "Timeclock status response was invalid: \(reason)."
        case .networkUnavailable(let reason):
            return "Timeclock service was unreachable: \(reason)."
        case .deviceBindFailed(let statusCode):
            if let statusCode {
                return "Timeclock device bind request failed with HTTP status \(statusCode)."
            }
            return "Timeclock device bind request failed due to network error."
        case .offlineThresholdExceeded(let elapsedMs, let thresholdMs):
            return "Timeclock service remained unreachable for \(elapsedMs) ms, exceeding threshold of \(thresholdMs) ms."
        }
    }
}

public enum KioskNetworkError: Error, Sendable, Equatable, LocalizedError {
    case blockedHost(host: String?)
    case invalidURL
    case sessionCancelled(sessionId: String)
    case noActiveCustomerSession
    case staleSession(requestSessionId: String, activeSessionId: String?)
    case redirectBlocked(host: String?)
    case tooManyRedirects(limit: Int)
    case unauthorizedNotRetryable(reason: String)
    case transportFailure(reason: String)
    case authenticationUnavailable

    public var errorDescription: String? {
        switch self {
        case .blockedHost(let host):
            return "Network request blocked for non-allowlisted host '\(host ?? "<none>")'."
        case .invalidURL:
            return "Network request URL was invalid."
        case .sessionCancelled(let sessionId):
            return "Network request was cancelled due to customer session '\(sessionId)' teardown."
        case .noActiveCustomerSession:
            return "Customer network request rejected because no active customer session exists."
        case .staleSession(let requestSessionId, let activeSessionId):
            return "Customer network request for retiring session '\(requestSessionId)' rejected (active session: '\(activeSessionId ?? "<none>")')."
        case .redirectBlocked(let host):
            return "HTTP redirect blocked to non-allowlisted host '\(host ?? "<none>")'."
        case .tooManyRedirects(let limit):
            return "HTTP request exceeded maximum redirect limit (\(limit))."
        case .unauthorizedNotRetryable(let reason):
            return "HTTP 401 response could not be retried: \(reason)."
        case .transportFailure(let reason):
            return "HTTP transport failed: \(reason)."
        case .authenticationUnavailable:
            return "Associate authentication token was unavailable for internal API request."
        }
    }
}

public enum KioskLifecycleError: Error, Sendable, Equatable, LocalizedError {
    case invalidStateTransition(from: String, event: String)
    case laneClosed(reason: String)
    case runtimeBootFailed(sessionId: String, reason: String)
    case staleSessionAction(sessionId: String)
    case notConfigured

    public var errorDescription: String? {
        switch self {
        case .invalidStateTransition(let from, let event):
            return "Invalid kiosk lifecycle transition from state '\(from)' on event '\(event)'."
        case .laneClosed(let reason):
            return "Kiosk lane is closed: \(reason)."
        case .runtimeBootFailed(let sessionId, let reason):
            return "Failed to boot customer runtime for session '\(sessionId)': \(reason)."
        case .staleSessionAction(let sessionId):
            return "Ignored lifecycle action for non-current customer session '\(sessionId)'."
        case .notConfigured:
            return "Kiosk host has not been configured."
        }
    }
}

public enum KioskStorageError: Error, Sendable, Equatable, LocalizedError {
    case keychainOperationFailed(status: Int32, operation: String)
    case encodingFailed(reason: String)
    case decodingFailed(reason: String)
    case persistenceFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .keychainOperationFailed(let status, let operation):
            return "Keychain operation '\(operation)' failed with OSStatus \(status)."
        case .encodingFailed(let reason):
            return "Failed to encode persisted record: \(reason)."
        case .decodingFailed(let reason):
            return "Failed to decode persisted record: \(reason)."
        case .persistenceFailed(let reason):
            return "Storage persistence failed: \(reason)."
        }
    }
}

public enum KioskVerificationError: Error, Sendable, Equatable, LocalizedError {
    case baselineNotCaptured
    case filesystemInspectionFailed(reason: String)
    case isolationViolation(summary: String)

    public var errorDescription: String? {
        switch self {
        case .baselineNotCaptured:
            return "Sandbox verification baseline must be captured before verifying isolation."
        case .filesystemInspectionFailed(let reason):
            return "Filesystem sandbox inspection failed: \(reason)."
        case .isolationViolation(let summary):
            return "Session isolation violation detected: \(summary)."
        }
    }
}
