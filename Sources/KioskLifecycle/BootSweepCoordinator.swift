import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Outcome of the native boot-time security sweep (PRD §5.5).
public struct BootSweepResult: Sendable, Equatable {
    public let hadOrphanedSession: Bool
    public let queuedPendingRevocation: Bool
    public let revokedOnline: Bool
    public let clearedClipboard: Bool

    public init(
        hadOrphanedSession: Bool,
        queuedPendingRevocation: Bool = false,
        revokedOnline: Bool = false,
        clearedClipboard: Bool = true
    ) {
        self.hadOrphanedSession = hadOrphanedSession
        self.queuedPendingRevocation = queuedPendingRevocation
        self.revokedOnline = revokedOnline
        self.clearedClipboard = clearedClipboard
    }
}

/// Performs deterministic boot-time cleanup on process launch (PRD §5.5):
/// 1. Detects any orphaned associate OAuth tokens left by a prior crash/power-loss.
/// 2. Moves any orphaned refresh token into the max-1 `pendingRevocationToken` slot and wipes active tokens.
/// 3. Attempts best-effort online revocation at PingFederate `/as/revoke_token.oauth2`, leaving the token
///    safely queued in Keychain if offline or if revocation fails.
/// 4. Clears the OS clipboard and stops any active TTS synthesis.
/// 5. Resets Airship associate binding if an `AirshipBridge` is provided.
/// 6. NEVER clears `CrashRecordStore` so the reboot-safe Crash Circuit Breaker remains intact.
public final class BootSweepCoordinator: Sendable {
    private let config: KioskHostConfig
    private let tokenStore: any SecureTokenStore
    private let sanitizer: any OSSanitizer
    private let transport: any HTTPTransport
    private let airship: (any AirshipBridge)?
    private let telemetry: (any KioskTelemetrySink)?

    public init(
        config: KioskHostConfig,
        tokenStore: any SecureTokenStore,
        sanitizer: any OSSanitizer,
        transport: any HTTPTransport,
        airship: (any AirshipBridge)? = nil,
        telemetry: (any KioskTelemetrySink)? = nil
    ) {
        self.config = config
        self.tokenStore = tokenStore
        self.sanitizer = sanitizer
        self.transport = transport
        self.airship = airship
        self.telemetry = telemetry
    }

    /// Executes the boot-time sweep without throwing.
    public func performBootSweep() async -> BootSweepResult {
        let orphanedTokens = try? tokenStore.loadTokens()
        let hadOrphanedSession = orphanedTokens != nil

        if let orphanedTokens {
            if let refreshToken = orphanedTokens.refreshToken, !refreshToken.isEmpty {
                try? tokenStore.savePendingRevocationToken(refreshToken)
            }
            // Deletes active tokens while preserving pendingRevocationToken.
            try? tokenStore.deleteTokens()
        }

        var queuedPendingRevocation = false
        var revokedOnline = false

        if let pendingToken = try? tokenStore.loadPendingRevocationToken(), !pendingToken.isEmpty {
            let revoked = await attemptOnlineRevocation(refreshToken: pendingToken)
            if revoked {
                try? tokenStore.deletePendingRevocationToken()
                revokedOnline = true
                queuedPendingRevocation = false
                telemetry?.emit(
                    metric: .authTokenRevoke,
                    attributes: [
                        "status": .string("revoked"),
                        "source": .string("boot_sweep"),
                    ]
                )
            } else {
                queuedPendingRevocation = true
                telemetry?.emit(
                    metric: .authTokenRevoke,
                    attributes: [
                        "status": .string("queued_offline"),
                        "source": .string("boot_sweep"),
                    ]
                )
            }
        }

        await sanitizer.clearClipboard()
        await sanitizer.stopSpeechSynthesis()

        if let airship {
            try? await airship.resetAssociate()
        }

        return BootSweepResult(
            hadOrphanedSession: hadOrphanedSession,
            queuedPendingRevocation: queuedPendingRevocation,
            revokedOnline: revokedOnline,
            clearedClipboard: true
        )
    }

    // MARK: - Private Revocation Helper

    private func attemptOnlineRevocation(refreshToken: String) async -> Bool {
        let bodyString = [
            "token=\(Self.formURLEncode(refreshToken))",
            "token_type_hint=refresh_token",
            "client_id=\(Self.formURLEncode(config.pfed.clientId))",
        ].joined(separator: "&")

        let request = HTTPRequest(
            url: config.pfed.revocationEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ],
            body: Data(bodyString.utf8),
            isOneShotBody: false
        )

        do {
            let response = try await transport.send(request)
            return (200...299).contains(response.statusCode)
        } catch {
            return false
        }
    }

    private static func formURLEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
