#if os(iOS) && canImport(UIKit)
import Foundation
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif

/// `URLSession` delegate enforcing redirect suppression and cache suppression on a per-session basis.
@available(iOS 16.0, *)
public final class KioskURLSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, Sendable {
    public let followRedirects: Bool
    public let suppressCaching: Bool

    public init(followRedirects: Bool, suppressCaching: Bool) {
        self.followRedirects = followRedirects
        self.suppressCaching = suppressCaching
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(followRedirects ? request : nil)
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
    ) {
        completionHandler(suppressCaching ? nil : proposedResponse)
    }
}

/// Native iOS `URLSession`-backed implementation of ``HTTPTransport``.
///
/// Supports both:
/// - Single-session control-plane mode (for PFed OAuth / Timeclock / Boot Sweep).
/// - Domain-routed customer mode (routing `.internalDomain` requests to the ephemeral
///   internal session and `.publicAssetDomain` requests to the isolated public CDN session).
///
/// Always disables cookies on outgoing requests (`httpShouldHandleCookies = false`) and
/// cancels the underlying `URLSessionDataTask` immediately on Swift `Task` cancellation.
@available(iOS 16.0, *)
public final class KioskURLSessionTransport: HTTPTransport, @unchecked Sendable {
    private enum Mode {
        case single(URLSession)
        case routed(
            internalSession: URLSession,
            publicAssetSession: URLSession,
            policy: DomainAllowlistPolicy
        )
    }

    private let mode: Mode

    public init(session: URLSession) {
        self.mode = .single(session)
    }

    public init(
        internalSession: URLSession,
        publicAssetSession: URLSession,
        policy: DomainAllowlistPolicy
    ) {
        self.mode = .routed(
            internalSession: internalSession,
            publicAssetSession: publicAssetSession,
            policy: policy
        )
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()

        let targetSession: URLSession
        switch mode {
        case .single(let session):
            targetSession = session
        case .routed(let internalSession, let publicAssetSession, let policy):
            switch policy.classify(url: request.url) {
            case .internalDomain:
                targetSession = internalSession
            case .publicAssetDomain:
                targetSession = publicAssetSession
            case .blocked:
                throw KioskNetworkError.blockedHost(host: request.url.host)
            }
        }

        let mutableRequest = NSMutableURLRequest(url: request.url)
        mutableRequest.httpMethod = request.method
        mutableRequest.httpBody = request.body
        mutableRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers {
            mutableRequest.setValue(value, forHTTPHeaderField: name)
        }
        KioskURLProtocol.markHandled(mutableRequest)
        let urlRequest = mutableRequest as URLRequest

        let taskBox = LockedBox<URLSessionDataTask?>(nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, any Error>) in
                let dataTask = targetSession.dataTask(with: urlRequest) { data, response, error in
                    taskBox.write(nil)

                    if let error {
                        let nsError = error as NSError
                        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(
                                throwing: KioskNetworkError.transportFailure(reason: error.localizedDescription)
                            )
                        }
                        return
                    }

                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(
                            throwing: KioskNetworkError.transportFailure(
                                reason: "Received non-HTTP URLResponse."
                            )
                        )
                        return
                    }

                    var headers: [String: String] = [:]
                    for (key, value) in httpResponse.allHeaderFields {
                        headers[String(describing: key)] = String(describing: value)
                    }

                    let result = HTTPResponse(
                        statusCode: httpResponse.statusCode,
                        headers: headers,
                        body: data ?? Data(),
                        finalURL: httpResponse.url ?? request.url
                    )
                    continuation.resume(returning: result)
                }

                taskBox.write(dataTask)
                if Task.isCancelled {
                    dataTask.cancel()
                } else {
                    dataTask.resume()
                }
            }
        } onCancel: {
            taskBox.read()?.cancel()
        }
    }
}
#endif
