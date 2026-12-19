import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Structured isolation violation item reported by `SandboxSnapshotVerifier`.
public enum IsolationViolation: Sendable, Equatable, Hashable {
    case baselineNotCaptured
    case residualFilesystemPaths(Set<String>)
    case residualKeychainAuthKeys(Set<String>)
    case residualHTTPCookies(count: Int)
    case residualInternalCachedURLs(Set<String>)
    case residualClipboardContent
    case inspectionFailed(component: String, reason: String)
}

/// Detailed isolation diff returned by `SandboxSnapshotVerifier` after customer teardown or associate logout.
public struct IsolationVerificationResult: Sendable, Equatable {
    public let isClean: Bool
    public let baselineWasCaptured: Bool
    public let unexpectedFilesystemPaths: Set<String>
    public let unexpectedKeychainAuthKeys: Set<String>
    public let httpCookieCount: Int
    public let unexpectedInternalCachedURLs: Set<String>
    public let clipboardHasContent: Bool
    public let inspectionErrors: [String]
    public let violations: [IsolationViolation]

    /// Alias for `unexpectedFilesystemPaths`.
    public var residualFiles: Set<String> { unexpectedFilesystemPaths }

    /// Alias for `unexpectedKeychainAuthKeys`.
    public var residualKeychainKeys: Set<String> { unexpectedKeychainAuthKeys }

    public init(
        isClean: Bool,
        baselineWasCaptured: Bool,
        unexpectedFilesystemPaths: Set<String>,
        unexpectedKeychainAuthKeys: Set<String>,
        httpCookieCount: Int,
        unexpectedInternalCachedURLs: Set<String>,
        clipboardHasContent: Bool,
        inspectionErrors: [String] = [],
        violations: [IsolationViolation] = []
    ) {
        self.isClean = isClean
        self.baselineWasCaptured = baselineWasCaptured
        self.unexpectedFilesystemPaths = unexpectedFilesystemPaths
        self.unexpectedKeychainAuthKeys = unexpectedKeychainAuthKeys
        self.httpCookieCount = httpCookieCount
        self.unexpectedInternalCachedURLs = unexpectedInternalCachedURLs
        self.clipboardHasContent = clipboardHasContent
        self.inspectionErrors = inspectionErrors
        self.violations = violations
    }

    public var summary: String {
        if isClean {
            return "Sandbox isolation verified clean."
        }
        var parts: [String] = []
        if !baselineWasCaptured {
            parts.append("baseline not captured")
        }
        if !unexpectedFilesystemPaths.isEmpty {
            parts.append("residualFiles=\(unexpectedFilesystemPaths.sorted().joined(separator: ","))")
        }
        if !unexpectedKeychainAuthKeys.isEmpty {
            parts.append("residualKeychainKeys=\(unexpectedKeychainAuthKeys.sorted().joined(separator: ","))")
        }
        if httpCookieCount > 0 {
            parts.append("httpCookieCount=\(httpCookieCount)")
        }
        if !unexpectedInternalCachedURLs.isEmpty {
            parts.append("internalCachedURLs=\(unexpectedInternalCachedURLs.sorted().joined(separator: ","))")
        }
        if clipboardHasContent {
            parts.append("clipboardHasContent=true")
        }
        if !inspectionErrors.isEmpty {
            parts.append("inspectionErrors=\(inspectionErrors.joined(separator: "; "))")
        }
        return "Isolation violations: \(parts.joined(separator: " | "))"
    }
}

