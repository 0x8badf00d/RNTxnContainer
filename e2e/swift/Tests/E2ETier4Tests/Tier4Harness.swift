import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import E2ETestSupport
import KioskCore
import KioskAuth
import KioskTimeclock
import KioskNetworking
import KioskLifecycle
import KioskVerification

final class Tier4EventLog<Element: Sendable>: @unchecked Sendable {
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

    func clear() {
        lock.lock()
        storage.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

final class Tier4LockedValue<Value: Sendable>: @unchecked Sendable {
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

/// Cross-platform resident memory (RSS) reader in bytes for PRD §7.4 soak verification.
enum ProcessMemoryReader {
    static func trimFreedHeapPagesIfSupported() {
        #if os(Linux) && canImport(Glibc)
        // Return already-free()d heap pages across glibc per-thread arenas to the OS;
        // live or leaked allocations remain resident and measurable.
        if let sym = dlsym(nil, "malloc_trim") {
            typealias MallocTrimFn = @convention(c) (size_t) -> Int32
            let mallocTrim = unsafeBitCast(sym, to: MallocTrimFn.self)
            _ = mallocTrim(0)
        }
        #endif
    }

    static func currentResidentBytes() -> UInt64 {
        #if os(Linux)
        trimFreedHeapPagesIfSupported()
        let fd = open("/proc/self/statm", O_RDONLY)
        guard fd >= 0 else { return 0 }
        defer { _ = close(fd) }

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 128) { buffer in
            guard let baseAddress = buffer.baseAddress else { return 0 }
            let bytesRead = read(fd, baseAddress, buffer.count)
            guard bytesRead > 0 else { return 0 }

            // /proc/self/statm format: "<size> <resident> <shared> <text> <lib> <data> <dt>\n"
            // Parse the 2nd whitespace-delimited integer (resident pages) with zero heap/Foundation allocations.
            var index = 0
            while index < bytesRead && (buffer[index] == 0x20 || buffer[index] == 0x09) {
                index += 1
            }
            while index < bytesRead && buffer[index] >= 0x30 && buffer[index] <= 0x39 {
                index += 1
            }
            while index < bytesRead && (buffer[index] == 0x20 || buffer[index] == 0x09) {
                index += 1
            }
            var residentPages: UInt64 = 0
            var parsedDigits = false
            while index < bytesRead && buffer[index] >= 0x30 && buffer[index] <= 0x39 {
                parsedDigits = true
                residentPages = residentPages &* 10 &+ UInt64(buffer[index] - 0x30)
                index += 1
            }
            guard parsedDigits else { return 0 }
            let pageSize = UInt64(max(1, sysconf(Int32(_SC_PAGESIZE))))
            return residentPages * pageSize
        }
        #elseif canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
        #else
        return 0
        #endif
    }
}

/// Full end-to-end POS kiosk rig wiring all 6 public Swift products with E2ETestSupport doubles.
final class Tier4KioskRig: @unchecked Sendable {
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

    let timeline = Tier4EventLog<String>()

    private let tokenHandler = Tier4LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let revokeHandler = Tier4LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let shiftStatusHandler = Tier4LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)
    private let deviceBindHandler = Tier4LockedValue<ScriptedHTTPTransport.RequestHandler?>(nil)

    init(
        initialMonotonicMs: Int64 = 1_000_000,
        bootSessionId: String = "e2e-t4-boot-1",
        isScreenReaderActive: Bool = false,
        sharedTokenStore: InMemoryTokenStore? = nil,
        sharedCrashStore: InMemoryCrashRecordStore? = nil,
        sharedClock: FakeMonotonicClock? = nil
    ) {
        let telemetry = RecordingTelemetrySink()
        self.telemetry = telemetry

        let config = E2EConfigFactory.makeConfig(
            onHostMetric: telemetry.makeMetricHandler()
        )
        self.config = config
        self.clock = sharedClock ?? FakeMonotonicClock(initialMonotonicMs: initialMonotonicMs, bootSessionId: bootSessionId)
        self.tokenStore = sharedTokenStore ?? InMemoryTokenStore()
        self.shellTransport = ScriptedHTTPTransport()
        self.customerTransport = ScriptedHTTPTransport()
        self.webViewPresenter = FakeOAuthWebViewPresenter()
        self.airship = FakeAirshipBridge()

        let timelineRef = self.timeline
        self.runtimeHost = FakeCustomerRuntimeHost(onEvent: { event in
            timelineRef.append("runtime:\(event)")
        })

        let sandbox = FakeSandboxInspector(linkedTokenStore: self.tokenStore)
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
        self.crashStore = sharedCrashStore ?? InMemoryCrashRecordStore()

        self.revocationQueue = PendingRevocationQueue(tokenStore: self.tokenStore)
        self.authController = AssociateAuthController(
            config: config,
            tokenStore: self.tokenStore,
            transport: shellTransport,
            webViewPresenter: webViewPresenter,
            airship: airship,
            clock: self.clock,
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
            store: self.crashStore,
            clock: self.clock,
            telemetry: telemetry
        )
        self.bootSweep = BootSweepCoordinator(
            config: config,
            tokenStore: self.tokenStore,
            sanitizer: sanitizer,
            transport: shellTransport
        )
        let lifecycle = KioskLifecycleController(
            config: config,
            authController: authController,
            networkController: networkEngine,
            runtimeHost: runtimeHost,
            sanitizer: sanitizer,
            crashStore: self.crashStore,
            clock: self.clock,
            telemetry: telemetry
        )
        self.lifecycle = lifecycle
        self.shiftSync = ShiftSyncCoordinator(
            config: config.timeclock,
            client: timeclockClient,
            tokenProvider: authController,
            airship: airship,
            clock: self.clock,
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

    /// Clears per-cycle test-double recording buffers so 1,000-cycle soak tests measure real system RSS, not harness logs.
    func clearHarnessRecordingBuffers() {
        customerTransport.clearRecordedRequests(keepingCapacity: true)
        shellTransport.clearRecordedRequests(keepingCapacity: true)
        runtimeHost.clearRecordedHistory(keepingCapacity: true)
        sanitizer.clearRecordedEvents(keepingCapacity: true)
        clock.clearSleepHistory(keepingCapacity: true)
        timeline.clear()
        telemetry.clearRecordedEvents(keepingCapacity: true)
        ProcessMemoryReader.trimFreedHeapPagesIfSupported()
    }

    func scriptAssociateLogin(
        profile: AssociateProfile = E2EConfigFactory.makeAssociateProfile(),
        accessToken: String? = nil,
        refreshToken: String = "e2e-t4-refresh-v1",
        shiftStatus: ShiftStatus = .clockedIn,
        expiresInSec: Int = 3600
    ) {
        let resolvedAT = accessToken ?? E2EConfigFactory.makeAccessTokenJWT(subject: profile.associateId, storeId: profile.storeId)
        let idToken = E2EConfigFactory.makeAssociateIDToken(profile: profile)
        let payload = E2EConfigFactory.makeTokenEndpointPayloadData(
            accessToken: resolvedAT,
            refreshToken: refreshToken,
            idToken: idToken,
            expiresInSec: expiresInSec
        )

        webViewPresenter.scriptSuccess(authorizationCode: "code-\(profile.associateId)")
        setTokenHandler { request in
            ScriptedHTTPTransport.response(for: request, statusCode: 200, body: payload)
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

    static func sessionId(from state: CustomerSessionState) -> String? {
        switch state {
        case .unmounted:
            return nil
        case .booting(let id), .ready(let id), .active(let id, _), .tearingDown(let id):
            return id
        }
    }
}
