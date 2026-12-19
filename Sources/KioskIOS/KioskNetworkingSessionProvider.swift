#if os(iOS) && canImport(UIKit)
import Foundation
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif

/// Factory and owner of the 3-way split `URLSession` pools for the kiosk Native Shell.
///
/// Session pools:
/// 1. **Control-Plane (`controlPlaneSession`)**: Ephemeral, zero cookies, zero `URLCache`,
///    dedicated `OperationQueue`. Used exclusively by PFed OAuth, Timeclock, and Boot Sweep so
///    customer session teardowns never cancel associate control-plane traffic.
/// 2. **Customer Internal (`internalCustomerSession`)**: Ephemeral, zero cookies, zero `URLCache`,
///    redirect suppression (`willPerformHTTPRedirection` -> `nil`), and response cache suppression
///    (`willCacheResponse` -> `nil`).
/// 3. **Public Asset CDN (`publicAssetSession`)**: Isolated disk `URLCache` in a dedicated cache
///    directory (`KioskPublicCDNCache`), zero cookies, zero credentials, and redirect suppression
///    so `CustomerNetworkPolicyEngine` validates all redirect hops.
///
/// Also vends per-session `URLSessionConfiguration` instances with `protocolClasses = [KioskURLProtocol.self]`
/// for React Native (`RCTSetCustomNSURLSessionConfigurationProvider`) without ever calling global
/// `URLProtocol.registerClass`.
@available(iOS 16.0, *)
public final class KioskNetworkingSessionProvider: @unchecked Sendable {
    public static let defaultPublicCDNCacheDirectoryName = "KioskPublicCDNCache"
    public static let defaultPublicCDNCacheSubpath = "Library/Caches/KioskPublicCDNCache"

    public let controlPlaneSession: URLSession
    public let internalCustomerSession: URLSession
    public let publicAssetSession: URLSession

    public let publicCDNCache: URLCache
    public let publicCDNCacheSubpath: String
    public let allowlistPolicy: DomainAllowlistPolicy

    public let shellTransport: KioskURLSessionTransport
    public let customerTransport: KioskURLSessionTransport
    public let customerInternalTransport: KioskURLSessionTransport
    public let publicAssetTransport: KioskURLSessionTransport

    private let controlPlaneDelegate: KioskURLSessionDelegate
    private let internalCustomerDelegate: KioskURLSessionDelegate
    private let publicAssetDelegate: KioskURLSessionDelegate

    public init(
        networkConfig: KioskHostConfig.NetworkConfig,
        allowInsecureHTTP: Bool = false,
        publicCDNMemoryCapacity: Int = 16 * 1024 * 1024,
        publicCDNDiskCapacity: Int = 128 * 1024 * 1024,
        publicCDNCacheDirectory: URL? = nil
    ) {
        self.allowlistPolicy = DomainAllowlistPolicy(
            config: networkConfig,
            allowInsecureHTTP: allowInsecureHTTP
        )

        let resolvedCacheDir: URL
        if let publicCDNCacheDirectory {
            resolvedCacheDir = publicCDNCacheDirectory
        } else {
            let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            resolvedCacheDir = cachesRoot.appendingPathComponent(
                Self.defaultPublicCDNCacheDirectoryName,
                isDirectory: true
            )
        }
        try? FileManager.default.createDirectory(
            at: resolvedCacheDir,
            withIntermediateDirectories: true
        )

        self.publicCDNCacheSubpath = Self.defaultPublicCDNCacheSubpath
        self.publicCDNCache = URLCache(
            memoryCapacity: publicCDNMemoryCapacity,
            diskCapacity: publicCDNDiskCapacity,
            directory: resolvedCacheDir
        )

        // 1. Control-Plane Session (PFed, Timeclock, Boot Sweep)
        let controlConfig = URLSessionConfiguration.ephemeral
        controlConfig.httpShouldSetCookies = false
        controlConfig.httpCookieAcceptPolicy = .never
        controlConfig.httpCookieStorage = nil
        controlConfig.urlCache = nil
        controlConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        controlConfig.urlCredentialStorage = nil

        let controlQueue = OperationQueue()
        controlQueue.name = "com.internal.kioskhost.network.controlplane"
        controlQueue.qualityOfService = .userInitiated

        let controlDelegate = KioskURLSessionDelegate(followRedirects: false, suppressCaching: true)
        self.controlPlaneDelegate = controlDelegate
        self.controlPlaneSession = URLSession(
            configuration: controlConfig,
            delegate: controlDelegate,
            delegateQueue: controlQueue
        )

        // 2. Customer Internal API Session (Zero Disk/Memory Cache, Zero Cookies, No Auto-Redirect)
        let internalConfig = URLSessionConfiguration.ephemeral
        internalConfig.httpShouldSetCookies = false
        internalConfig.httpCookieAcceptPolicy = .never
        internalConfig.httpCookieStorage = nil
        internalConfig.urlCache = nil
        internalConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        internalConfig.urlCredentialStorage = nil

        let internalQueue = OperationQueue()
        internalQueue.name = "com.internal.kioskhost.network.customer.internal"
        internalQueue.qualityOfService = .userInitiated

        let internalDelegate = KioskURLSessionDelegate(followRedirects: false, suppressCaching: true)
        self.internalCustomerDelegate = internalDelegate
        self.internalCustomerSession = URLSession(
            configuration: internalConfig,
            delegate: internalDelegate,
            delegateQueue: internalQueue
        )

        // 3. Public Asset CDN Session (Isolated Disk URLCache, Zero Cookies, No Auto-Redirect)
        let publicConfig = URLSessionConfiguration.default
        publicConfig.httpShouldSetCookies = false
        publicConfig.httpCookieAcceptPolicy = .never
        publicConfig.httpCookieStorage = nil
        publicConfig.urlCredentialStorage = nil
        publicConfig.urlCache = self.publicCDNCache
        publicConfig.requestCachePolicy = .useProtocolCachePolicy

        let publicQueue = OperationQueue()
        publicQueue.name = "com.internal.kioskhost.network.customer.publiccdn"
        publicQueue.qualityOfService = .utility

        let publicDelegate = KioskURLSessionDelegate(followRedirects: false, suppressCaching: false)
        self.publicAssetDelegate = publicDelegate
        self.publicAssetSession = URLSession(
            configuration: publicConfig,
            delegate: publicDelegate,
            delegateQueue: publicQueue
        )

        self.shellTransport = KioskURLSessionTransport(session: self.controlPlaneSession)
        self.customerInternalTransport = KioskURLSessionTransport(session: self.internalCustomerSession)
        self.publicAssetTransport = KioskURLSessionTransport(session: self.publicAssetSession)
        self.customerTransport = KioskURLSessionTransport(
            internalSession: self.internalCustomerSession,
            publicAssetSession: self.publicAssetSession,
            policy: self.allowlistPolicy
        )
    }

    /// Creates a per-session ephemeral `URLSessionConfiguration` with `KioskURLProtocol` attached
    /// via `protocolClasses` (never global registration) for React Native's custom session provider.
    public func makeReactNativeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        var protocols = config.protocolClasses ?? []
        protocols.insert(KioskURLProtocol.self, at: 0)
        config.protocolClasses = protocols
        return config
    }

    /// Returns all active `URLSession` instances managed by this provider for sandbox inspection.
    public var managedSessions: [URLSession] {
        [controlPlaneSession, internalCustomerSession, publicAssetSession]
    }

    public func invalidateAll() {
        controlPlaneSession.invalidateAndCancel()
        internalCustomerSession.invalidateAndCancel()
        publicAssetSession.invalidateAndCancel()
    }
}
#endif