/// Debug/CI sandbox, Keychain, cookie, internal `URLCache`, and clipboard snapshot verifier (PRD §7).
///
/// Captures a clean filesystem baseline (excluding `excludedSubpaths` such as public CDN image cache
/// and shell crash-breaker metadata), then verifies zero residual customer or associate state after
/// teardown or logout. Fails closed on missing baseline or any inspection error.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class SandboxSnapshotVerifier: Sendable {
    private struct BaselineState: Sendable {
        var filesystemPaths: Set<String>?
        var captureError: String?
    }

    private let inspector: any SandboxInspector
    private let internalDomains: Set<String>
    private let excludedSubpaths: Set<String>
    private let baseline = LockedBox(BaselineState())

    public init(
        inspector: any SandboxInspector,
        internalDomains: Set<String>,
        excludedSubpaths: Set<String> = []
    ) {
        self.inspector = inspector
        self.internalDomains = Set(
            internalDomains
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        self.excludedSubpaths = excludedSubpaths
    }

    /// Captures the clean baseline filesystem snapshot (excluding `excludedSubpaths`).
    public func captureBaseline() {
        do {
            let paths = try inspector.captureFilesystemSnapshot(excludedSubpaths: excludedSubpaths)
            baseline.write(BaselineState(filesystemPaths: paths, captureError: nil))
        } catch {
            baseline.write(
                BaselineState(
                    filesystemPaths: nil,
                    captureError: "baseline filesystem capture failed: \(error.localizedDescription)"
                )
            )
        }
    }

    /// Synchronously verifies zero residual customer state after customer session teardown.
    ///
    /// Does NOT require the Keychain auth namespace to be empty because the associate remains logged in.
    public func verifyCleanAfterCustomerTeardown() -> IsolationVerificationResult {
        let clipboardHasContent = captureClipboardSynchronously()
        return evaluateVerification(
            requireEmptyKeychain: false,
            clipboardHasContent: clipboardHasContent
        )
    }

    /// Synchronously verifies zero residual customer AND associate state after associate logout.
    ///
    /// Enforces an empty Keychain auth namespace in addition to all customer teardown checks.
    public func verifyCleanAfterAssociateLogout() -> IsolationVerificationResult {
        let clipboardHasContent = captureClipboardSynchronously()
        return evaluateVerification(
            requireEmptyKeychain: true,
            clipboardHasContent: clipboardHasContent
        )
    }

    /// Async equivalent of `verifyCleanAfterCustomerTeardown()` safe for `@MainActor` iOS callers.
    public func verifyCleanAfterCustomerTeardownAsync() async -> IsolationVerificationResult {
        let clipboardHasContent = await inspector.captureClipboardHasContent()
        return evaluateVerification(
            requireEmptyKeychain: false,
            clipboardHasContent: clipboardHasContent
        )
    }

    /// Async equivalent of `verifyCleanAfterAssociateLogout()` safe for `@MainActor` iOS callers.
    public func verifyCleanAfterAssociateLogoutAsync() async -> IsolationVerificationResult {
        let clipboardHasContent = await inspector.captureClipboardHasContent()
        return evaluateVerification(
            requireEmptyKeychain: true,
            clipboardHasContent: clipboardHasContent
        )
    }

    /// Throwing debug/CI assertion helper for customer session teardown.
    public func assertCleanAfterCustomerTeardown() throws {
        let result = verifyCleanAfterCustomerTeardown()
        try throwIfUnclean(result)
    }

    /// Throwing debug/CI assertion helper for associate logout.
    public func assertCleanAfterAssociateLogout() throws {
        let result = verifyCleanAfterAssociateLogout()
        try throwIfUnclean(result)
    }

    // MARK: - Private Verification Core

    private func evaluateVerification(
        requireEmptyKeychain: Bool,
        clipboardHasContent: Bool
    ) -> IsolationVerificationResult {
        let snapshot = baseline.read()
        var violations: [IsolationViolation] = []
        var inspectionErrors: [String] = []

        if let captureError = snapshot.captureError {
            inspectionErrors.append(captureError)
            violations.append(.inspectionFailed(component: "baseline", reason: captureError))
        }

        let baselineWasCaptured = snapshot.filesystemPaths != nil
        if !baselineWasCaptured {
            violations.append(.baselineNotCaptured)
        }

        // 1. Filesystem diff
        var unexpectedFilesystemPaths: Set<String> = []
        do {
            let currentPaths = try inspector.captureFilesystemSnapshot(excludedSubpaths: excludedSubpaths)
            if let baselinePaths = snapshot.filesystemPaths {
                unexpectedFilesystemPaths = currentPaths.subtracting(baselinePaths)
                if !unexpectedFilesystemPaths.isEmpty {
                    violations.append(.residualFilesystemPaths(unexpectedFilesystemPaths))
                }
            }
        } catch {
            let reason = error.localizedDescription
            inspectionErrors.append("filesystem: \(reason)")
            violations.append(.inspectionFailed(component: "filesystem", reason: reason))
        }

        // 2. Keychain auth namespace (enforced only on associate logout)
        var unexpectedKeychainAuthKeys: Set<String> = []
        if requireEmptyKeychain {
            do {
                let keys = try inspector.captureKeychainAuthKeys()
                unexpectedKeychainAuthKeys = keys
                if !keys.isEmpty {
                    violations.append(.residualKeychainAuthKeys(keys))
                }
            } catch {
                let reason = error.localizedDescription
                inspectionErrors.append("keychain: \(reason)")
                violations.append(.inspectionFailed(component: "keychain", reason: reason))
            }
        }

        // 3. HTTP cookies (NO_COOKIES)
        var httpCookieCount = 0
        do {
            httpCookieCount = try inspector.captureHTTPCookieCount()
            if httpCookieCount > 0 {
                violations.append(.residualHTTPCookies(count: httpCookieCount))
            }
        } catch {
            let reason = error.localizedDescription
            inspectionErrors.append("cookies: \(reason)")
            violations.append(.inspectionFailed(component: "cookies", reason: reason))
        }

        // 4. Internal domain URLCache entries
        var unexpectedInternalCachedURLs: Set<String> = []
        do {
            let cached = try inspector.captureInternalCachedURLs(internalDomains: internalDomains)
            unexpectedInternalCachedURLs = cached
            if !cached.isEmpty {
                violations.append(.residualInternalCachedURLs(cached))
            }
        } catch {
            let reason = error.localizedDescription
            inspectionErrors.append("urlCache: \(reason)")
            violations.append(.inspectionFailed(component: "urlCache", reason: reason))
        }

        // 5. OS clipboard
        if clipboardHasContent {
            violations.append(.residualClipboardContent)
        }

        let isClean = baselineWasCaptured
            && unexpectedFilesystemPaths.isEmpty
            && unexpectedKeychainAuthKeys.isEmpty
            && httpCookieCount == 0
            && unexpectedInternalCachedURLs.isEmpty
            && !clipboardHasContent
            && inspectionErrors.isEmpty

        return IsolationVerificationResult(
            isClean: isClean,
            baselineWasCaptured: baselineWasCaptured,
            unexpectedFilesystemPaths: unexpectedFilesystemPaths,
            unexpectedKeychainAuthKeys: unexpectedKeychainAuthKeys,
            httpCookieCount: httpCookieCount,
            unexpectedInternalCachedURLs: unexpectedInternalCachedURLs,
            clipboardHasContent: clipboardHasContent,
            inspectionErrors: inspectionErrors,
            violations: violations
        )
    }

    private func captureClipboardSynchronously() -> Bool {
        let inspector = self.inspector
        let resultBox = LockedBox(false)
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached {
            let hasContent = await inspector.captureClipboardHasContent()
            resultBox.write(hasContent)
            semaphore.signal()
        }

        semaphore.wait()
        return resultBox.read()
    }

    private func throwIfUnclean(_ result: IsolationVerificationResult) throws {
        if !result.baselineWasCaptured {
            throw KioskVerificationError.baselineNotCaptured
        }
        if !result.inspectionErrors.isEmpty {
            throw KioskVerificationError.filesystemInspectionFailed(
                reason: result.inspectionErrors.joined(separator: "; ")
            )
        }
        if !result.isClean {
            throw KioskVerificationError.isolationViolation(summary: result.summary)
        }
    }
}
