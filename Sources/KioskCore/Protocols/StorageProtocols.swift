import Foundation

public protocol SecureTokenStore: Sendable {
    func saveTokens(_ tokens: OAuthTokens) throws
    func loadTokens() throws -> OAuthTokens?

    /// Deletes active OAuth tokens/claims while PRESERVING any queued `pendingRevocationToken`.
    func deleteTokens() throws

    /// Persists at most ONE pending revocation refresh token (replacing any previous queued token).
    func savePendingRevocationToken(_ refreshToken: String) throws
    func loadPendingRevocationToken() throws -> String?
    func deletePendingRevocationToken() throws

    /// Returns all currently stored account keys within the kiosk auth Keychain namespace.
    func snapshotAuthNamespaceKeys() throws -> Set<String>

    /// Deletes ALL items in the kiosk auth Keychain namespace (both active tokens AND `pendingRevocationToken`).
    func wipeAuthNamespace() throws
}

public protocol CrashRecordStore: Sendable {
    func loadCrashRecords() throws -> [CrashRecord]
    func saveCrashRecords(_ records: [CrashRecord]) throws
    func clearCrashRecords() throws
}

public protocol SandboxInspector: Sendable {
    /// Captures normalized relative file paths in the app sandbox, excluding `excludedSubpaths`
    /// (e.g., public CDN cache directory and Native Shell crash-breaker metadata).
    func captureFilesystemSnapshot(excludedSubpaths: Set<String>) throws -> Set<String>

    /// Returns all account keys present in the kiosk Keychain auth namespace.
    func captureKeychainAuthKeys() throws -> Set<String>

    /// Returns the number of HTTP cookies present in shared cookie storage.
    func captureHTTPCookieCount() throws -> Int

    /// Returns cached URL strings present in `URLCache` whose host matches `internalDomains`.
    func captureInternalCachedURLs(internalDomains: Set<String>) throws -> Set<String>

    /// Returns `true` if the OS clipboard (`UIPasteboard.general`) contains any items.
    func captureClipboardHasContent() async -> Bool
}
