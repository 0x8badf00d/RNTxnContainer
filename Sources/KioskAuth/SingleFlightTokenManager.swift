import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Single-flight OAuth 2.0 access token manager conforming to `AccessTokenProvider`.
///
/// Guarantees:
/// - Proactive monotonic refresh when remaining TTL `<= proactiveRefreshBufferSec` (default 30s).
/// - Single-flight `401` refresh coalescing: N concurrent callers share strictly 1 `/token` request.
/// - Monotonic `authGeneration` reentrancy guard re-checked before and after every `await` so a
///   late HTTP 200 refresh response after `invalidateSession()` can never resurrect tokens.
/// - `invalid_grant` detection wipes active tokens, advances `authGeneration`, and propagates
///   `KioskAuthError.invalidGrant`.
public actor SingleFlightTokenManager: AccessTokenProvider {
    private struct InFlightRefresh {
        let generation: UInt64
        let task: Task<OAuthTokens, Error>
    }

    private let config: KioskHostConfig
    private let tokenStore: any SecureTokenStore
    private let transport: any HTTPTransport
    private let clock: any MonotonicClock
    private let telemetry: (any KioskTelemetrySink)?
    private let logger: KioskLogger

    private var authGeneration: UInt64 = 0
    private var inFlightRefresh: InFlightRefresh?
    private var invalidGrantHandler: (@Sendable () async -> Void)?

    public init(
        config: KioskHostConfig,
        tokenStore: any SecureTokenStore,
        transport: any HTTPTransport,
        clock: any MonotonicClock,
        telemetry: (any KioskTelemetrySink)? = nil,
        logger: KioskLogger = KioskLogger(category: "KioskAuth.TokenManager")
    ) {
        self.config = config
        self.tokenStore = tokenStore
        self.transport = transport
        self.clock = clock
        self.telemetry = telemetry
        self.logger = logger
    }

    /// Current monotonic auth generation (incremented on every login install, logout, or `invalid_grant`).
    public var currentAuthGeneration: UInt64 {
        authGeneration
    }

    /// Registers an optional handler invoked asynchronously when PingFederate returns `invalid_grant`.
    public func setInvalidGrantHandler(_ handler: (@Sendable () async -> Void)?) {
        self.invalidGrantHandler = handler
    }

    /// Installs newly acquired OAuth tokens, advances `authGeneration`, and cancels any prior in-flight refresh.
    public func installTokens(_ tokens: OAuthTokens) throws {
        authGeneration &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        try tokenStore.saveTokens(tokens)
    }

    /// Invalidates the active session immediately by advancing `authGeneration`, cancelling any
    /// in-flight refresh task, and wiping active tokens from `SecureTokenStore` (preserving any
    /// queued `pendingRevocationToken`).
    public func invalidateSession() {
        authGeneration &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        try? tokenStore.deleteTokens()
    }

    // MARK: - AccessTokenProvider

    public func validAccessToken() async throws -> String {
        let generation = authGeneration
        guard let tokens = try loadActiveTokens() else {
            throw KioskAuthError.notAuthenticated
        }

        let nowMs = clock.nowContinuousMonotonicMs
        if !tokens.isExpiredOrNearExpiry(
            nowMonotonicMs: nowMs,
            proactiveRefreshBufferSec: config.network.proactiveRefreshBufferSec
        ) {
            return tokens.accessToken
        }

        let refreshed = try await performSingleFlightRefresh(
            currentTokens: tokens,
            generation: generation,
            trigger: "proactive"
        )
        guard authGeneration == generation else {
            throw KioskAuthError.staleAuthGeneration
        }
        return refreshed.accessToken
    }

    public func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
        let generation = authGeneration
        guard let tokens = try loadActiveTokens() else {
            throw KioskAuthError.notAuthenticated
        }

        // Fast path: another caller already rotated the token while this caller was in flight.
        let nowMs = clock.nowContinuousMonotonicMs
        if tokens.accessToken != failedAccessToken,
           !tokens.isExpiredOrNearExpiry(nowMonotonicMs: nowMs, proactiveRefreshBufferSec: 0) {
            return tokens.accessToken
        }

        let refreshed = try await performSingleFlightRefresh(
            currentTokens: tokens,
            generation: generation,
            trigger: "unauthorized_401"
        )
        guard authGeneration == generation else {
            throw KioskAuthError.staleAuthGeneration
        }
        return refreshed.accessToken
    }

    // MARK: - Single-Flight Coordination

    private func performSingleFlightRefresh(
        currentTokens: OAuthTokens,
        generation: UInt64,
        trigger: String
    ) async throws -> OAuthTokens {
        if let existing = inFlightRefresh, existing.generation == generation {
            let result = try await existing.task.value
            guard authGeneration == generation else {
                throw KioskAuthError.staleAuthGeneration
            }
            return result
        }

        guard let refreshToken = currentTokens.refreshToken,
              !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            handleInvalidGrant(generation: generation, trigger: trigger, statusCode: nil, durationMs: 0)
            throw KioskAuthError.invalidGrant
        }

        let task = Task<OAuthTokens, Error> {
            try await self.executeRefreshGrant(
                refreshToken: refreshToken,
                previousTokens: currentTokens,
                generation: generation,
                trigger: trigger
            )
        }
        inFlightRefresh = InFlightRefresh(generation: generation, task: task)

        do {
            let result = try await task.value
            if inFlightRefresh?.generation == generation {
                inFlightRefresh = nil
            }
            guard authGeneration == generation else {
                throw KioskAuthError.staleAuthGeneration
            }
            return result
        } catch {
            if inFlightRefresh?.generation == generation {
                inFlightRefresh = nil
            }
            throw error
        }
    }

    private func executeRefreshGrant(
        refreshToken: String,
        previousTokens: OAuthTokens,
        generation: UInt64,
        trigger: String
    ) async throws -> OAuthTokens {
        guard authGeneration == generation else {
            throw KioskAuthError.staleAuthGeneration
        }

        let startMs = clock.nowContinuousMonotonicMs
        let body = FormURLEncoder.encode([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", config.pfed.clientId)
        ])

        let request = HTTPRequest(
            url: config.pfed.tokenEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json"
            ],
            body: body
        )

        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let elapsedMs = max(0, clock.nowContinuousMonotonicMs - startMs)
            guard authGeneration == generation else {
                emitRefreshTelemetry(trigger: trigger, result: "stale_generation", statusCode: nil, durationMs: elapsedMs)
                throw KioskAuthError.staleAuthGeneration
            }
            emitRefreshTelemetry(trigger: trigger, result: "failed", statusCode: nil, durationMs: elapsedMs)
            throw KioskAuthError.tokenRefreshFailed(reason: "Transport error during token refresh")
        }

        let elapsedMs = max(0, clock.nowContinuousMonotonicMs - startMs)

        // Critical reentrancy guard: check authGeneration immediately after await BEFORE any state mutation.
        guard authGeneration == generation else {
            emitRefreshTelemetry(
                trigger: trigger,
                result: "stale_generation",
                statusCode: response.statusCode,
                durationMs: elapsedMs
            )
            throw KioskAuthError.staleAuthGeneration
        }

        if (200...299).contains(response.statusCode) {
            let newTokens = try OAuthTokenResponseParser.parse(
                data: response.body,
                nowMonotonicMs: clock.nowContinuousMonotonicMs,
                fallbackRefreshToken: previousTokens.refreshToken,
                fallbackIdToken: previousTokens.idToken,
                fallbackScope: previousTokens.scope
            )

            // Double-check generation immediately before writing to SecureTokenStore.
            guard authGeneration == generation else {
                emitRefreshTelemetry(
                    trigger: trigger,
                    result: "stale_generation",
                    statusCode: response.statusCode,
                    durationMs: elapsedMs
                )
                throw KioskAuthError.staleAuthGeneration
            }

            try tokenStore.saveTokens(newTokens)
            emitRefreshTelemetry(
                trigger: trigger,
                result: "success",
                statusCode: response.statusCode,
                durationMs: elapsedMs
            )
            return newTokens
        }

        if (response.statusCode == 400 || response.statusCode == 401),
           OAuthTokenResponseParser.isInvalidGrantResponse(data: response.body) {
            handleInvalidGrant(
                generation: generation,
                trigger: trigger,
                statusCode: response.statusCode,
                durationMs: elapsedMs
            )
            throw KioskAuthError.invalidGrant
        }

        emitRefreshTelemetry(
            trigger: trigger,
            result: "failed",
            statusCode: response.statusCode,
            durationMs: elapsedMs
        )
        throw KioskAuthError.tokenRefreshFailed(reason: "HTTP \(response.statusCode)")
    }

    private func handleInvalidGrant(
        generation: UInt64,
        trigger: String,
        statusCode: Int?,
        durationMs: Int64
    ) {
        guard authGeneration == generation else {
            return
        }
        authGeneration &+= 1
        inFlightRefresh = nil
        try? tokenStore.deleteTokens()
        logger.warning("Refresh token rejected with invalid_grant; session invalidated")
        emitRefreshTelemetry(
            trigger: trigger,
            result: "invalid_grant",
            statusCode: statusCode,
            durationMs: durationMs
        )
        if let handler = invalidGrantHandler {
            Task {
                await handler()
            }
        }
    }

    private func loadActiveTokens() throws -> OAuthTokens? {
        try tokenStore.loadTokens()
    }

    private func emitRefreshTelemetry(
        trigger: String,
        result: String,
        statusCode: Int?,
        durationMs: Int64
    ) {
        var attributes: [String: KioskMetricValue] = [
            "trigger": .string(trigger),
            "result": .string(result),
            "durationMs": .int64(durationMs)
        ]
        if let statusCode {
            attributes["statusCode"] = .int(statusCode)
        }
        telemetry?.emit(metric: .authTokenRefresh, attributes: attributes)
    }
}

