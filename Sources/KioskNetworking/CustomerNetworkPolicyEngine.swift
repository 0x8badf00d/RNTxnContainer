import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Enforces all customer-session HTTP security policies (PRD §4 FR-4/FR-5/FR-6 & §5.4):
/// - `NO_COOKIES`: strips `Cookie` outbound and `Set-Cookie` inbound.
/// - Exact-host allowlist (`allowedInternalDomains` vs `allowedPublicAssetDomains`), blocking all other hosts.
/// - Scoped `Authorization: Bearer <token>` and `X-Kiosk-Associate-State: ACTIVE | DRAINING` injection
///   strictly on `allowedInternalDomains` (and explicit stripping on `allowedPublicAssetDomains`).
/// - `Cache-Control: no-store` forced on internal API responses; public CDN `Cache-Control` preserved.
/// - `3xx` redirect loop/hop cap, cross-host auth stripping, and unallowlisted redirect blocking.
/// - Single-flight `401` refresh with 1-retry maximum, skipping `isOneShotBody` / oversized payloads.
/// - `SessionTag` cancellation via `SessionRequestRegistry`, propagating `CancellationError` mid-flight.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class CustomerNetworkPolicyEngine: CustomerSessionNetworkController, Sendable {
    public typealias AssociateStateHeaderProvider = @Sendable () async -> AssociateStateHeader

    public static let defaultMaxRedirects: Int = 5

    private struct MutableState: Sendable {
        var activeCustomerSessionId: String?
        var associateStateHeader: AssociateStateHeader = .active
    }

    private let config: KioskHostConfig.NetworkConfig
    private let policy: DomainAllowlistPolicy
    private let transport: any HTTPTransport
    private let tokenProvider: any AccessTokenProvider
    private let associateStateHeaderProvider: AssociateStateHeaderProvider?
    private let telemetry: (any KioskTelemetrySink)?
    private let requestRegistry: SessionRequestRegistry
    private let maxRedirects: Int
    private let state = LockedBox(MutableState())

    public init(
        config: KioskHostConfig.NetworkConfig,
        transport: any HTTPTransport,
        tokenProvider: any AccessTokenProvider,
        associateStateHeaderProvider: AssociateStateHeaderProvider? = nil,
        telemetry: (any KioskTelemetrySink)? = nil,
        requestRegistry: SessionRequestRegistry = SessionRequestRegistry(),
        allowInsecureHTTP: Bool = false,
        maxRedirects: Int = defaultMaxRedirects
    ) {
        self.config = config
        self.policy = DomainAllowlistPolicy(config: config, allowInsecureHTTP: allowInsecureHTTP)
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.associateStateHeaderProvider = associateStateHeaderProvider
        self.telemetry = telemetry
        self.requestRegistry = requestRegistry
        self.maxRedirects = max(0, maxRedirects)
    }

    // MARK: - CustomerSessionNetworkController

    public func updateActiveCustomerSessionId(_ sessionId: String?) {
        state.withLock { $0.activeCustomerSessionId = sessionId }
    }

    public func updateAssociateStateHeader(_ stateHeader: AssociateStateHeader) {
        state.withLock { $0.associateStateHeader = stateHeader }
    }

    public func cancelAllCustomerRequests(forSessionId sessionId: String) {
        _ = requestRegistry.cancelAll(forSessionId: sessionId)
    }

    // MARK: - Request Execution

    /// Executes a customer HTTP request under the full kiosk network security policy.
    ///
    /// - Parameters:
    ///   - request: Outbound customer request.
    ///   - sessionId: Optional explicit customer session ID. When `nil`, uses the active session set via
    ///     `updateActiveCustomerSessionId(_:)`, throwing `KioskNetworkError.noActiveCustomerSession` if none is set.
    ///     When provided while an active session is set, throws `KioskNetworkError.staleSession` on mismatch.
    public func execute(
        _ request: HTTPRequest,
        sessionId: String? = nil
    ) async throws -> HTTPResponse {
        let effectiveSessionId = try resolveEffectiveSessionId(explicitSessionId: sessionId)

        let initialClassification = policy.classify(url: request.url)
        guard initialClassification != .blocked else {
            let blockedHost = request.url.host?.lowercased()
            emitHostBlocked(host: blockedHost, reason: "disallowed_host")
            throw KioskNetworkError.blockedHost(host: blockedHost)
        }

        if requestRegistry.isSessionEnded(effectiveSessionId) {
            throw CancellationError()
        }

        let cancelLatch = RequestCancellationLatch()
        let registrationToken = requestRegistry.register(sessionId: effectiveSessionId) {
            cancelLatch.cancel()
        }
        defer {
            requestRegistry.unregister(registrationToken)
            cancelLatch.detach()
        }

        if cancelLatch.isCancelled || Task.isCancelled {
            throw CancellationError()
        }

        let innerTask = Task<HTTPResponse, Error> { [weak cancelLatch] in
            if (cancelLatch?.isCancelled ?? false) || Task.isCancelled {
                throw CancellationError()
            }
            return try await self.performExecute(
                initialRequest: request,
                initialClassification: initialClassification
            )
        }

        guard cancelLatch.attach(innerTask) else {
            innerTask.cancel()
            throw CancellationError()
        }

        return try await withTaskCancellationHandler {
            try await innerTask.value
        } onCancel: {
            cancelLatch.cancel()
        }
    }

    private final class RequestCancellationLatch: Sendable {
        private struct LatchState: Sendable {
            var isCancelled: Bool = false
            var task: Task<HTTPResponse, Error>?
        }

        private let box = LockedBox(LatchState())

        var isCancelled: Bool {
            box.read { $0.isCancelled }
        }

        func cancel() {
            let taskToCancel: Task<HTTPResponse, Error>? = box.withLock { state in
                state.isCancelled = true
                return state.task
            }
            taskToCancel?.cancel()
        }

        func attach(_ task: Task<HTTPResponse, Error>) -> Bool {
            let alreadyCancelled: Bool = box.withLock { state in
                state.task = task
                return state.isCancelled
            }
            if alreadyCancelled {
                task.cancel()
                return false
            }
            return true
        }

        func detach() {
            box.withLock { state in
                state.task = nil
            }
        }
    }

    // MARK: - Private Execution Pipeline

    private func resolveEffectiveSessionId(explicitSessionId: String?) throws -> String {
        let currentActive = state.read { $0.activeCustomerSessionId }
        if let explicitSessionId {
            if let currentActive, currentActive != explicitSessionId {
                throw KioskNetworkError.staleSession(
                    requestSessionId: explicitSessionId,
                    activeSessionId: currentActive
                )
            }
            return explicitSessionId
        }
        guard let currentActive else {
            throw KioskNetworkError.noActiveCustomerSession
        }
        return currentActive
    }

    private func currentAssociateStateHeader() async -> AssociateStateHeader {
        if let associateStateHeaderProvider {
            return await associateStateHeaderProvider()
        }
        return state.read { $0.associateStateHeader }
    }

    private func performExecute(
        initialRequest: HTTPRequest,
        initialClassification: DomainClassification
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()

        var currentRequest = initialRequest
        var currentClassification = initialClassification
        var usedAccessToken: String?
        var didRetry401 = false
        var redirectCount = 0

        // NO_COOKIES on initial request
        currentRequest.removeHeader(forName: "Cookie")

        switch currentClassification {
        case .internalDomain:
            let token = try await tokenProvider.validAccessToken()
            try Task.checkCancellation()
            let associateState = await currentAssociateStateHeader()
            try Task.checkCancellation()
            currentRequest.setHeader("Bearer \(token)", forName: "Authorization")
            currentRequest.setHeader(associateState.rawValue, forName: AssociateStateHeader.headerName)
            usedAccessToken = token
        case .publicAssetDomain:
            currentRequest.removeHeader(forName: "Authorization")
            currentRequest.removeHeader(forName: AssociateStateHeader.headerName)
            usedAccessToken = nil
        case .blocked:
            let blockedHost = currentRequest.url.host?.lowercased()
            emitHostBlocked(host: blockedHost, reason: "disallowed_host")
            throw KioskNetworkError.blockedHost(host: blockedHost)
        }

        while true {
            try Task.checkCancellation()
            currentRequest.removeHeader(forName: "Cookie")

            let rawResponse = try await transport.send(currentRequest)
            try Task.checkCancellation()

            // NO_COOKIES on every response
            let sanitizedResponse = rawResponse.removingHeader(forName: "Set-Cookie")

            // Single-flight 401 refresh (max 1 retry, internal domains only, replayable bodies only)
            if sanitizedResponse.statusCode == 401,
               currentClassification == .internalDomain,
               !didRetry401,
               let failedToken = usedAccessToken
            {
                let replayability = ReplayableBodyClassifier.classify(
                    request: currentRequest,
                    maxRetryBodyBytes: config.maxRetryBodyBytes
                )
                if replayability == .replayable {
                    didRetry401 = true
                    let refreshedToken = try await tokenProvider.refreshAfterUnauthorized(
                        failedAccessToken: failedToken
                    )
                    try Task.checkCancellation()
                    let associateState = await currentAssociateStateHeader()
                    try Task.checkCancellation()
                    currentRequest.setHeader("Bearer \(refreshedToken)", forName: "Authorization")
                    currentRequest.setHeader(associateState.rawValue, forName: AssociateStateHeader.headerName)
                    usedAccessToken = refreshedToken
                    continue
                } else {
                    return finalizeResponse(sanitizedResponse, classification: currentClassification)
                }
            }

            // Handle 3xx redirects
            if Self.isRedirectStatusCode(sanitizedResponse.statusCode),
               let location = sanitizedResponse.headerValue(forName: "Location"),
               !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                if redirectCount >= maxRedirects {
                    throw KioskNetworkError.tooManyRedirects(limit: maxRedirects)
                }

                let trimmedLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let nextURL = URL(string: trimmedLocation, relativeTo: currentRequest.url)?.absoluteURL else {
                    throw KioskNetworkError.invalidURL
                }

                let sourceHost = currentRequest.url.host?.lowercased()
                let decision = policy.evaluateRedirect(from: currentRequest.url, to: nextURL)

                switch decision {
                case .block(let blockedHost):
                    emitHostBlocked(host: blockedHost, reason: "redirect_blocked")
                    throw KioskNetworkError.redirectBlocked(host: blockedHost)

                case .allowCrossHostStripAuth(let nextClassification):
                    let hadCredentials = currentRequest.headerValue(forName: "Authorization") != nil
                        || currentRequest.headerValue(forName: AssociateStateHeader.headerName) != nil
                    currentRequest.removeHeader(forName: "Authorization")
                    currentRequest.removeHeader(forName: AssociateStateHeader.headerName)
                    currentRequest.removeHeader(forName: "Cookie")
                    usedAccessToken = nil
                    if hadCredentials {
                        emitRedirectAuthStripped(
                            fromHost: sourceHost,
                            toHost: nextURL.host?.lowercased()
                        )
                    }
                    currentClassification = nextClassification

                case .allowSameHost(let nextClassification):
                    currentRequest.removeHeader(forName: "Cookie")
                    if nextClassification != .internalDomain {
                        currentRequest.removeHeader(forName: "Authorization")
                        currentRequest.removeHeader(forName: AssociateStateHeader.headerName)
                        usedAccessToken = nil
                    }
                    currentClassification = nextClassification
                }

                applyRedirectMethodSemantics(
                    statusCode: sanitizedResponse.statusCode,
                    request: &currentRequest
                )
                currentRequest.url = nextURL
                redirectCount += 1
                continue
            }

            return finalizeResponse(sanitizedResponse, classification: currentClassification)
        }
    }

    private func finalizeResponse(
        _ response: HTTPResponse,
        classification: DomainClassification
    ) -> HTTPResponse {
        let cookieFree = response.removingHeader(forName: "Set-Cookie")
        switch classification {
        case .internalDomain:
            return cookieFree.settingHeader("no-store", forName: "Cache-Control")
        case .publicAssetDomain, .blocked:
            return cookieFree
        }
    }

    private static func isRedirectStatusCode(_ statusCode: Int) -> Bool {
        switch statusCode {
        case 301, 302, 303, 307, 308:
            return true
        default:
            return false
        }
    }

    private func applyRedirectMethodSemantics(statusCode: Int, request: inout HTTPRequest) {
        let upperMethod = request.method.uppercased()
        if statusCode == 303 || ((statusCode == 301 || statusCode == 302) && upperMethod == "POST") {
            if upperMethod != "GET" && upperMethod != "HEAD" {
                request.method = "GET"
            }
            request.body = nil
            request.isOneShotBody = false
            request.removeHeader(forName: "Content-Length")
            request.removeHeader(forName: "Content-Type")
        }
    }

    // MARK: - PII-Free Telemetry

    private func emitHostBlocked(host: String?, reason: String) {
        var attributes: [String: KioskMetricValue] = [
            "reason": .string(reason),
        ]
        if let host, !host.isEmpty {
            attributes["host"] = .string(host)
        }
        telemetry?.emit(metric: .networkHostBlocked, attributes: attributes)
    }

    private func emitRedirectAuthStripped(fromHost: String?, toHost: String?) {
        var attributes: [String: KioskMetricValue] = [:]
        if let fromHost, !fromHost.isEmpty {
            attributes["from_host"] = .string(fromHost)
        }
        if let toHost, !toHost.isEmpty {
            attributes["to_host"] = .string(toHost)
        }
        telemetry?.emit(metric: .networkRedirectAuthStripped, attributes: attributes)
    }
}
