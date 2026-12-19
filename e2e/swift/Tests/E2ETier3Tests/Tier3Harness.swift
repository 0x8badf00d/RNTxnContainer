import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import E2ETestSupport
import KioskCore
import KioskAuth
import KioskTimeclock
import KioskNetworking
import KioskLifecycle
import KioskVerification

/// Swift 6 strict-concurrency-safe thread-safe array recorder using synchronous NSLock helpers.
final class LockedEventLog<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        let copy = storage
        lock.unlock()
        return copy
    }

    var count: Int {
        lock.lock()
        let c = storage.count
        lock.unlock()
        return c
    }
}

/// Swift 6 strict-concurrency-safe mutable value box using synchronous NSLock helpers.
final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    func get() -> Value {
        lock.lock()
        let v = storage
        lock.unlock()
        return v
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    @discardableResult
    func modify<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

/// Composable opaque-box test rig wiring all public Kiosk* coordinators with E2ETestSupport doubles.
final class Tier3KioskRig: @unchecked Sendable {
    let config: KioskHostConfig
    let clock: FakeMonotonicClock
    let tokenStore: InMemoryTokenStore
    let shellTransport: ScriptedHTTPTransport
    let customerTransport: ScriptedHTTPTransport
    let webViewPresenter: FakeOAuthWebViewPresenter
    let airship: FakeAirshipBridge
    let runtimeHost: FakeCustomerRuntimeHost
    let sanitizer: FakeOSSanitizer
    let crashStore: InMemoryCrashRecordStore
    let telemetry: RecordingTelemetrySink
    let sandbox: FakeSandboxInspector

    let revocationQueue: PendingRevocationQueue
    let authController: AssociateAuthController
    let timeclockClient: TimeclockHTTPClient
    let networkEngine: CustomerNetworkPolicyEngine
    let crashBreaker: CrashCircuitBreaker
    let bootSweep: BootSweepCoordinator
    let lifecycle: KioskLifecycleController
    let shiftSync: ShiftSyncCoordinator
    let sandboxVerifier: SandboxSnapshotVerifier

    let timeline = LockedEventLog<String>()

    private let tokenHandler = LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let revokeHandler = LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let shiftStatusHandler = LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let deviceBindHandler = LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)

    init(
        initialMonotonicMs: Int64 = 1_000_000,
        bootSessionId: String = "e2e-boot-session-1",
        isScreenReaderActive: Bool = false,
        initialTokens: OAuthTokens? = nil,
        initialCrashRecords: [CrashRecord] = [],
        deviceBindEndpointUrl: URL? = nil
    ) {
        let telemetry = RecordingTelemetrySink()
        self.telemetry = telemetry

        let config = E2EConfigFactory.makeConfig(
            timeclock: E2EConfigFactory.makeTimeclockConfig(deviceBindEndpointUrl: deviceBindEndpointUrl),
            onHostMetric: telemetry.makeMetricHandler()
        )
        self.config = config
        self.clock = FakeMonotonicClock(initialMonotonicMs: initialMonotonicMs, bootSessionId: bootSessionId)
        self.tokenStore = InMemoryTokenStore(initialTokens: initialTokens)
        self.shellTransport = ScriptedHTTPTransport()
        self.customerTransport = ScriptedHTTPTransport()
        self.webViewPresenter = FakeOAuthWebViewPresenter()
        self.airship = FakeAirshipBridge()

        let timelineRef = self.timeline
        self.runtimeHost = FakeCustomerRuntimeHost(onEvent: { event in
            timelineRef.append("runtime:\(event)")
        })

        let sandbox = FakeSandboxInspector(linkedTokenStore: tokenStore)
        self.sandbox = sandbox
        self.sanitizer = FakeOSSanitizer(
            isScreenReaderActive: isScreenReaderActive,
            onEvent: { event in
                timelineRef.append("sanitizer:\(event)")
            },
            onClearClipboard: {
                sandbox.setClipboardHasContent(false)
            }
        )
        self.crashStore = InMemoryCrashRecordStore(initialRecords: initialCrashRecords)

        self.revocationQueue = PendingRevocationQueue(tokenStore: tokenStore)
        self.authController = AssociateAuthController(
            config: config,
            tokenStore: tokenStore,
            transport: shellTransport,
            webViewPresenter: webViewPresenter,
            airship: airship,
            clock: clock,
            telemetry: telemetry
        )
        self.timeclockClient = TimeclockHTTPClient(
            config: config.timeclock,
            transport: shellTransport
        )
        self.networkEngine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: customerTransport,
            tokenProvider: authController,
            telemetry: telemetry
        )
        self.crashBreaker = CrashCircuitBreaker(
            config: config.customerSession,
            store: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        self.bootSweep = BootSweepCoordinator(
            config: config,
            tokenStore: tokenStore,
            sanitizer: sanitizer,
            transport: shellTransport
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: crashStore,
            clock: clock,
            telemetry: telemetry
        )
        self.lifecycle = lifecycle
        self.shiftSync = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airship,
            clock: clock,
            delegate: lifecycle,
            telemetry: telemetry
        )
        self.sandboxVerifier = SandboxSnapshotVerifier(
            inspector: sandbox,
            internalDomains: config.network.allowedInternalDomains
        )

        let tokenSlot = self.tokenHandler
        let revokeSlot = self.revokeHandler
        let shiftStatusSlot = self.shiftStatusHandler
        let deviceBindSlot = self.deviceBindHandler

        shellTransport.registerRoute(pathContains: "/as/token.oauth2", method: "POST") { request in
            guard let handler = tokenSlot.get() else {
                throw ScriptedHTTPTransport.ScriptedTransportError.unhandledRequest(
                    method: request.method,
                    url: request.url.absoluteString
                )
            }
            return try await handler(request)
        }
        shellTransport.registerRoute(pathContains: "/as/revoke_token.oauth2", method: "POST") { request in
            guard let handler = revokeSlot.get() else {
                throw ScriptedHTTPTransport.ScriptedTransportError.unhandledRequest(
                    method: request.method,
                    url: request.url.absoluteString
                )
            }
            return try await handler(request)
        }
        shellTransport.registerRoute(pathContains: "/api/v1/shift/status", method: "GET") { request in
            guard let handler = shiftStatusSlot.get() else {
                throw ScriptedHTTPTransport.ScriptedTransportError.unhandledRequest(
                    method: request.method,
                    url: request.url.absoluteString
                )
            }
            return try await handler(request)
        }
        shellTransport.registerRoute(pathContains: "/api/v1/device/bind", method: "POST") { request in
            guard let handler = deviceBindSlot.get() else {
                throw ScriptedHTTPTransport.ScriptedTransportError.unhandledRequest(
                    method: request.method,
                    url: request.url.absoluteString
                )
            }
            return try await handler(request)
        }
    }

    func setTokenHandler(
        delayMs: Int64 = 0,
        _ handler: @escaping ScriptedHTTPTransport.RequestHandler
    ) {
        if delayMs > 0 {
            let clockRef = self.clock
            tokenHandler.set { request in
                try await clockRef.sleep(milliseconds: delayMs)
                if Task.isCancelled {
                    throw CancellationError()
                }
                return try await handler(request)
            }
        } else {
            tokenHandler.set(handler)
        }
    }

    func setRevokeHandler(_ handler: @escaping ScriptedHTTPTransport.RequestHandler) {
        revokeHandler.set(handler)
    }

    func setShiftStatusHandler(_ handler: @escaping ScriptedHTTPTransport.RequestHandler) {
        shiftStatusHandler.set(handler)
    }

    func setDeviceBindHandler(_ handler: @escaping ScriptedHTTPTransport.RequestHandler) {
        deviceBindHandler.set(handler)
    }

    /// Configures PFed `/token`, `/as/revoke_token.oauth2`, and T&A `/shift/status` defaults.
    func scriptStandardAuthAndTimeclock(
        profile: AssociateProfile = E2EConfigFactory.makeAssociateProfile(),
        accessToken: String? = nil,
        refreshToken: String = "e2e-refresh-token-v1",
        shiftStatus: ShiftStatus = .clockedIn,
        expiresInSec: Int = 3600
    ) {
        let resolvedAccessToken = accessToken ?? E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId, storeId: profile.storeId)
        let idToken = E2EConfigFactory.makeAssociateIDToken(profile: profile)
        let tokenPayload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: resolvedAccessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            expiresInSec: expiresInSec
        )

        webViewPresenter.scriptSuccess(authorizationCode: "e2e-auth-code-\(profile.associateId)")

        setTokenHandler { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: tokenPayload)
        }
        setRevokeHandler { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: Data())
        }
        setShiftStatusHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"status":"\#(shiftStatus.rawValue)"}"#)
        }
        setDeviceBindHandler { request in
            ScriptedHTTPTransport.jsonResponse(for: request, statusCode: 200, jsonString: #"{"bound":true}"#)
        }
    }

    /// Helper to extract the current customer sessionId from `CustomerSessionState`.
    static func sessionId(from state: CustomerSessionState) -> String? {
        switch state {
        case .unmounted:
            return nil
        case .booting(let id), .ready(let id), .active(let id, _), .tearingDown(let id):
            return id
        }
    }
}
