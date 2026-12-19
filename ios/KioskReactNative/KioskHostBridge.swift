#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif
#if canImport(KioskIOS)
import KioskIOS
#endif

/// Objective-C-compatible cancellation token returned by `KioskHostBridge` APIs.
@objc(KioskBridgeCancellable)
@available(iOS 16.0, *)
public final class KioskBridgeCancellable: NSObject, KioskCancellable, @unchecked Sendable {
    private struct State: Sendable {
        var isCancelled: Bool = false
        var onCancel: (@Sendable () -> Void)?
    }

    private let state: LockedBox<State>

    public init(onCancel: @escaping @Sendable () -> Void = {}) {
        self.state = LockedBox(State(isCancelled: false, onCancel: onCancel))
        super.init()
    }

    public func setCancelAction(_ action: @escaping @Sendable () -> Void) {
        let shouldRunImmediately: Bool = state.withLock { current in
            if current.isCancelled {
                return true
            }
            current.onCancel = action
            return false
        }
        if shouldRunImmediately {
            action()
        }
    }

    @objc
    public func cancel() {
        let action = state.withLock { current -> (@Sendable () -> Void)? in
            current.isCancelled = true
            let captured = current.onCancel
            current.onCancel = nil
            return captured
        }
        action?()
    }

    @objc
    public func close() {
        cancel()
    }
}

/// Objective-C bridge connecting React Native ObjC++ TurboModules, `KioskHTTPRequestHandler`,
/// `KioskNetworkHook`, `KioskFatalErrorBridge`, `KioskFabricTextInputHook`, and native Objective-C
/// hardware peripheral SDKs to `KioskShellAssembly` and `KioskHost`.
///
/// Concurrency guarantee:
/// - All synchronous reads (`currentAssociateProfileDictionary`, `deviceConfigDictionary`,
///   `currentCustomerSessionId`) read immutable `LockedBox`-protected snapshots and NEVER block on
///   the main queue, preventing JS-thread <-> Main-thread deadlocks.
@objc(KioskHostBridge)
@available(iOS 16.0, *)
public final class KioskHostBridge: NSObject, @unchecked Sendable {
    private struct AssemblyRef: @unchecked Sendable {
        weak var value: KioskShellAssembly?
    }

    @objc
    public static let shared = KioskHostBridge()

    private let assemblyBox = LockedBox(AssemblyRef(value: nil))

    private override init() {
        super.init()
    }

    /// Binds the active `KioskShellAssembly` created by `KioskAppDelegate`.
    public func bind(assembly: KioskShellAssembly?) {
        assemblyBox.write(AssemblyRef(value: assembly))
    }

    private func currentAssembly() -> KioskShellAssembly? {
        assemblyBox.read().value
    }

    // MARK: - Zero-Deadlock Synchronous Snapshot Reads (TurboModules)

    @objc
    public func currentAssociateProfileDictionary() -> [String: Any]? {
        guard let profile = currentAssembly()?.lifecycleController.currentSnapshot.activeProfile else {
            return nil
        }
        return [
            "associateId": profile.associateId,
            "displayName": profile.displayName,
            "roles": profile.roles,
            "permissions": profile.permissions,
            "storeId": profile.storeId
        ]
    }

    @objc
    public func deviceConfigDictionary() -> [String: Any]? {
        guard let device = currentAssembly()?.config.device else {
            return nil
        }
        return [
            "storeId": device.storeId,
            "kioskId": device.kioskId,
            "terminalId": device.terminalId,
            "environment": device.environment.rawValue
        ]
    }

    @objc
    public func currentCustomerSessionId() -> String? {
        currentAssembly()?.lifecycleController.currentSnapshot.activeCustomerSessionId
    }

    // MARK: - Fenced Asynchronous Lifecycle Actions

    @objc
    public func requestAssociateLogout() {
        guard let assembly = currentAssembly() else { return }
        Task {
            await assembly.performAssociateLogout()
        }
    }

