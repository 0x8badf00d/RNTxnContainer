import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import XCTest
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskAuth)
import KioskAuth
#endif
#if canImport(KioskTimeclock)
import KioskTimeclock
#endif
#if canImport(KioskNetworking)
import KioskNetworking
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif
#if canImport(KioskVerification)
import KioskVerification
#endif

// MARK: - Deterministic Monotonic Clock

final class ManualMonotonicClock: MonotonicClock, @unchecked Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let deadlineMs: Int64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State: Sendable {
        var nowMs: Int64
        var continuousMs: Int64
        var bootSessionId: String
        var waiters: [Waiter] = []
        var registrationCount: Int = 0
    }

    private let state: LockedBox<State>

    init(startMs: Int64 = 10_000, bootSessionId: String = "boot-integration-1") {
        self.state = LockedBox(State(nowMs: startMs, continuousMs: startMs, bootSessionId: bootSessionId))
    }

    var bootSessionId: String { state.read().bootSessionId }
    var nowMonotonicMs: Int64 { state.read().nowMs }
    var nowContinuousMonotonicMs: Int64 { state.read().continuousMs }
    var waiterCount: Int { state.read().waiters.count }
    var waiterRegistrationCount: Int { state.read().registrationCount }

    func setBootSessionId(_ newId: String) {
        state.withLock { $0.bootSessionId = newId }
    }

    func waitForWaiters(atLeast count: Int, timeoutNanoseconds: UInt64 = 2_000_000_000) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while waiterCount < count && DispatchTime.now().uptimeNanoseconds < deadline {
            await Task.yield()
            if waiterCount < count {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    func waitForNewWaiter(after previousRegistrationCount: Int, timeoutNanoseconds: UInt64 = 2_000_000_000) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while waiterRegistrationCount <= previousRegistrationCount && DispatchTime.now().uptimeNanoseconds < deadline {
            await Task.yield()
            if waiterRegistrationCount <= previousRegistrationCount {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    func advance(by milliseconds: Int64) {
        let ready: [Waiter] = state.withLock { s in
            s.nowMs += milliseconds
            s.continuousMs += milliseconds
            let due = s.waiters.filter { $0.deadlineMs <= s.nowMs }
            s.waiters.removeAll { $0.deadlineMs <= s.nowMs }
            return due
        }
        for waiter in ready {
            waiter.continuation.resume(returning: ())
        }
    }

    func sleep(milliseconds: Int64) async throws {
        if milliseconds <= 0 {
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        let waiterId = UUID()
        enum RegistrationOutcome {
            case resumeNow
            case cancelled
            case registered
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: RegistrationOutcome = state.withLock { s in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    let deadline = s.nowMs + milliseconds
                    if deadline <= s.nowMs {
                        return .resumeNow
                    }
                    s.waiters.append(Waiter(id: waiterId, deadlineMs: deadline, continuation: continuation))
                    s.registrationCount += 1
                    return .registered
                }
                switch outcome {
                case .resumeNow:
                    continuation.resume(returning: ())
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .registered:
                    break
                }
            }
        } onCancel: {
            let cancelled: Waiter? = state.withLock { s in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return s.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func sleep(untilMonotonicMs deadlineMs: Int64) async throws {
        try Task.checkCancellation()
        let waiterId = UUID()
        enum RegistrationOutcome {
            case resumeNow
            case cancelled
            case registered
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: RegistrationOutcome = state.withLock { s in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if deadlineMs <= s.nowMs {
                        return .resumeNow
                    }
                    s.waiters.append(Waiter(id: waiterId, deadlineMs: deadlineMs, continuation: continuation))
                    s.registrationCount += 1
                    return .registered
                }
                switch outcome {
                case .resumeNow:
                    continuation.resume(returning: ())
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .registered:
                    break
                }
            }
        } onCancel: {
            let cancelled: Waiter? = state.withLock { s in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return s.waiters.remove(at: idx)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }
}

// MARK: - In-Memory Token Store & Crash Record Store

final class InMemoryTokenStore: SecureTokenStore, @unchecked Sendable {
    private struct State: Sendable {
        var tokens: OAuthTokens?
        var pendingRevocationToken: String?
    }

    private let state = LockedBox(State())

    func saveTokens(_ tokens: OAuthTokens) throws {
        state.withLock { $0.tokens = tokens }
    }

    func loadTokens() throws -> OAuthTokens? {
        state.read().tokens
    }

    func deleteTokens() throws {
        state.withLock { $0.tokens = nil }
    }

    func savePendingRevocationToken(_ refreshToken: String) throws {
        state.withLock { $0.pendingRevocationToken = refreshToken }
    }

    func loadPendingRevocationToken() throws -> String? {
        state.read().pendingRevocationToken
    }

    func deletePendingRevocationToken() throws {
        state.withLock { $0.pendingRevocationToken = nil }
    }

    func snapshotAuthNamespaceKeys() throws -> Set<String> {
        state.withLock { s in
            var keys = Set<String>()
            if s.tokens != nil { keys.insert("kiosk.oauth.tokens") }
            if s.pendingRevocationToken != nil { keys.insert("kiosk.oauth.pending_revocation") }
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

final class InMemoryCrashStore: CrashRecordStore, @unchecked Sendable {
    private let recordsBox = LockedBox<[CrashRecord]>([])

    func loadCrashRecords() throws -> [CrashRecord] {
        recordsBox.read()
    }

    func saveCrashRecords(_ records: [CrashRecord]) throws {
        recordsBox.write(records)
    }

    func clearCrashRecords() throws {
        recordsBox.write([])
    }
}

// MARK: - Telemetry Sink

final class RecordingTelemetrySink: KioskTelemetrySink, @unchecked Sendable {
    struct Event: Sendable, Equatable {
        let name: String
        let attributes: [String: KioskMetricValue]
    }

    private let eventsBox = LockedBox<[Event]>([])

    func emit(name: String, attributes: [String: KioskMetricValue]) {
        eventsBox.withLock { $0.append(Event(name: name, attributes: attributes)) }
    }

    var events: [Event] { eventsBox.read() }

    func count(named name: String) -> Int {
        eventsBox.read().filter { $0.name == name }.count
    }
}

// MARK: - Stub OAuth WebView Presenter & Airship Bridge

final class StubOAuthWebViewPresenter: OAuthWebViewPresenter, @unchecked Sendable {
    private let authCode: String

    init(authCode: String = "integration-auth-code-123") {
        self.authCode = authCode
    }

    @MainActor
    func authenticate(
        authorizeURL: URL,
        allowedHosts: Set<String>,
        redirectScheme: String
    ) async throws -> URL {
        _ = allowedHosts
        let components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)
        let stateParam = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
        return URL(string: "\(redirectScheme)://callback?code=\(authCode)&state=\(stateParam)")!
    }
}

final class StubAirshipBridge: AirshipBridge, @unchecked Sendable {
    private struct State: Sendable {
        var channelId: String? = "airship-channel-integration-1"
        var identifiedAssociates: [String] = []
        var resetCount: Int = 0
        var tickleHandler: (@Sendable () -> Void)?
    }

    private let state = LockedBox(State())

    var channelId: String? {
        get async { state.read().channelId }
    }

    func identifyAssociate(_ associateId: String) async throws {
        state.withLock { $0.identifiedAssociates.append(associateId) }
    }

    func resetAssociate() async throws {
        state.withLock { $0.resetCount += 1 }
    }

    func setSilentPushTickleHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.tickleHandler = handler }
    }

    func simulateSilentPushTickle() {
        let handler = state.read().tickleHandler
        handler?()
    }

    var resetCount: Int { state.read().resetCount }
    var identifiedAssociates: [String] { state.read().identifiedAssociates }
}

// MARK: - Stub Runtime Host, OS Sanitizer & Sandbox Inspector

final class StubCustomerRuntimeHost: CustomerRuntimeHost, @unchecked Sendable {
    private struct State: Sendable {
        var prebootedSessionIds: [String] = []
        var mountedSessionIds: [String] = []
        var tornDownSessionIds: [String] = []
        var maskCount: Int = 0
        var loginScreenCount: Int = 0
        var laneClosedReasons: [String] = []
        var onTeardownHook: (@Sendable (String) -> Void)?
    }

    private let recordHistory: Bool
    private let state = LockedBox(State())

    init(recordHistory: Bool = true) {
        self.recordHistory = recordHistory
    }

    func setOnTeardownHook(_ hook: (@Sendable (String) -> Void)?) {
        state.withLock { $0.onTeardownHook = hook }
    }

    @MainActor
    func preboot(sessionId: String) async throws {
        if recordHistory {
            state.withLock { $0.prebootedSessionIds.append(sessionId) }
        }
    }

    @MainActor
    func mountReadySurface(sessionId: String) {
        if recordHistory {
            state.withLock { $0.mountedSessionIds.append(sessionId) }
        }
    }

    @MainActor
    func maskCustomerView() {
        state.withLock { $0.maskCount += 1 }
    }

    @MainActor
    func teardownNonBlocking(sessionId: String, reason: String) {
        _ = reason
        let hook: (@Sendable (String) -> Void)? = state.withLock { s in
            if recordHistory {
                s.tornDownSessionIds.append(sessionId)
            }
            return s.onTeardownHook
        }
        hook?(sessionId)
    }

    @MainActor
    func showLoginScreen(errorMessage: String?) {
        _ = errorMessage
        state.withLock { $0.loginScreenCount += 1 }
    }

    @MainActor
    func showLaneClosedScreen(reason: String) {
        state.withLock { $0.laneClosedReasons.append(reason) }
    }

    var prebootedSessionIds: [String] { state.read().prebootedSessionIds }
    var tornDownSessionIds: [String] { state.read().tornDownSessionIds }
    var loginScreenCount: Int { state.read().loginScreenCount }
    var laneClosedReasons: [String] { state.read().laneClosedReasons }
}

final class StubOSSanitizer: OSSanitizer, @unchecked Sendable {
    private struct State: Sendable {
        var clipboardHasContent: Bool = false
        var ttsSpeaking: Bool = false
        var clipboardWipeCount: Int = 0
        var ttsStopCount: Int = 0
        var screenReaderActive: Bool = false
        var screenReaderObserver: (@Sendable (Bool) -> Void)?
    }

    private let state = LockedBox(State())

    func dirtyClipboardAndTTS() {
        state.withLock {
            $0.clipboardHasContent = true
            $0.ttsSpeaking = true
        }
    }

    func setScreenReaderActive(_ active: Bool) {
        let observer: (@Sendable (Bool) -> Void)? = state.withLock { s in
            s.screenReaderActive = active
            return s.screenReaderObserver
        }
        observer?(active)
    }

    var clipboardHasContent: Bool { state.read().clipboardHasContent }
    var ttsSpeaking: Bool { state.read().ttsSpeaking }
    var clipboardWipeCount: Int { state.read().clipboardWipeCount }
    var ttsStopCount: Int { state.read().ttsStopCount }

    @MainActor func installGlobalInputSanitization() {}
    @MainActor func dismissKeyboardAndSanitize() {}

    @MainActor func clearClipboard() {
        state.withLock {
            $0.clipboardHasContent = false
            $0.clipboardWipeCount += 1
        }
    }

    @MainActor func stopSpeechSynthesis() {
        state.withLock {
            $0.ttsSpeaking = false
            $0.ttsStopCount += 1
        }
    }

    @MainActor func showPrivacyShield() {}
    @MainActor func hidePrivacyShield() {}

    @MainActor var isScreenReaderActive: Bool {
        state.read().screenReaderActive
    }

    @MainActor func observeScreenReaderChanges(
        _ handler: @escaping @Sendable (Bool) -> Void
    ) -> any KioskCancellable {
        state.withLock { $0.screenReaderObserver = handler }
        return AnyKioskCancellable { [weak self] in
            self?.state.withLock { $0.screenReaderObserver = nil }
        }
    }
}

final class StubSandboxInspector: SandboxInspector, @unchecked Sendable {
    private struct State: Sendable {
        var files: Set<String> = ["Library/Caches/kiosk-public-cdn/logo.png"]
        var cookieCount: Int = 0
        var internalCachedURLs: Set<String> = []
    }

    private let state = LockedBox(State())
    private let tokenStore: InMemoryTokenStore
    private let sanitizer: StubOSSanitizer

    init(tokenStore: InMemoryTokenStore, sanitizer: StubOSSanitizer) {
        self.tokenStore = tokenStore
        self.sanitizer = sanitizer
    }

    func addFile(_ path: String) {
        state.withLock { _ = $0.files.insert(path) }
    }

    func removeCustomerFiles(prefix: String) {
        state.withLock { s in
            s.files = s.files.filter { !$0.hasPrefix(prefix) }
        }
    }

    var allFiles: Set<String> { state.read().files }

    func captureFilesystemSnapshot(excludedSubpaths: Set<String>) throws -> Set<String> {
        let files = state.read().files
        return files.filter { path in
            !excludedSubpaths.contains { excluded in
                path == excluded || path.hasPrefix(excluded + "/")
            }
        }
    }

    func captureKeychainAuthKeys() throws -> Set<String> {
        try tokenStore.snapshotAuthNamespaceKeys()
    }

    func captureHTTPCookieCount() throws -> Int {
        state.read().cookieCount
    }

    func captureInternalCachedURLs(internalDomains: Set<String>) throws -> Set<String> {
        _ = internalDomains
        return state.read().internalCachedURLs
    }

    func captureClipboardHasContent() async -> Bool {
        sanitizer.clipboardHasContent
    }
}

// MARK: - Scripted HTTP Transport

final class ScriptedHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private let recordHistory: Bool
    private let handlerBox: LockedBox<Handler>
    private let requestsBox = LockedBox<[HTTPRequest]>([])

    init(recordHistory: Bool = true, handler: @escaping Handler) {
        self.recordHistory = recordHistory
        self.handlerBox = LockedBox(handler)
    }

    func setHandler(_ handler: @escaping Handler) {
        handlerBox.write(handler)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if recordHistory {
            requestsBox.withLock { $0.append(request) }
        }
        let handler = handlerBox.read()
        return try await handler(request)
    }

    var recordedRequests: [HTTPRequest] { requestsBox.read() }

    func requests(matchingHost host: String) -> [HTTPRequest] {
        requestsBox.read().filter { $0.url.host?.lowercased() == host.lowercased() }
    }

    func requests(matchingPathContains pathFragment: String) -> [HTTPRequest] {
        requestsBox.read().filter { $0.url.path.contains(pathFragment) }
    }
}

// MARK: - Helpers (JWT, Config, Process RSS)

func makeTestJWT(
    sub: String = "assoc-001",
    name: String = "Taylor Associate",
    roles: [String] = ["cashier"],
    permissions: [String] = ["pos.checkout"],
    storeId: String = "store-042"
) -> String {
    func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let header = try! JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
    let payload = try! JSONSerialization.data(withJSONObject: [
        "sub": sub,
        "name": name,
        "roles": roles,
        "permissions": permissions,
        "store_id": storeId
    ])
    return "\(base64URL(header)).\(base64URL(payload)).sig"
}

func makeIntegrationConfig(
    hardIdleTimeoutMs: Int64 = 60_000,
    screenReaderMultiplier: Double = 2.5,
    maxHoldDurationMs: Int64 = 90_000,
    pollIntervalMs: Int64 = 300_000,
    offlineLogoutThresholdMs: Int64 = 900_000,
    maxDrainDurationMs: Int64 = 300_000,
    debounceWindowMs: Int64 = 2_000,
    networkRetryDelayMs: Int64 = 5_000,
    telemetry: RecordingTelemetrySink? = nil
) -> KioskHostConfig {
    let metricHandler: KioskHostMetricHandler?
    if let telemetry {
        metricHandler = { name, attributes in
            telemetry.emit(name: name, attributes: attributes)
        }
    } else {
        metricHandler = nil
    }
    return KioskHostConfig(
        pfed: KioskHostConfig.PFedConfig(
            issuerUrl: URL(string: "https://pfed.internal.example.com")!,
            authorizationEndpoint: URL(string: "https://pfed.internal.example.com/as/authorization.oauth2")!,
            tokenEndpoint: URL(string: "https://pfed.internal.example.com/as/token.oauth2")!,
            revocationEndpoint: URL(string: "https://pfed.internal.example.com/as/revoke_token.oauth2")!,
            clientId: "kiosk-ios-pos",
            redirectUri: URL(string: "kioskpos://callback")!,
            scopes: ["openid", "profile", "offline_access"]
        ),
        timeclock: KioskHostConfig.TimeclockConfig(
            statusEndpointUrl: URL(string: "https://timeclock.internal.example.com/shift/status")!,
            deviceBindEndpointUrl: nil,
            pollIntervalMs: pollIntervalMs,
            offlineLogoutThresholdMs: offlineLogoutThresholdMs,
            maxDrainDurationMs: maxDrainDurationMs,
            debounceWindowMs: debounceWindowMs,
            networkRetryDelayMs: networkRetryDelayMs
        ),
        network: KioskHostConfig.NetworkConfig(
            allowedInternalDomains: ["api.internal.example.com", "pos.internal.example.com"],
            allowedPublicAssetDomains: ["cdn.assets.example.com"]
        ),
        customerSession: KioskHostConfig.CustomerSessionConfig(
            hardIdleTimeoutMs: hardIdleTimeoutMs,
            screenReaderMultiplier: screenReaderMultiplier,
            maxHoldDurationMs: maxHoldDurationMs
        ),
        device: KioskDeviceConfig(
            storeId: "store-042",
            kioskId: "kiosk-07",
            terminalId: "term-07",
            environment: .prod
        ),
        onHostMetric: metricHandler
    )
}

func makeJSONResponse(url: URL, statusCode: Int = 200, headers: [String: String] = [:], object: Any) -> HTTPResponse {
    let data = try! JSONSerialization.data(withJSONObject: object)
    var merged = headers
    merged["Content-Type"] = "application/json"
    return HTTPResponse(statusCode: statusCode, headers: merged, body: data, finalURL: url)
}

/// Reads real process resident set size (RSS) in bytes on Linux (`/proc/self/statm`) and Apple (`mach_task_basic_info`).
func currentProcessResidentMemoryBytes() -> UInt64 {
    #if os(Linux)
    guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else {
        return 0
    }
    let parts = statm.split(separator: " ")
    guard parts.count >= 2, let residentPages = UInt64(parts[1]) else {
        return 0
    }
    let pageSize = UInt64(sysconf(Int32(_SC_PAGESIZE)))
    return residentPages * pageSize
    #elseif canImport(Darwin)
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let result: kern_return_t = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    #else
    return 0
    #endif
}
