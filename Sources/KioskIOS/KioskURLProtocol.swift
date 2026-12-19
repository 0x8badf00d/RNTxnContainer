#if os(iOS) && canImport(UIKit)
import Foundation
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif

/// Defense-in-depth `URLProtocol` attached strictly via `URLSessionConfiguration.protocolClasses`
/// (NEVER via global `URLProtocol.registerClass`).
///
/// Intercepts customer-scoped HTTP/HTTPS traffic that bypasses `RCTURLRequestHandler` and routes
/// it through ``CustomerNetworkPolicyEngine``, enforcing:
/// - ``DomainAllowlistPolicy`` exact host allowlisting.
/// - ``ReplayableBodyClassifier`` 1 MiB cap for `httpBody` / `httpBodyStream` replayability.
/// - Bearer token injection, `X-Kiosk-Associate-State`, `3xx` cross-host auth stripping,
///   single-flight `401` retry, and `SessionTag` cancellation.
/// - `Cache-Control: no-store` and `.notAllowed` cache storage policy on internal API responses.
@available(iOS 16.0, *)
public final class KioskURLProtocol: URLProtocol {
    public static let defaultMaxStreamBodyBytes: Int = 16 * 1024 * 1024

    public struct RuntimeConfiguration: Sendable {
        public let policyEngine: CustomerNetworkPolicyEngine
        public let allowlistPolicy: DomainAllowlistPolicy
        public let maxRetryBodyBytes: Int
        public let maxStreamBodyBytes: Int

        public init(
            policyEngine: CustomerNetworkPolicyEngine,
            allowlistPolicy: DomainAllowlistPolicy,
            maxRetryBodyBytes: Int = ReplayableBodyClassifier.defaultMaxRetryBodyBytes,
            maxStreamBodyBytes: Int = KioskURLProtocol.defaultMaxStreamBodyBytes
        ) {
            self.policyEngine = policyEngine
            self.allowlistPolicy = allowlistPolicy
            self.maxRetryBodyBytes = maxRetryBodyBytes
            self.maxStreamBodyBytes = maxStreamBodyBytes
        }
    }

    private struct WeakProtocolBox: @unchecked Sendable {
        weak var value: KioskURLProtocol?
    }

    private struct LifecycleState: Sendable {
        var isStopped: Bool = false
        var task: Task<Void, Never>? = nil
    }

    private enum StreamReadOutcome {
        case buffered(Data)
        case exceededLimit
        case readError
    }

    private static let handledPropertyKey = "com.internal.kioskhost.urlprotocol.handled"
    private static let configurationBox = LockedBox<RuntimeConfiguration?>(nil)

    private let lifecycleBox = LockedBox<LifecycleState>(LifecycleState())

    public static func configure(
        policyEngine: CustomerNetworkPolicyEngine,
        allowlistPolicy: DomainAllowlistPolicy,
        maxRetryBodyBytes: Int = ReplayableBodyClassifier.defaultMaxRetryBodyBytes,
        maxStreamBodyBytes: Int = KioskURLProtocol.defaultMaxStreamBodyBytes
    ) {
        configurationBox.write(
            RuntimeConfiguration(
                policyEngine: policyEngine,
                allowlistPolicy: allowlistPolicy,
                maxRetryBodyBytes: maxRetryBodyBytes,
                maxStreamBodyBytes: maxStreamBodyBytes
            )
        )
    }

    public static func resetConfiguration() {
        configurationBox.write(nil)
    }

    public override class func canInit(with request: URLRequest) -> Bool {
        if URLProtocol.property(forKey: handledPropertyKey, in: request) != nil {
            return false
        }
        guard configurationBox.read() != nil else {
            return false
        }
        guard let scheme = request.url?.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return false
        }
        return true
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    public override func startLoading() {
        guard let config = Self.configurationBox.read() else {
            consumeTerminalClientDelivery()?.urlProtocol(
                self,
                didFailWithError: KioskNetworkError.authenticationUnavailable
            )
            return
        }

        guard let url = request.url else {
            consumeTerminalClientDelivery()?.urlProtocol(
                self,
                didFailWithError: KioskNetworkError.invalidURL
            )
            return
        }

        let initialClassification = config.allowlistPolicy.classify(url: url)
        let protocolBox = WeakProtocolBox(value: self)

        let executionTask = Task {
            guard let proto = protocolBox.value else { return }
            guard !Task.isCancelled, !proto.lifecycleBox.read(\.isStopped) else { return }
            do {
                let httpRequest: HTTPRequest
                if initialClassification == .blocked {
                    httpRequest = HTTPRequest(
                        url: url,
                        method: proto.request.httpMethod ?? "GET"
                    )
                } else {
                    httpRequest = try Self.buildHTTPRequest(
                        from: proto.request,
                        url: url,
                        maxRetryBodyBytes: config.maxRetryBodyBytes,
                        maxStreamBodyBytes: config.maxStreamBodyBytes
                    )
                }

                guard !Task.isCancelled, !proto.lifecycleBox.read(\.isStopped) else { return }
                let response = try await config.policyEngine.execute(httpRequest)
                guard !Task.isCancelled, !proto.lifecycleBox.read(\.isStopped) else { return }

                let finalClassification = config.allowlistPolicy.classify(url: response.finalURL)
                let shouldPreventCaching = initialClassification != .publicAssetDomain
                    || finalClassification != .publicAssetDomain

                var responseHeaders: [String: String]
                let cachePolicy: URLCache.StoragePolicy
                if shouldPreventCaching {
                    responseHeaders = response.headers.filter { $0.key.lowercased() != "cache-control" }
                    responseHeaders["Cache-Control"] = "no-store"
                    cachePolicy = .notAllowed
                } else {
                    responseHeaders = response.headers
                    cachePolicy = .allowed
                }

                guard let httpURLResponse = HTTPURLResponse(
                    url: response.finalURL,
                    statusCode: response.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: responseHeaders
                ) else {
                    proto.consumeTerminalClientDelivery()?.urlProtocol(
                        proto,
                        didFailWithError: KioskNetworkError.transportFailure(
                            reason: "Failed to construct HTTPURLResponse."
                        )
                    )
                    return
                }

                guard let activeClient = proto.activeClient() else { return }
                activeClient.urlProtocol(
                    proto,
                    didReceive: httpURLResponse,
                    cacheStoragePolicy: cachePolicy
                )
                if !response.body.isEmpty {
                    guard let activeClient = proto.activeClient() else { return }
                    activeClient.urlProtocol(proto, didLoad: response.body)
                }
                proto.consumeTerminalClientDelivery()?.urlProtocolDidFinishLoading(proto)
            } catch is CancellationError {
                // Only report cancellation if stopLoading() has not already terminated this protocol.
                proto.consumeTerminalClientDelivery()?.urlProtocol(
                    proto,
                    didFailWithError: URLError(.cancelled)
                )
            } catch {
                proto.consumeTerminalClientDelivery()?.urlProtocol(
                    proto,
                    didFailWithError: error
                )
            }
        }

        let alreadyStopped = lifecycleBox.withLock { state -> Bool in
            if state.isStopped {
                return true
            }
            state.task = executionTask
            return false
        }
        if alreadyStopped {
            executionTask.cancel()
        }
    }