    @objc(requestAssociateLogoutWithBoundSessionId:)
    public func requestAssociateLogout(boundSessionId: String) {
        guard let assembly = currentAssembly() else { return }
        guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
            return
        }
        Task {
            guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
                return
            }
            await assembly.performAssociateLogout()
        }
    }

    @objc(endSessionWithReason:boundSessionId:)
    public func endSession(reason: String, boundSessionId: String) {
        guard let assembly = currentAssembly() else { return }
        let parsedReason = SessionEndReason(rawValue: reason.uppercased()) ?? .completed
        Task {
            await assembly.lifecycleController.endSession(parsedReason, expectedSessionId: boundSessionId)
        }
    }

    @objc(setHoldTeardown:boundSessionId:)
    public func setHoldTeardown(_ active: Bool, boundSessionId: String) {
        guard let assembly = currentAssembly() else { return }
        guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
            return
        }
        Task {
            guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
                return
            }
            await assembly.lifecycleController.setHoldTeardown(active)
        }
    }

    @objc(notifyActivityWithBoundSessionId:)
    public func notifyActivity(boundSessionId: String) {
        guard let assembly = currentAssembly() else { return }
        guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
            return
        }
        Task {
            guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
                return
            }
            await assembly.lifecycleController.notifyActivity()
        }
    }

    @objc(reportRuntimeCrashWithReason:boundSessionId:)
    public func reportRuntimeCrash(reason: String, boundSessionId: String?) {
        guard let assembly = currentAssembly() else { return }
        if let boundSessionId {
            guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
                return
            }
        }
        Task {
            if let boundSessionId {
                guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else {
                    return
                }
            }
            await assembly.lifecycleController.reportRuntimeCrash(reason: reason)
        }
    }

    // MARK: - React Native Networking Bridge (`KioskHTTPRequestHandler` & `KioskNetworkHook`)

    private final class UncheckedStreamBox: @unchecked Sendable {
        let stream: InputStream
        init(_ stream: InputStream) {
            self.stream = stream
        }
    }

    public static let maxStreamBodyBytes: Int = 16 * 1024 * 1024

    private static func readInputStream(
        _ stream: InputStream,
        maxBytes: Int = maxStreamBodyBytes
    ) throws -> Data {
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 16_384
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while true {
            try Task.checkCancellation()
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                return stream.read(baseAddress, maxLength: bufferSize)
            }
            if bytesRead > 0 {
                if data.count + bytesRead > maxBytes {
                    throw KioskNetworkError.transportFailure(
                        reason: "Streaming request body exceeded maximum streaming ceiling (\(maxBytes) bytes)."
                    )
                }
                data.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == 0 {
                break
            } else {
                throw stream.streamError ?? NSError(
                    domain: "com.internal.kioskhost.network",
                    code: NSURLErrorCannotDecodeRawData,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to read HTTP body stream"]
                )
            }
        }
        return data
    }

    @objc(executeCustomerRequest:isOneShotBody:sessionId:completion:)
    public func executeCustomerRequest(
        _ request: URLRequest,
        isOneShotBody: Bool,
        sessionId: String?,
        completion: @escaping @Sendable (KioskBridgeCancellable, HTTPURLResponse?, Data?, Error?) -> Void
    ) -> KioskBridgeCancellable {
        let cancellable = KioskBridgeCancellable()

        guard let url = request.url else {
            let error = NSError(
                domain: "com.internal.kioskhost.network",
                code: NSURLErrorBadURL,
                userInfo: [NSLocalizedDescriptionKey: "Missing request URL"]
            )
            Task {
                completion(cancellable, nil, nil, error)
            }
            return cancellable
        }

        guard let assembly = currentAssembly() else {
            let error = NSError(
                domain: "com.internal.kioskhost.network",
                code: NSURLErrorCancelled,
                userInfo: [NSLocalizedDescriptionKey: "KioskHostBridge is not bound to an active shell"]
            )
            Task {
                completion(cancellable, nil, nil, error)
            }
            return cancellable
        }

        let method = request.httpMethod ?? "GET"
        let headers = request.allHTTPHeaderFields ?? [:]
        let staticBody = request.httpBody
        let bodyStreamBox = (staticBody == nil) ? request.httpBodyStream.map(UncheckedStreamBox.init) : nil
        let effectiveOneShot = isOneShotBody || (bodyStreamBox != nil)

        let task = Task {
            do {
                let bodyData: Data?
                if let bodyStreamBox {
                    let contentLengthHeader = headers.first {
                        $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame
                    }?.value
                    if let contentLength = contentLengthHeader
                        .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                        .flatMap(Int.init),
                       contentLength < 0 || contentLength > Self.maxStreamBodyBytes {
                        throw KioskNetworkError.transportFailure(
                            reason: "Streaming request body exceeds maximum streaming ceiling (\(Self.maxStreamBodyBytes) bytes)."
                        )
                    }
                    bodyData = try Self.readInputStream(bodyStreamBox.stream, maxBytes: Self.maxStreamBodyBytes)
                } else {
                    bodyData = staticBody
                }
                let httpRequest = HTTPRequest(
                    url: url,
                    method: method,
                    headers: headers,
                    body: bodyData,
                    isOneShotBody: effectiveOneShot
                )
                let response = try await assembly.networkEngine.execute(httpRequest, sessionId: sessionId)
                let urlResponse = HTTPURLResponse(
                    url: response.finalURL,
                    statusCode: response.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: response.headers
                )
                completion(cancellable, urlResponse, response.body, nil)
            } catch {
                completion(cancellable, nil, nil, error)
            }
        }

        cancellable.setCancelAction {
            task.cancel()
        }
        return cancellable
    }

    @objc
    public func makeReactNativeSessionConfiguration() -> URLSessionConfiguration {
        if let assembly = currentAssembly() {
            return assembly.sessionProvider.makeReactNativeSessionConfiguration()
        }
        let fallback = URLSessionConfiguration.ephemeral
        fallback.httpShouldSetCookies = false
        fallback.httpCookieAcceptPolicy = .never
        fallback.httpCookieStorage = nil
        fallback.urlCache = nil
        return fallback
    }

    // MARK: - Fabric TextInput Sanitization Bridge

    @objc
    public func sanitizeTextInputView(_ view: UIView) {
        guard let assembly = currentAssembly() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                assembly.textInputSanitizer.sanitizeViewHierarchy(view)
            }
        } else {
            Task { @MainActor in
                assembly.textInputSanitizer.sanitizeViewHierarchy(view)
            }
        }
    }

    // MARK: - Objective-C Hardware Peripheral Static API (PRD §6 `KioskHost`)

    @objc
    public static func notifyActivity() {
        KioskHost.notifyActivity()
    }

    @objc
    public static func setHoldTeardown(_ active: Bool) {
        KioskHost.setHoldTeardown(active)
    }

    @objc
    @discardableResult
    public static func addTeardownListener(
        _ listener: @escaping @Sendable () -> Void
    ) -> KioskBridgeCancellable {
        let token = KioskHost.addTeardownListener(listener)
        return KioskBridgeCancellable {
            token.cancel()
        }
    }
}
#endif
