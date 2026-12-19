import Foundation

public protocol AccessTokenProvider: Sendable {
    /// Returns a valid access token, proactively refreshing when monotonic TTL <= `proactiveRefreshBufferSec`.
    func validAccessToken() async throws -> String

    /// Single-flight `401` refresh coordinator: coalesces concurrent callers presenting the same
    /// `failedAccessToken` into a single PFed `/token` grant request. Throws `KioskAuthError.invalidGrant`
    /// if PingFederate rejects the refresh token.
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String
}

public protocol AssociateAuthControlling: AccessTokenProvider {
    func beginInteractiveLogin() async throws -> AssociateProfile
    func logoutAndRevoke(reason: String) async
    func performBootTokenSweep() async
    func drainPendingRevocationIfOnline() async
}

public protocol ShiftSyncControlling: Sendable {
    func start(for associate: AssociateProfile) async
    func stop() async
    func triggerCheck(_ trigger: ShiftSyncTrigger) async
    func verifyShiftImmediately() async throws -> ShiftStatus
}

public protocol LifecycleShiftDelegate: AnyObject, Sendable {
    func handleShiftClockedOut() async
    func handleOfflineFailClosed() async
    func handleUnrecoverableAuthFailure() async
}

public protocol CustomerSessionNetworkController: Sendable {
    func updateActiveCustomerSessionId(_ sessionId: String?)
    func updateAssociateStateHeader(_ state: AssociateStateHeader)
    func cancelAllCustomerRequests(forSessionId sessionId: String)
}
