import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Whether an HTTP request body can be safely replayed on a `401` single-flight retry.
public enum BodyReplayability: Sendable, Equatable, Hashable {
    case replayable
    case oneShot

    public var isReplayable: Bool {
        self == .replayable
    }
}

/// Classifies HTTP request bodies to prevent replaying streaming or oversized payloads on `401` retries.
public enum ReplayableBodyClassifier: Sendable {
    public static let defaultMaxRetryBodyBytes: Int = 1_048_576 // 1 MiB

    /// Classifies a request body given optional buffered `Data`, stream presence, declared `Content-Length`,
    /// and maximum replayable byte limit.
    public static func classify(
        body: Data?,
        hasStream: Bool,
        contentLength: Int?,
        maxRetryBodyBytes: Int = defaultMaxRetryBodyBytes
    ) -> BodyReplayability {
        if hasStream {
            return .oneShot
        }
        guard maxRetryBodyBytes > 0 else {
            return .oneShot
        }

        if let contentLength {
            if contentLength < 0 || contentLength > maxRetryBodyBytes {
                return .oneShot
            }
        }

        if let body {
            return body.count <= maxRetryBodyBytes ? .replayable : .oneShot
        }

        // No buffered body and no stream: replayable only if no non-zero body was declared.
        if let contentLength, contentLength > 0 {
            return .oneShot
        }
        return .replayable
    }

    /// Convenience classifier for an `HTTPRequest`.
    public static func classify(
        request: HTTPRequest,
        maxRetryBodyBytes: Int = defaultMaxRetryBodyBytes
    ) -> BodyReplayability {
        if request.isOneShotBody {
            return .oneShot
        }

        let declaredLength: Int?
        if let rawLength = request.headerValue(forName: "Content-Length") {
            let trimmed = rawLength.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Int(trimmed) else {
                return .oneShot
            }
            declaredLength = parsed
        } else {
            declaredLength = nil
        }

        return classify(
            body: request.body,
            hasStream: false,
            contentLength: declaredLength,
            maxRetryBodyBytes: maxRetryBodyBytes
        )
    }
}
