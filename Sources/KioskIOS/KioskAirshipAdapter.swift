#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Configuration passed to the Airship SDK client.
///
/// Always enforces `isChannelCaptureEnabled = false` so Airship never writes `ua:<channelId>`
/// to `UIPasteboard` on repeated app foregrounds (PRD §4 FR-2, §5.2).
@available(iOS 16.0, *)
public struct KioskAirshipConfiguration: Sendable, Equatable {
    public let appKey: String
    public let appSecret: String
    public var isChannelCaptureEnabled: Bool

    public init(appKey: String, appSecret: String) {
        self.appKey = appKey
        self.appSecret = appSecret
        self.isChannelCaptureEnabled = false
    }
}

/// Lightweight abstraction over the Airship iOS SDK so `KioskIOS` compiles with zero external
/// SwiftPM dependencies while allowing host apps to inject the real Airship SDK client.
@available(iOS 16.0, *)
public protocol KioskAirshipSDKClient: Sendable {
    var channelId: String? { get async }
    func configure(with configuration: KioskAirshipConfiguration)
    func identifyContact(_ namedUserId: String) async throws
    func resetContact() async throws
}

/// Default in-memory fallback client used when no external Airship SDK client is injected.
@available(iOS 16.0, *)
public final class NoOpAirshipSDKClient: KioskAirshipSDKClient, @unchecked Sendable {
    private let channelIdBox: LockedBox<String?>
    private let namedUserBox = LockedBox<String?>(nil)
    private let configurationBox = LockedBox<KioskAirshipConfiguration?>(nil)

    public init(channelId: String? = nil) {
        self.channelIdBox = LockedBox(channelId)
    }

    public var channelId: String? {
        get async { channelIdBox.read() }
    }

    public var appliedConfiguration: KioskAirshipConfiguration? {
        configurationBox.read()
    }

    public var currentNamedUserId: String? {
        namedUserBox.read()
    }

    public func configure(with configuration: KioskAirshipConfiguration) {
        var safeConfig = configuration
        safeConfig.isChannelCaptureEnabled = false
        configurationBox.write(safeConfig)
    }

    public func identifyContact(_ namedUserId: String) async throws {
        namedUserBox.write(namedUserId)
    }

    public func resetContact() async throws {
        namedUserBox.write(nil)
    }
}

/// Native iOS implementation of ``AirshipBridge`` for associate shift-sync wake-up signals.
///
/// Security invariants:
/// - Explicitly enforces `isChannelCaptureEnabled = false` so `UIPasteboard` is never polluted.
/// - Treats APNs `content-available: 1` silent pushes strictly as wake-up tickles — never trusts
///   push payload shift status directly (the caller verifies shift status over HTTPS via Timeclock).
@available(iOS 16.0, *)
public final class KioskAirshipAdapter: AirshipBridge, @unchecked Sendable {
    private let client: any KioskAirshipSDKClient
    private let logger: KioskLogger
    private let tickleHandlerBox = LockedBox<(@Sendable () -> Void)?>(nil)

    public init(
        client: any KioskAirshipSDKClient = NoOpAirshipSDKClient(),
        configuration: KioskAirshipConfiguration? = nil,
        logger: KioskLogger = KioskLogger(category: "KioskIOS.Airship")
    ) {
        self.client = client
        self.logger = logger

        if var config = configuration {
            config.isChannelCaptureEnabled = false
            client.configure(with: config)
        } else {
            var defaultConfig = KioskAirshipConfiguration(appKey: "", appSecret: "")
            defaultConfig.isChannelCaptureEnabled = false
            client.configure(with: defaultConfig)
        }
    }

    public func configure(appKey: String, appSecret: String) {
        var config = KioskAirshipConfiguration(appKey: appKey, appSecret: appSecret)
        config.isChannelCaptureEnabled = false
        client.configure(with: config)
    }

    public var channelId: String? {
        get async {
            await client.channelId
        }
    }

    public func identifyAssociate(_ associateId: String) async throws {
        try await client.identifyContact(associateId)
        logger.info("Associated Airship contact with signed-in associate.")
    }

    public func resetAssociate() async throws {
        try await client.resetContact()
        logger.info("Reset Airship contact on associate logout.")
    }

    public func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void) {
        tickleHandlerBox.write(handler)
    }

    /// Entry point for `UIApplicationDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    ///
    /// Inspects `aps["content-available"] == 1` and invokes the registered tickle handler strictly
    /// as a wake-up signal without trusting any shift status embedded in the notification payload.
    @discardableResult
    public func handleRemoteNotification(userInfo: [AnyHashable: Any]) -> UIBackgroundFetchResult {
        guard let aps = userInfo["aps"] as? [AnyHashable: Any] else {
            return .noData
        }

        let contentAvailable: Int
        if let intValue = aps["content-available"] as? Int {
            contentAvailable = intValue
        } else if let numberValue = aps["content-available"] as? NSNumber {
            contentAvailable = numberValue.intValue
        } else {
            contentAvailable = 0
        }

        guard contentAvailable == 1 else {
            return .noData
        }

        logger.info("Received silent push wake-up tickle; dispatching shift verification trigger.")
        tickleHandlerBox.read()?()
        return .newData
    }

    private struct ObserverTokenBox: @unchecked Sendable {
        let rawToken: NSObjectProtocol
    }

    /// Observes `UIApplication.willEnterForegroundNotification` to trigger a fallback shift check.
    @discardableResult
    public func observeForegroundWakeups(
        _ handler: @escaping @Sendable () -> Void
    ) -> any KioskCancellable {
        let token = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            handler()
        }
        let tokenBox = LockedBox<ObserverTokenBox?>(ObserverTokenBox(rawToken: token))
        return AnyKioskCancellable {
            if let existing = tokenBox.exchange(nil) {
                NotificationCenter.default.removeObserver(existing.rawToken)
            }
        }
    }
}
#endif
