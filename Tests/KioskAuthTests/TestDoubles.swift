import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KioskCore
import KioskAuth

/// Controllable deterministic monotonic clock for unit tests.
final class FakeMonotonicClock: MonotonicClock, @unchecked Sendable {
    private struct State: Sendable {
        var monotonicMs: Int64
        var continuousMs: Int64
    }

    private let state: LockedBox<State>
    let bootSessionId: String

    init(
        initialMonotonicMs: Int64 = 100_000,
        initialContinuousMs: Int64? = nil,
        bootSessionId: String = "test-boot-session"
    ) {
        self.state = LockedBox(State(
            monotonicMs: initialMonotonicMs,
            continuousMs: initialContinuousMs ?? initialMonotonicMs
        ))
        self.bootSessionId = bootSessionId
    }

    var nowMonotonicMs: Int64 {
        state.read { $0.monotonicMs }
    }

    var nowContinuousMonotonicMs: Int64 {
        state.read { $0.continuousMs }
    }

    func advance(byMs delta: Int64, sleepInclusiveOnly: Bool = false) {
        state.withLock { s in
            if !sleepInclusiveOnly {
                s.monotonicMs += delta
            }
            s.continuousMs += delta
        }
    }

    func sleep(milliseconds: Int64) async throws {
        if milliseconds > 0 {
            advance(byMs: milliseconds)
        }
        await Task.yield()
    }
}

/// Thread-safe in-memory `SecureTokenStore` test double.
final class InMemorySecureTokenStore: SecureTokenStore, @unchecked Sendable {
    private struct State: Sendable {
        var tokens: OAuthTokens?
        var pendingRevocationToken: String?
    }

    private let state = LockedBox(State())

    func saveTokens(_ tokens: OAuthTokens) throws {
        state.withLock { $0.tokens = tokens }
    }

    func loadTokens() throws -> OAuthTokens? {
        state.read { $0.tokens }
    }

    func deleteTokens() throws {
        state.withLock { $0.tokens = nil }
    }

    func savePendingRevocationToken(_ refreshToken: String) throws {
        state.withLock { $0.pendingRevocationToken = refreshToken }
    }

    func loadPendingRevocationToken() throws -> String? {
        state.read { $0.pendingRevocationToken }
    }

    func deletePendingRevocationToken() throws {
        state.withLock { $0.pendingRevocationToken = nil }
    }

    func snapshotAuthNamespaceKeys() throws -> Set<String> {
        state.read { s in
            var keys = Set<String>()
            if s.tokens != nil { keys.insert("oauth_tokens") }
            if s.pendingRevocationToken != nil { keys.insert("pending_revocation_token") }
            return keys
        }
    }

    func wipeAuthNamespace() throws {
        state.withLock { s in
            s.tokens = nil
            s.pendingRevocationToken = nil
        }
    }
}

/// Scriptable `HTTPTransport` test double recording every request.
final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private let recorded = LockedBox<[HTTPRequest]>([])
    private let handlerBox: LockedBox<Handler>

    init(handler: @escaping Handler) {
        self.handlerBox = LockedBox(handler)
    }

    func setHandler(_ handler: @escaping Handler) {
        handlerBox.write(handler)
    }

    var requests: [HTTPRequest] {
        recorded.read()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recorded.withLock { $0.append(request) }
        let handler = handlerBox.read()
        return try await handler(request)
    }
}

