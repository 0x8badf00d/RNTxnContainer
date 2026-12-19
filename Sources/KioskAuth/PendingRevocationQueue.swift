import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Strictly max-1 offline pending refresh-token revocation slot backed by `SecureTokenStore`.
public final class PendingRevocationQueue: Sendable {
    private let tokenStore: any SecureTokenStore
    private let telemetry: (any KioskTelemetrySink)?
    private let logger: KioskLogger

    public init(
        tokenStore: any SecureTokenStore,
        telemetry: (any KioskTelemetrySink)? = nil,
        logger: KioskLogger = KioskLogger(category: "KioskAuth.Revocation")
    ) {
        self.tokenStore = tokenStore
        self.telemetry = telemetry
        self.logger = logger
    }

    /// Synchronously enqueues `refreshToken` into the single Keychain pending-revocation slot,
    /// overwriting any previously queued token (strictly max-1).
    public func enqueue(_ refreshToken: String) {
        let trimmed = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        do {
            try tokenStore.savePendingRevocationToken(trimmed)
        } catch {
            logger.warning("Failed to persist pending revocation token")
        }
    }

    /// Returns `true` if a pending revocation token is currently queued in `SecureTokenStore`.
    public func hasPendingToken() -> Bool {
        guard let token = try? tokenStore.loadPendingRevocationToken() else {
            return false
        }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Attempts to revoke the queued refresh token (if present) via `POST /as/revoke_token.oauth2`.
    ///
    /// - Returns: `true` if a pending token was present and successfully revoked (HTTP 2xx);
    ///   `false` if no token was pending or if revocation failed.
    @discardableResult
    public func flushIfPresent(
        config: KioskHostConfig.PFedConfig,
        transport: any HTTPTransport
    ) async -> Bool {
        guard let pendingToken = try? tokenStore.loadPendingRevocationToken(),
              !pendingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let outcome = await Self.sendRevocationRequest(
            refreshToken: pendingToken,
            config: config,
            transport: transport
        )

        switch outcome {
        case .succeeded(let statusCode):
            // Only delete if the stored token still matches the one we just revoked
            // (prevents race if a newer token was enqueued while awaiting transport).
            if (try? tokenStore.loadPendingRevocationToken()) == pendingToken {
                try? tokenStore.deletePendingRevocationToken()
            }
            telemetry?.emit(
                metric: .authTokenRevoke,
                attributes: [
                    "result": .string("success"),
                    "source": .string("pending_queue"),
                    "statusCode": .int(statusCode)
                ]
            )
            return true

        case .permanentFailure(let statusCode):
            logger.warning(
                "Permanent revocation rejection; clearing pending slot",
                metadata: ["statusCode": "\(statusCode)"]
            )
            if (try? tokenStore.loadPendingRevocationToken()) == pendingToken {
                try? tokenStore.deletePendingRevocationToken()
            }
            telemetry?.emit(
                metric: .authTokenRevoke,
                attributes: [
                    "result": .string("permanent_failure"),
                    "source": .string("pending_queue"),
                    "statusCode": .int(statusCode)
                ]
            )
            return false

        case .transientFailure(let statusCode):
            var attrs: [String: KioskMetricValue] = [
                "result": .string("deferred"),
                "source": .string("pending_queue")
            ]
            if let statusCode {
                attrs["statusCode"] = .int(statusCode)
            }
            telemetry?.emit(metric: .authTokenRevoke, attributes: attrs)
            return false
        }
    }

    internal enum RevocationOutcome: Sendable, Equatable {
        case succeeded(statusCode: Int)
        case permanentFailure(statusCode: Int)
        case transientFailure(statusCode: Int?)
    }

    internal static func sendRevocationRequest(
        refreshToken: String,
        config: KioskHostConfig.PFedConfig,
        transport: any HTTPTransport
    ) async -> RevocationOutcome {
        let body = FormURLEncoder.encode([
            ("token", refreshToken),
            ("token_type_hint", "refresh_token"),
            ("client_id", config.clientId)
        ])

        let request = HTTPRequest(
            url: config.revocationEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json"
            ],
            body: body
        )

        do {
            let response = try await transport.send(request)
            if (200...299).contains(response.statusCode) {
                return .succeeded(statusCode: response.statusCode)
            }
            if response.statusCode == 408 || response.statusCode == 429 || response.statusCode >= 500 {
                return .transientFailure(statusCode: response.statusCode)
            }
            if (400...499).contains(response.statusCode) {
                return .permanentFailure(statusCode: response.statusCode)
            }
            return .transientFailure(statusCode: response.statusCode)
        } catch {
            return .transientFailure(statusCode: nil)
        }
    }
}

/// Internal `application/x-www-form-urlencoded` encoder for PingFederate token & revocation endpoints.
internal enum FormURLEncoder: Sendable {
    private static let allowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func encode(_ parameters: [(String, String)]) -> Data {
        let encoded = parameters
            .map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }
            .joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowedCharacters) ?? value
    }
}
