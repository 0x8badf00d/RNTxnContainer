#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Native iOS implementation of ``SandboxInspector`` (PRD §7 Debug Sandbox & Keychain Snapshot Assert).
///
/// Inspects:
/// - App sandbox filesystem paths (normalized relative to container root, respecting `excludedSubpaths`
///   such as the public CDN cache directory and crash-breaker metadata).
/// - Kiosk Keychain auth namespace keys via ``SecureTokenStore/snapshotAuthNamespaceKeys()``.
/// - HTTP cookie presence across managed `URLSession` cookie storages and `Library/Cookies` files.
/// - Internal domain `URLCache` leaks across managed `URLCache` instances and session caches.
/// - `UIPasteboard.general` residual clipboard content on `@MainActor`.
@available(iOS 16.0, *)
public final class KioskFilesystemSandboxInspector: SandboxInspector, @unchecked Sendable {
    public typealias SessionsProvider = @Sendable () -> [URLSession]
    public typealias CachesProvider = @Sendable () -> [URLCache]
    public typealias ProbeURLsProvider = @Sendable () -> [URL]

    public let rootDirectory: URL

    private let tokenStore: any SecureTokenStore
    private let managedSessionsProvider: SessionsProvider
    private let managedCachesProvider: CachesProvider
    private let probeURLsProvider: ProbeURLsProvider

    public init(
        rootDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        tokenStore: any SecureTokenStore,
        managedSessionsProvider: @escaping SessionsProvider = { [] },
        managedCachesProvider: @escaping CachesProvider = { [] },
        probeURLsProvider: @escaping ProbeURLsProvider = { [] }
    ) {
        self.rootDirectory = rootDirectory.resolvingSymlinksInPath().standardizedFileURL
        self.tokenStore = tokenStore
        self.managedSessionsProvider = managedSessionsProvider
        self.managedCachesProvider = managedCachesProvider
        self.probeURLsProvider = probeURLsProvider
    }

    public func captureFilesystemSnapshot(excludedSubpaths: Set<String>) throws -> Set<String> {
        let fileManager = FileManager.default
        let normalizedExclusions = Set(excludedSubpaths.map(Self.normalizeRelativePath))

        guard fileManager.fileExists(atPath: rootDirectory.path) else {
            return []
        }

        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            throw KioskVerificationError.filesystemInspectionFailed(
                reason: "Unable to enumerate sandbox root at \(rootDirectory.path)."
            )
        }

        let rootPrefix = rootDirectory.path.hasSuffix("/")
            ? rootDirectory.path
            : rootDirectory.path + "/"

        var snapshot = Set<String>()
        for case let itemURL as URL in enumerator {
            let standardized = itemURL.resolvingSymlinksInPath().standardizedFileURL
            let fullPath = standardized.path
            guard fullPath.hasPrefix(rootPrefix) else {
                continue
            }

            let relativePath = Self.normalizeRelativePath(String(fullPath.dropFirst(rootPrefix.count)))
            if Self.isExcluded(relativePath, excludedSubpaths: normalizedExclusions) {
                if (try? standardized.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            let resourceValues = try? standardized.resourceValues(forKeys: [.isRegularFileKey])
            if resourceValues?.isRegularFile == true {
                snapshot.insert(relativePath)
            }
        }

        return snapshot
    }

    public func captureKeychainAuthKeys() throws -> Set<String> {
        try tokenStore.snapshotAuthNamespaceKeys()
    }

    public func captureHTTPCookieCount() throws -> Int {
        var totalCount = 0

        for session in managedSessionsProvider() {
            if let cookies = session.configuration.httpCookieStorage?.cookies {
                totalCount += cookies.count
            }
        }

        let cookiesDirectory = rootDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Cookies", isDirectory: true)
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: cookiesDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) {
            for fileURL in contents where fileURL.pathExtension.lowercased() == "binarycookies" {
                let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if fileSize > 0 {
                    totalCount += 1
                }
            }
        }

        return totalCount
    }

    public func captureInternalCachedURLs(internalDomains: Set<String>) throws -> Set<String> {
        let normalizedDomains = Set(internalDomains.map { $0.lowercased() })
        guard !normalizedDomains.isEmpty else {
            return []
        }

        var caches: [URLCache] = managedCachesProvider()
        for session in managedSessionsProvider() {
            if let sessionCache = session.configuration.urlCache {
                caches.append(sessionCache)
            }
        }

        var leakedURLs = Set<String>()
        let probeURLs = probeURLsProvider()

        for url in probeURLs {
            guard let host = url.host?.lowercased(), normalizedDomains.contains(host) else {
                continue
            }
            let request = URLRequest(url: url)
            for cache in caches {
                if cache.cachedResponse(for: request) != nil {
                    leakedURLs.insert(url.absoluteString)
                }
            }
        }

        return leakedURLs
    }

    public func captureClipboardHasContent() async -> Bool {
        await MainActor.run {
            let pasteboard = UIPasteboard.general
            return !pasteboard.items.isEmpty
                || pasteboard.hasStrings
                || pasteboard.hasURLs
                || pasteboard.hasImages
                || pasteboard.hasColors
        }
    }

    // MARK: - Path Normalization Helpers

    private static func normalizeRelativePath(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func isExcluded(_ relativePath: String, excludedSubpaths: Set<String>) -> Bool {
        for excluded in excludedSubpaths where !excluded.isEmpty {
            if relativePath == excluded || relativePath.hasPrefix(excluded + "/") {
                return true
            }
        }
        return false
    }
}
#endif