/// Async gate allowing tests to pause and release an in-flight transport call deterministically.
actor AsyncGate {
    private var arrivedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasArrived = false
    private var isReleased = false

    func arriveAndWait() async {
        hasArrived = true
        arrivedContinuation?.resume()
        arrivedContinuation = nil
        if isReleased { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilArrived() async {
        if hasArrived { return }
        await withCheckedContinuation { continuation in
            arrivedContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

/// Mock `OAuthWebViewPresenter` that returns a scripted callback URL or error.
final class MockWebViewPresenter: OAuthWebViewPresenter, @unchecked Sendable {
    typealias Handler = @Sendable (URL, Set<String>, String) async throws -> URL

    private let handlerBox: LockedBox<Handler>
    private let invocationsBox = LockedBox<[(URL, Set<String>, String)]>([])

    init(handler: @escaping Handler) {
        self.handlerBox = LockedBox(handler)
    }

    var invocations: [(URL, Set<String>, String)] {
        invocationsBox.read()
    }

    @MainActor
    func authenticate(
        authorizeURL: URL,
        allowedHosts: Set<String>,
        redirectScheme: String
    ) async throws -> URL {
        invocationsBox.withLock { $0.append((authorizeURL, allowedHosts, redirectScheme)) }
        let handler = handlerBox.read()
        return try await handler(authorizeURL, allowedHosts, redirectScheme)
    }
}

/// Mock `AirshipBridge` recording associate identify/reset calls and silent push handler.
final class MockAirshipBridge: AirshipBridge, @unchecked Sendable {
    private struct State: Sendable {
        var channelId: String?
        var identifiedIds: [String] = []
        var resetCount: Int = 0
        var tickleHandler: (@Sendable () -> Void)?
    }

    private let state: LockedBox<State>

    init(channelId: String? = "airship-channel-001") {
        self.state = LockedBox(State(channelId: channelId))
    }

    var channelId: String? {
        get async { state.read { $0.channelId } }
    }

    var identifiedIds: [String] {
        state.read { $0.identifiedIds }
    }

    var resetCount: Int {
        state.read { $0.resetCount }
    }

    func identifyAssociate(_ associateId: String) async throws {
        state.withLock { $0.identifiedIds.append(associateId) }
    }

    func resetAssociate() async throws {
        state.withLock { $0.resetCount += 1 }
    }

    func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.tickleHandler = handler }
    }
}

/// Recording `KioskTelemetrySink` for PII-free telemetry assertions.
final class RecordingTelemetrySink: KioskTelemetrySink, @unchecked Sendable {
    struct Event: Sendable, Equatable {
        let name: String
        let attributes: [String: KioskMetricValue]
    }

    private let eventsBox = LockedBox<[Event]>([])

    var events: [Event] {
        eventsBox.read()
    }

    func emit(name: String, attributes: [String: KioskMetricValue]) {
        eventsBox.withLock { $0.append(Event(name: name, attributes: attributes)) }
    }
}

enum AuthTestFixtures {
    static func makeConfig(
        deviceBindEndpointUrl: URL? = nil,
        proactiveRefreshBufferSec: Int64 = 30
    ) -> KioskHostConfig {
        KioskHostConfig(
            pfed: KioskHostConfig.PFedConfig(
                issuerUrl: URL(string: "https://auth.kiosk.example.com")!,
                authorizationEndpoint: URL(string: "https://auth.kiosk.example.com/as/authorization.oauth2")!,
                tokenEndpoint: URL(string: "https://auth.kiosk.example.com/as/token.oauth2")!,
                revocationEndpoint: URL(string: "https://auth.kiosk.example.com/as/revoke_token.oauth2")!,
                clientId: "kiosk-pos-ios-client",
                redirectUri: URL(string: "kiosk-pos-ios://oauth/callback")!,
                scopes: ["openid", "profile", "offline_access"],
                additionalAllowedAuthHosts: ["mfa.kiosk.example.com"]
            ),
            timeclock: KioskHostConfig.TimeclockConfig(
                statusEndpointUrl: URL(string: "https://timeclock.kiosk.example.com/shift/status")!,
                deviceBindEndpointUrl: deviceBindEndpointUrl
            ),
            network: KioskHostConfig.NetworkConfig(
                allowedInternalDomains: ["api.kiosk.example.com"],
                proactiveRefreshBufferSec: proactiveRefreshBufferSec
            ),
            device: KioskDeviceConfig(
                storeId: "STORE-042",
                kioskId: "KIOSK-007",
                terminalId: "TERM-99",
                environment: .stage
            )
        )
    }

    static func makeJWT(payload: [String: Any]) -> String {
        let headerData = try! JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
        let payloadData = try! JSONSerialization.data(withJSONObject: payload)
        let header = SHA256Hasher.base64URLEncode(headerData)
        let body = SHA256Hasher.base64URLEncode(payloadData)
        return "\(header).\(body).fake-signature"
    }
}

struct MockTransportError: Error {}