    public override func stopLoading() {
        let task = lifecycleBox.withLock { state -> Task<Void, Never>? in
            state.isStopped = true
            let current = state.task
            state.task = nil
            return current
        }
        task?.cancel()
    }

    private func activeClient() -> (any URLProtocolClient)? {
        guard !lifecycleBox.read(\.isStopped) else { return nil }
        return client
    }

    private func consumeTerminalClientDelivery() -> (any URLProtocolClient)? {
        let shouldDeliver = lifecycleBox.withLock { state -> Bool in
            if state.isStopped {
                return false
            }
            state.isStopped = true
            state.task = nil
            return true
        }
        return shouldDeliver ? client : nil
    }

    // MARK: - Body Classification & Conversion

    private static func buildHTTPRequest(
        from urlRequest: URLRequest,
        url: URL,
        maxRetryBodyBytes: Int,
        maxStreamBodyBytes: Int
    ) throws -> HTTPRequest {
        let headers = urlRequest.allHTTPHeaderFields ?? [:]
        let contentLengthHeader = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }?.value
        let contentLength = contentLengthHeader
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(Int.init)

        let effectiveStreamCeiling = max(0, maxStreamBodyBytes)

        let bodyData: Data?
        let isOneShot: Bool

        if let directBody = urlRequest.httpBody {
            let replayability = ReplayableBodyClassifier.classify(
                body: directBody,
                hasStream: false,
                contentLength: contentLength ?? directBody.count,
                maxRetryBodyBytes: maxRetryBodyBytes
            )
            bodyData = directBody
            isOneShot = !replayability.isReplayable
        } else if let stream = urlRequest.httpBodyStream {
            if let contentLength, contentLength < 0 || contentLength > effectiveStreamCeiling {
                throw KioskNetworkError.transportFailure(
                    reason: "Streaming request body exceeds maximum streaming ceiling (\(effectiveStreamCeiling) bytes)."
                )
            }

            switch readStream(stream, maxBytes: effectiveStreamCeiling) {
            case .buffered(let buffered):
                let replayability = ReplayableBodyClassifier.classify(
                    body: buffered,
                    hasStream: false,
                    contentLength: contentLength ?? buffered.count,
                    maxRetryBodyBytes: maxRetryBodyBytes
                )
                bodyData = buffered.isEmpty ? nil : buffered
                isOneShot = !replayability.isReplayable
            case .exceededLimit:
                throw KioskNetworkError.transportFailure(
                    reason: "Streaming request body exceeded maximum streaming ceiling (\(effectiveStreamCeiling) bytes)."
                )
            case .readError:
                throw KioskNetworkError.transportFailure(
                    reason: "Failed to read HTTP request body stream."
                )
            }
        } else {
            bodyData = nil
            isOneShot = false
        }

        return HTTPRequest(
            url: url,
            method: urlRequest.httpMethod ?? "GET",
            headers: headers,
            body: bodyData,
            isOneShotBody: isOneShot
        )
    }

    private static func readStream(_ stream: InputStream, maxBytes: Int) -> StreamReadOutcome {
        stream.open()
        defer { stream.close() }

        var data = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while stream.hasBytesAvailable {
            let readCount = stream.read(&buffer, maxLength: chunkSize)
            if readCount < 0 {
                return .readError
            }
            if readCount == 0 {
                break
            }
            if data.count + readCount > maxBytes {
                return .exceededLimit
            }
            data.append(buffer, count: readCount)
        }
        return .buffered(data)
    }

    /// Marks an outgoing `NSMutableURLRequest` so `KioskURLProtocol` will not re-intercept it.
    public static func markHandled(_ request: NSMutableURLRequest) {
        URLProtocol.setProperty(true, forKey: handledPropertyKey, in: request)
    }
}
#endif
