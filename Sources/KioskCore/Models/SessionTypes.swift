import Foundation

public enum SessionEndReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case completed = "COMPLETED"
    case canceled = "CANCELED"
    case error = "ERROR"
}

public enum AssociateStateHeader: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    public static let headerName = "X-Kiosk-Associate-State"

    case active = "ACTIVE"
    case draining = "DRAINING"
}

public enum AssociateSessionState: Sendable, Equatable {
    case bootingShell
    case loggedOut
    case authenticating
    case active(AssociateProfile)
    case draining(AssociateProfile, drainDeadlineMonotonicMs: Int64)
    case loggingOut
    case laneClosed(reason: String)
}

public enum CustomerSessionState: Sendable, Equatable {
    case unmounted
    case booting(sessionId: String)
    case ready(sessionId: String)
    case active(sessionId: String, startedMonotonicMs: Int64)
    case tearingDown(sessionId: String)

    public var sessionId: String? {
        switch self {
        case .unmounted:
            return nil
        case .booting(let sessionId),
             .ready(let sessionId),
             .active(let sessionId, _),
             .tearingDown(let sessionId):
            return sessionId
        }
    }
}

public enum ShiftStatus: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case clockedIn = "CLOCKED_IN"
    case clockedOut = "CLOCKED_OUT"
}

public enum ShiftSyncTrigger: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case postLogin
    case airshipPush
    case foreground
    case periodicPoll
}

public struct CrashRecord: Sendable, Equatable, Hashable, Codable {
    public let monotonicMs: Int64
    public let bootSessionId: String
    public let reason: String

    public init(
        monotonicMs: Int64,
        bootSessionId: String,
        reason: String
    ) {
        self.monotonicMs = monotonicMs
        self.bootSessionId = bootSessionId
        self.reason = reason
    }
}

public enum KioskMetricValue: Sendable, Equatable, Hashable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    public static func int64(_ value: Int64) -> KioskMetricValue {
        .int(Int(clamping: value))
    }
}

public typealias KioskHostMetricHandler = @Sendable (
    _ name: String,
    _ attributes: [String: KioskMetricValue]
) -> Void

/// Canonical PII-free `onHostMetric` event names (all 20 events from `PROJECT.md`).
public enum KioskMetricName: String, Sendable, Equatable, Hashable, CaseIterable {
    case sessionActivated = "kiosk.session.activated"
    case sessionEnded = "kiosk.session.ended"
    case sessionRecoveryMs = "kiosk.session.recovery_ms"
    case sessionIdleTimeout = "kiosk.session.idle_timeout"
    case sessionHoldWatchdogExpired = "kiosk.session.hold_watchdog_expired"
    case associateLoginSucceeded = "kiosk.associate.login_succeeded"
    case associateLoginFailed = "kiosk.associate.login_failed"
    case associateLogout = "kiosk.associate.logout"
    case timeclockPoll = "kiosk.timeclock.poll"
    case timeclockDrainStarted = "kiosk.timeclock.drain_started"
    case timeclockDrainExpired = "kiosk.timeclock.drain_expired"
    case timeclockOfflineLogout = "kiosk.timeclock.offline_logout"
    case authTokenRefresh = "kiosk.auth.token_refresh"
    case authTokenRevoke = "kiosk.auth.token_revoke"
    case networkHostBlocked = "kiosk.network.host_blocked"
    case networkRedirectAuthStripped = "kiosk.network.redirect_auth_stripped"
    case crashRecorded = "kiosk.crash.recorded"
    case crashCircuitBreakerTripped = "kiosk.crash.circuit_breaker_tripped"
    case crashCircuitBreakerCleared = "kiosk.crash.circuit_breaker_cleared"
    case crashCircuitBreakerManualReset = "kiosk.crash.circuit_breaker_manual_reset"
}