/// Internal OAuth 2.0 token endpoint JSON response parser shared across `KioskAuth`.
internal enum OAuthTokenResponseParser: Sendable {
    private static let defaultExpiresInSec: Int64 = 300

    static func parse(
        data: Data,
        nowMonotonicMs: Int64,
        fallbackRefreshToken: String? = nil,
        fallbackIdToken: String? = nil,
        fallbackScope: String? = nil
    ) throws -> OAuthTokens {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw KioskAuthError.invalidTokenResponse(reason: "Token response is not valid JSON")
        }

        guard let dict = jsonObject as? [String: Any] else {
            throw KioskAuthError.invalidTokenResponse(reason: "Token response is not a JSON object")
        }

        guard let accessToken = (dict["access_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw KioskAuthError.invalidTokenResponse(reason: "Missing access_token")
        }

        let refreshToken: String?
        if let rawRefresh = (dict["refresh_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRefresh.isEmpty {
            refreshToken = rawRefresh
        } else {
            refreshToken = fallbackRefreshToken
        }

        let idToken: String?
        if let rawId = (dict["id_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawId.isEmpty {
            idToken = rawId
        } else {
            idToken = fallbackIdToken
        }

        let scope: String?
        if let rawScope = (dict["scope"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawScope.isEmpty {
            scope = rawScope
        } else {
            scope = fallbackScope
        }

        let expiresInSec = parseExpiresIn(dict["expires_in"], defaultExpiresInSec: defaultExpiresInSec)

        let (deltaMs, mulOverflow) = expiresInSec.multipliedReportingOverflow(by: 1_000)
        let expiresAtMonotonicMs: Int64
        if mulOverflow {
            expiresAtMonotonicMs = Int64.max
        } else {
            let (sum, addOverflow) = nowMonotonicMs.addingReportingOverflow(deltaMs)
            expiresAtMonotonicMs = addOverflow ? Int64.max : sum
        }

        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            expiresAtMonotonicMs: expiresAtMonotonicMs,
            scope: scope
        )
    }

    static func isInvalidGrantResponse(data: Data) -> Bool {
        if let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
           let errorCode = obj["error"] as? String {
            return errorCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "invalid_grant"
        }
        if let rawText = String(data: data, encoding: .utf8) {
            return rawText.lowercased().contains("invalid_grant")
        }
        return false
    }

    private static func parseExpiresIn(_ raw: Any?, defaultExpiresInSec: Int64) -> Int64 {
        guard let raw, !isJSONBoolean(raw) else {
            return defaultExpiresInSec
        }
        if let intVal = raw as? Int64 {
            return max(0, intVal)
        }
        if let intVal = raw as? Int {
            return max(0, Int64(intVal))
        }
        if let doubleVal = raw as? Double {
            guard doubleVal.isFinite else {
                return defaultExpiresInSec
            }
            if doubleVal <= 0 {
                return 0
            }
            if doubleVal >= Double(Int64.max) {
                return Int64.max
            }
            return Int64(doubleVal)
        }
        if let strVal = raw as? String,
           let parsed = Int64(strVal.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return max(0, parsed)
        }
        return defaultExpiresInSec
    }

    private static func isJSONBoolean(_ value: Any) -> Bool {
        if type(of: value) == Bool.self {
            return true
        }
        #if canImport(ObjectiveC)
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        #else
        if let number = value as? NSNumber {
            let objCType = String(cString: number.objCType)
            return objCType == "c" || objCType == "B"
        }
        #endif
        return false
    }
}
