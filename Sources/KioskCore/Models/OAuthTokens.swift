import Foundation

public struct OAuthTokens: Sendable, Equatable, Codable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let accessToken: String
    public let refreshToken: String?
    public let idToken: String?
    public let expiresAtMonotonicMs: Int64
    public let scope: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        idToken: String? = nil,
        expiresAtMonotonicMs: Int64,
        scope: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.expiresAtMonotonicMs = expiresAtMonotonicMs
        self.scope = scope
    }

    /// Returns `true` when the access token is expired or within `proactiveRefreshBufferSec`
    /// of expiry on the monotonic clock (overflow-safe).
    public func isExpiredOrNearExpiry(
        nowMonotonicMs: Int64,
        proactiveRefreshBufferSec: Int64 = 0
    ) -> Bool {
        let clampedBufferSec = max(0, proactiveRefreshBufferSec)
        let (bufferMs, mulOverflow) = clampedBufferSec.multipliedReportingOverflow(by: 1_000)
        if mulOverflow { return true }
        let (thresholdMs, addOverflow) = nowMonotonicMs.addingReportingOverflow(bufferMs)
        if addOverflow { return true }
        return thresholdMs >= expiresAtMonotonicMs
    }

    public var description: String {
        let refreshState = refreshToken == nil ? "nil" : "[REDACTED]"
        let idState = idToken == nil ? "nil" : "[REDACTED]"
        let scopeValue = scope ?? "nil"
        return "OAuthTokens(accessToken: [REDACTED], refreshToken: \(refreshState), idToken: \(idState), expiresAtMonotonicMs: \(expiresAtMonotonicMs), scope: \(scopeValue))"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "accessToken": "[REDACTED]",
                "refreshToken": refreshToken == nil ? "nil" : "[REDACTED]",
                "idToken": idToken == nil ? "nil" : "[REDACTED]",
                "expiresAtMonotonicMs": expiresAtMonotonicMs,
                "scope": scope as Any,
            ],
            displayStyle: .struct
        )
    }
}
