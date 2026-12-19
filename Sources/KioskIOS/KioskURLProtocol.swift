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
    public struct RuntimeConfiguration: Sendable {
        public let policyEngine: CustomerNetworkPolicyEngine
        public let allowlistPolicy: DomainAllowlistPolicy
        public let maxRetryBodyBytes: Int

        public init(
            policyEngine: CustomerNetworkPolicyEngine,
            allowlistPolicy: DomainAllowlistPolicy,
            maxRetryBodyBytes: Int = ReplayableBodyClassifier.defaultMaxRetryBodyBytes
        ) {
            self.policyEngine = policyEngine
            self.allowlistPolicy = allowlistPolicy
            self.maxRetryBodyBytes = maxRetryBodyBytes
        }
    }

    private struct WeakProtocolBox: @unchecked Sendable {
        weak var value: KioskURLProtocol?
    }

    private enum StreamReadOutcome {
        case buffered(Data)
        case exceededLimit
        case readError
    }

    private static let handledPropertyKey = "com.internal.kioskhost.urlprotocol.handled"
    private static let configurationBox = LockedBox<RuntimeConfiguration?>(nil)

    private let activeTaskBox = LockedBox<Task<Void, Never>?>(nil)

    public static func configure(
        policyEngine: CustomerNetworkPolicyEngine,
        allowlistPolicy: DomainAllowlistPolicy,
        maxRetryBodyBytes: Int = ReplayableBodyClassifier.defaultMaxRetryBodyBytes
    ) {
        configurationBox.write(
            RuntimeConfiguration(
                policyEngine: policyEngine,
                allowlistPolicy: allowlistPolicy,
                maxRetryBodyBytes: maxRetryBodyBytes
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
            client?.urlProtocol(self, didFailWithError: KioskNetworkError.authenticationUnavailable)
            return
        }

        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: KioskNetworkError.invalidURL)
            return
        }

        let initialClassification = config.allowlistPolicy.classify(url: url)
        let protocolBox = WeakProtocolBox(value: self)

        let executionTask = Task {
            guard let proto = protocolBox.value else { return }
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
                        maxRetryBodyBytes: config.maxRetryBodyBytes
                    )
                }

                let response = try await config.policyEngine.execute(httpRequest)
                guard !Task.isCancelled else { return }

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
                    proto.client?.urlProtocol(
                        proto,
                        didFailWithError: KioskNetworkError.transportFailure(
                            reason: "Failed to construct HTTPURLResponse."
                        )
                    )
                    return
                }

                proto.client?.urlProtocol(
                    proto,
                    didReceive: httpURLResponse,
                    cacheStoragePolicy: cachePolicy
                )
                if !response.body.isEmpty {
                    proto.client?.urlProtocol(proto, didLoad: response.body)
                }
                proto.client?.urlProtocolDidFinishLoading(proto)
            } catch is CancellationError {
                proto.client?.urlProtocol(proto, didFailWithError: URLError(.cancelled))
            } catch {
                proto.client?.urlProtocol(proto, didFailWithError: error)
            }
        }

        activeTaskBox.write(executionTask)
    }

    public override func stopLoading() {
        let task = activeTaskBox.exchange(nil)
        task?.cancel()
    }

    // MARK: - Body Classification & Conversion

    private static func buildHTTPRequest(
        from urlRequest: URLRequest,
        url: URL,
        maxRetryBodyBytes: Int
    ) throws -> HTTPRequest {
        let headers = urlRequest.allHTTPHeaderFields ?? [:]
        let contentLengthHeader = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }?.value
        let contentLength = contentLengthHeader
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(Int.init)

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
            if maxRetryBodyBytes <= 0 || (contentLength != nil && (contentLength! < 0 || contentLength! > maxRetryBodyBytes)) {
                // Declared Content-Length exceeds maxRetryBodyBytes: never buffer stream into RAM.
                _ = ReplayableBodyClassifier.classify(
                    body: nil,
                    hasStream: true,
                    contentLength: contentLength,
                    maxRetryBodyBytes: maxRetryBodyBytes
                )
                throw KioskNetworkError.transportFailure(
                    reason: "Streaming request body exceeds maximum buffer limit (\(maxRetryBodyBytes) bytes) and is classified as one-shot."
                )
            }

            switch readStream(stream, maxReplayableBytes: maxRetryBodyBytes) {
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
                _ = ReplayableBodyClassifier.classify(
                    body: nil,
                    hasStream: true,
                    contentLength: contentLength,
                    maxRetryBodyBytes: maxRetryBodyBytes
                )
                throw KioskNetworkError.transportFailure(
                    reason: "Streaming request body exceeded maximum buffer limit (\(maxRetryBodyBytes) bytes) and is classified as one-shot."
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

    private static func readStream(_ stream: InputStream, maxReplayableBytes: Int) -> StreamReadOutcome {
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
            data.append(buffer, count: readCount)
            if data.count > maxReplayableBytes {
                return .exceededLimit
            }
        }
        return .buffered(data)
    }

    /// Marks an outgoing `NSMutableURLRequest` so `KioskURLProtocol` will not re-intercept it.
    public static func markHandled(_ request: NSMutableURLRequest) {
        URLProtocol.setProperty(true, forKey: handledPropertyKey, in: request)
    }
}
#endif
