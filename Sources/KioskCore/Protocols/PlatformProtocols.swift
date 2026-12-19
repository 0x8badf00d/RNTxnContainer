import Foundation

public protocol KioskCancellable: AnyObject, Sendable {
    /// Idempotently cancels or unregisters the underlying resource/listener.
    func cancel()
    /// Kotlin `AutoCloseable` parity alias (PRD §6).
    func close()
}

public extension KioskCancellable {
    func close() {
        cancel()
    }
}

/// Thread-safe, idempotent one-shot closure-backed `KioskCancellable`
/// (invokes its cancellation closure at most once, outside the lock to avoid deadlock).
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class AnyKioskCancellable: KioskCancellable, @unchecked Sendable {
    private let state: LockedBox<(@Sendable () -> Void)?>

    public init(_ onCancel: @escaping @Sendable () -> Void) {
        self.state = LockedBox(onCancel)
    }

    public func cancel() {
        let handler: (@Sendable () -> Void)? = state.withLock { box in
            let current = box
            box = nil
            return current
        }
        handler?()
    }
}

public protocol KioskTelemetrySink: Sendable {
    func emit(name: String, attributes: [String: KioskMetricValue])
}

public extension KioskTelemetrySink {
    func emit(name: String) {
        emit(name: name, attributes: [:])
    }

    func emit(metric: KioskMetricName, attributes: [String: KioskMetricValue] = [:]) {
        emit(name: metric.rawValue, attributes: attributes)
    }
}

public protocol OAuthWebViewPresenter: Sendable {
    /// Presents a disposable in-process `WKWebView` with `WKWebsiteDataStore.nonPersistent()`,
    /// restricts navigation strictly to `allowedHosts` (lowercased) and `redirectScheme` (lowercased),
    /// and destroys/deallocates the `WKWebView` BEFORE returning or throwing.
    @MainActor
    func authenticate(
        authorizeURL: URL,
        allowedHosts: Set<String>,
        redirectScheme: String
    ) async throws -> URL
}

public protocol AirshipBridge: Sendable {
    var channelId: String? { get async }
    func identifyAssociate(_ associateId: String) async throws
    func resetAssociate() async throws
    func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void)
}

public protocol CustomerRuntimeHost: Sendable {
    @MainActor func preboot(sessionId: String) async throws
    @MainActor func mountReadySurface(sessionId: String)
    @MainActor func maskCustomerView()
    /// Synchronously stops Fabric surface on the main thread, then retires `RCTHost` non-blockingly.
    @MainActor func teardownNonBlocking(sessionId: String, reason: String)
    @MainActor func showLoginScreen(errorMessage: String?)
    @MainActor func showLaneClosedScreen(reason: String)
}

public protocol OSSanitizer: Sendable {
    @MainActor func installGlobalInputSanitization()
    @MainActor func dismissKeyboardAndSanitize()
    @MainActor func clearClipboard()
    @MainActor func stopSpeechSynthesis()
    @MainActor func showPrivacyShield()
    @MainActor func hidePrivacyShield()
    @MainActor var isScreenReaderActive: Bool { get }
    @MainActor func observeScreenReaderChanges(
        _ handler: @escaping @Sendable (Bool) -> Void
    ) -> any KioskCancellable
}
