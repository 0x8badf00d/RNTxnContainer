import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Immutable point-in-time snapshot of kiosk lifecycle state for zero-deadlock synchronous reads
/// (e.g., React Native synchronous TurboModules).
public struct KioskLifecycleSnapshot: Sendable, Equatable {
    public let associateState: AssociateSessionState
    public let customerState: CustomerSessionState
    public let isHoldActive: Bool
    public let activeProfile: AssociateProfile?
    public let activeCustomerSessionId: String?

    public init(
        associateState: AssociateSessionState,
        customerState: CustomerSessionState,
        isHoldActive: Bool,
        activeProfile: AssociateProfile?,
        activeCustomerSessionId: String?
    ) {
        self.associateState = associateState
        self.customerState = customerState
        self.isHoldActive = isHoldActive
        self.activeProfile = activeProfile
        self.activeCustomerSessionId = activeCustomerSessionId
    }
}

/// Core two-tier kiosk lifecycle orchestrator (PRD §§2, 4, 5).
///
/// Manages:
/// - Tier 1 Associate session (`loggedOut -> authenticating -> active -> draining -> loggingOut -> loggedOut` / `laneClosed`).
/// - Tier 2 Customer session (`unmounted -> booting -> ready -> active -> tearingDown -> unmounted`).
/// - Pre-booted `READY` surface with paused idle timer and 0 ms `READY -> ACTIVE` activation.
/// - Monotonic idle kill switch (`hardIdleTimeoutMs`, 2.5× multiplier when VoiceOver / screen reader is active).
/// - Graceful mid-checkout drain (`CLOCKED_OUT` during `ACTIVE`, bounded by `maxDrainDurationMs`, stamping `DRAINING`).
/// - Non-extendable 90 s EMV teardown hold deferral (`TeardownHoldController`).
/// - Deterministic non-blocking teardown sequence with synchronous snapshot-safe `teardownListeners`.
/// - Reboot-safe 3-in-30 s Crash Circuit Breaker (`CrashCircuitBreaker`) and `LANE_CLOSED` associate recovery.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public actor KioskLifecycleController: LifecycleShiftDelegate {
    private enum DeferredLogoutKind: Sendable, Equatable {
        case manualLogout
        case shiftClockedOut
        case drainExpired
        case offlineFailClosed
        case unrecoverableAuthFailure

        var reasonString: String {
            switch self {
            case .manualLogout: return "manual_logout"
            case .shiftClockedOut: return "shift_clocked_out"
            case .drainExpired: return "drain_expired"
            case .offlineFailClosed: return "offline_fail_closed"
            case .unrecoverableAuthFailure: return "invalid_grant"
            }
        }
    }

    private struct ListenerEntry: Sendable {
        let id: UUID
        let handler: @Sendable () -> Void
    }

    private let config: KioskHostConfig
    private let authController: any AssociateAuthControlling
    private let networkController: (any CustomerSessionNetworkController)?
    private let runtimeHost: any CustomerRuntimeHost
    private let sanitizer: any OSSanitizer
    private let crashBreaker: CrashCircuitBreaker
    private let holdController: TeardownHoldController
    private let clock: any MonotonicClock
    private let telemetry: any KioskTelemetrySink

    private let snapshotBox: LockedBox<KioskLifecycleSnapshot>
    private let teardownListeners = LockedBox<[ListenerEntry]>([])

    public private(set) var associateState: AssociateSessionState = .loggedOut
    public private(set) var customerState: CustomerSessionState = .unmounted

    private var lastKnownProfile: AssociateProfile?
    private var associateSessionGeneration: UInt64 = 0
    private var customerSessionGeneration: UInt64 = 0
    private var idleTimerGeneration: UInt64 = 0

    private var idleTimerTask: Task<Void, Never>?
    private var drainTimerTask: Task<Void, Never>?
    private var inFlightTeardown: (sessionId: String, task: Task<Void, Never>)?
    private var screenReaderObserver: (any KioskCancellable)?
    private var isHoldWatchdogWired: Bool = false

    private var pendingDeferredLogout: DeferredLogoutKind?
    private var pendingIdleTimeoutSessionId: String?

    public init(
        config: KioskHostConfig,
        authController: any AssociateAuthControlling,
        networkController: (any CustomerSessionNetworkController)? = nil,
        runtimeHost: any CustomerRuntimeHost,
        sanitizer: any OSSanitizer,
        crashStore: any CrashRecordStore,
        clock: any MonotonicClock,
        telemetry: (any KioskTelemetrySink)? = nil
    ) {
        let resolvedTelemetry: any KioskTelemetrySink = telemetry
            ?? (config.onHostMetric != nil ? KioskMetricDispatcher(config: config) : NoOpTelemetrySink())

        self.config = config
        self.authController = authController
        self.networkController = networkController
        self.runtimeHost = runtimeHost
        self.sanitizer = sanitizer
        self.clock = clock
        self.telemetry = resolvedTelemetry
        self.crashBreaker = CrashCircuitBreaker(
            config: config.customerSession,
            store: crashStore,
            clock: clock,
            telemetry: resolvedTelemetry
        )
        self.holdController = TeardownHoldController(
            maxHoldDurationMs: config.customerSession.maxHoldDurationMs,
            clock: clock,
            telemetry: resolvedTelemetry
        )
        self.snapshotBox = LockedBox(
            KioskLifecycleSnapshot(
                associateState: .loggedOut,
                customerState: .unmounted,
                isHoldActive: false,
                activeProfile: nil,
                activeCustomerSessionId: nil
            )
        )
    }

    deinit {
        idleTimerTask?.cancel()
        drainTimerTask?.cancel()
        holdController.cancel()
        screenReaderObserver?.cancel()
    }

    /// Synchronous, non-blocking snapshot of current lifecycle state (safe for TurboModule reads).
    public nonisolated var currentSnapshot: KioskLifecycleSnapshot {
        snapshotBox.read()
    }

    // MARK: - Associate Login & Logout

    /// Executes interactive associate login, drains any offline pending revocation token, and pre-boots
    /// the first customer session into `READY` (with the idle timer paused).
    public func startAssociateLogin() async throws {
        if case .laneClosed(let reason) = associateState {
            throw KioskLifecycleError.laneClosed(reason: reason)
        }

        ensureHoldWatchdogWired()
        associateSessionGeneration &+= 1
        let expectedGeneration = associateSessionGeneration

        associateState = .authenticating
        syncSnapshot()

        let profile: AssociateProfile
        do {
            profile = try await authController.beginInteractiveLogin()
        } catch {
            if associateSessionGeneration == expectedGeneration {
                associateState = .loggedOut
                syncSnapshot()
            }
            throw error
        }

        guard associateSessionGeneration == expectedGeneration else {
            return
        }

        // Flush any queued offline revocation token now that connectivity is available.
        await authController.drainPendingRevocationIfOnline()
        guard associateSessionGeneration == expectedGeneration else {
            return
        }

        lastKnownProfile = profile
        associateState = .active(profile)
        networkController?.updateAssociateStateHeader(.active)
        syncSnapshot()

        await installScreenReaderObserverIfNeeded()
        guard associateSessionGeneration == expectedGeneration else {
            return
        }

        try await prebootNextCustomerSession(expectedAssociateGeneration: expectedGeneration)
    }

    /// Initiates manual associate logout (respecting any active EMV teardown hold).
    public func requestAssociateLogout() async {
        switch associateState {
        case .active, .draining:
            break
        case .laneClosed:
            await revokeAssociateWhileLaneClosed(kind: .manualLogout)
            return
        default:
            return
        }

        if holdController.isHeld {
            pendingDeferredLogout = .manualLogout
            return
        }

        await performAssociateLogout(reason: DeferredLogoutKind.manualLogout.reasonString)
    }

    // MARK: - Customer Session Activity & End

    /// Records user touch, key, scanner, or VoiceOver activity.
    ///
    /// - In `READY`: flips immediately (0 ms) to `ACTIVE` and starts the monotonic idle kill switch.
    /// - In `ACTIVE`: resets the monotonic idle timer to the full effective timeout (2.5× when VoiceOver is on).
    public func notifyActivity() async {
        switch customerState {
        case .ready(let sessionId):
            let startedMs = clock.nowMonotonicMs
            customerState = .active(sessionId: sessionId, startedMonotonicMs: startedMs)
            syncSnapshot()
            telemetry.emit(
                metric: .sessionActivated,
                attributes: [
                    "session_id": .string(sessionId),
                ]
            )
            await scheduleIdleTimer(forSessionId: sessionId, expectedCustomerGeneration: customerSessionGeneration)

        case .active(let sessionId, _):
            await scheduleIdleTimer(forSessionId: sessionId, expectedCustomerGeneration: customerSessionGeneration)

        case .unmounted, .booting, .tearingDown:
            return
        }
    }

    /// Ends the current customer session, runs deterministic non-blocking teardown, and either
    /// pre-boots the next `READY` session or immediately logs the associate out if `.draining`.
    ///
    /// When `expectedSessionId` is non-nil and does not match the active customer session, the call
    /// is silently fenced (prevents retiring `RCTHost` instances from mutating the next customer's session).
    public func endSession(_ reason: SessionEndReason, expectedSessionId: String? = nil) async {
        guard let currentSessionId = customerState.sessionId else {
            return
        }
        if let expectedSessionId, expectedSessionId != currentSessionId {
            return
        }
        if case .tearingDown = customerState {
            return
        }

        let recoveryStartNs = DispatchTime.now().uptimeNanoseconds
        let expectedAssociateGen = associateSessionGeneration

        telemetry.emit(
            metric: .sessionEnded,
            attributes: [
                "reason": .string(reason.rawValue),
            ]
        )

        await teardownCurrentCustomerSession(reason: reason.rawValue, isCrash: false)
        guard associateSessionGeneration == expectedAssociateGen else {
            return
        }

        await finishPostCustomerTeardown(
            recoveryStartNs: recoveryStartNs,
            expectedAssociateGeneration: expectedAssociateGen
        )
    }

    // MARK: - Peripheral Safety Hooks

    /// Activates or releases the non-extendable 90 s EMV teardown hold.
    public func setHoldTeardown(_ active: Bool) async {
        ensureHoldWatchdogWired()
        holdController.setHold(active)
        syncSnapshot()

        if !active {
            await flushDeferredActionsAfterHoldRelease()
        }
    }

    /// Registers a synchronous teardown listener invoked before `teardownNonBlocking` on every customer reset.
    @discardableResult
    public func addTeardownListener(
        _ listener: @escaping @Sendable () -> Void
    ) -> any KioskCancellable {
        let id = UUID()
        teardownListeners.withLock { entries in
            entries.append(ListenerEntry(id: id, handler: listener))
        }
        let box = self.teardownListeners
        return AnyKioskCancellable {
            box.withLock { entries in
                entries.removeAll { $0.id == id }
            }
        }
    }

    // MARK: - Crash Interception & Lane Closed Recovery

    /// Reports a fatal JS or native runtime crash for the current customer session.
    ///
    /// Tears down the crashed runtime, records a strike in the reboot-safe `CrashCircuitBreaker`,
    /// and either trips `LANE_CLOSED` (`>= 3` strikes in `30 s`) or recovers into the next `READY` session.
    public func reportRuntimeCrash(reason: String) async {
        let expectedAssociateGen = associateSessionGeneration

        if case .booting = customerState {
            customerSessionGeneration &+= 1
            customerState = .unmounted
            networkController?.updateActiveCustomerSessionId(nil)
            syncSnapshot()
            await sanitizer.clearClipboard()
            await sanitizer.stopSpeechSynthesis()
        } else if customerState.sessionId != nil {
            await teardownCurrentCustomerSession(reason: "crash:\(reason)", isCrash: true)
        } else {
            await sanitizer.clearClipboard()
            await sanitizer.stopSpeechSynthesis()
        }

        let tripped = crashBreaker.recordCrash(reason: reason)
        if tripped {
            let deferredLogout = pendingDeferredLogout
            let wasDraining: Bool
            if case .draining = associateState {
                wasDraining = true
            } else {
                wasDraining = false
            }

            associateSessionGeneration &+= 1
            customerSessionGeneration &+= 1
            cancelAllTimersAndClearDeferred()
            if deferredLogout != nil || wasDraining {
                // Clear synchronously before any `await` so `recoverFromLaneClosed()` can never
                // resurrect a clocked-out, offline-fail-closed, or logged-out associate.
                lastKnownProfile = nil
            }
            associateState = .laneClosed(reason: reason)
            customerState = .unmounted
            networkController?.updateActiveCustomerSessionId(nil)
            syncSnapshot()
            await runtimeHost.showLaneClosedScreen(reason: reason)

            if let deferredLogout {
                if deferredLogout == .offlineFailClosed {
                    telemetry.emit(metric: .timeclockOfflineLogout, attributes: [:])
                }
                await authController.logoutAndRevoke(reason: deferredLogout.reasonString)
            } else if wasDraining {
                await authController.logoutAndRevoke(reason: "shift_clocked_out_after_crash")
            }
            return
        }

        guard associateSessionGeneration == expectedAssociateGen else {
            return
        }

        if let deferred = pendingDeferredLogout {
            pendingDeferredLogout = nil
            pendingIdleTimeoutSessionId = nil
            await executeDeferredLogout(deferred)
        } else if case .draining = associateState {
            await performAssociateLogout(reason: "shift_clocked_out_after_crash")
        } else if case .active = associateState {
            _ = try? await prebootNextCustomerSession(expectedAssociateGeneration: expectedAssociateGen)
        }
    }

    /// Resets the Crash Circuit Breaker manually (associate recovery from `LANE_CLOSED`)
    /// and restores either the active associate's fresh `READY` session or the login screen.
    public func recoverFromLaneClosed() async {
        crashBreaker.resetManually()

        if let profile = lastKnownProfile {
            associateSessionGeneration &+= 1
            let expectedGen = associateSessionGeneration
            associateState = .active(profile)
            customerState = .unmounted
            networkController?.updateAssociateStateHeader(.active)
            syncSnapshot()

            await installScreenReaderObserverIfNeeded()
            guard associateSessionGeneration == expectedGen else {
                return
            }
            _ = try? await prebootNextCustomerSession(expectedAssociateGeneration: expectedGen)
        } else {
            associateSessionGeneration &+= 1
            customerSessionGeneration &+= 1
            associateState = .loggedOut
            customerState = .unmounted
            networkController?.updateActiveCustomerSessionId(nil)
            networkController?.updateAssociateStateHeader(.active)
            syncSnapshot()
            await runtimeHost.showLoginScreen(errorMessage: nil)
        }
    }

    // MARK: - LifecycleShiftDelegate

    public func handleShiftClockedOut() async {
        switch associateState {
        case .draining:
            // Strictly idempotent: preserve original drainDeadlineMonotonicMs.
            return

        case .active(let profile):
            if case .active = customerState {
                let deadline = clock.nowMonotonicMs + config.timeclock.maxDrainDurationMs
                associateState = .draining(profile, drainDeadlineMonotonicMs: deadline)
                syncSnapshot()
                networkController?.updateAssociateStateHeader(.draining)
                telemetry.emit(
                    metric: .timeclockDrainStarted,
                    attributes: [
                        "max_drain_duration_ms": .int64(config.timeclock.maxDrainDurationMs),
                    ]
                )
                scheduleDrainTimer(expectedAssociateGeneration: associateSessionGeneration)
            } else {
                if holdController.isHeld {
                    pendingDeferredLogout = .shiftClockedOut
                } else {
                    await performAssociateLogout(reason: DeferredLogoutKind.shiftClockedOut.reasonString)
                }
            }

        case .laneClosed:
            await revokeAssociateWhileLaneClosed(kind: .shiftClockedOut)
            return

        default:
            return
        }
    }

    public func handleOfflineFailClosed() async {
        switch associateState {
        case .active, .draining:
            break
        case .laneClosed:
            await revokeAssociateWhileLaneClosed(kind: .offlineFailClosed)
            return
        default:
            return
        }

        if holdController.isHeld {
            pendingDeferredLogout = .offlineFailClosed
            return
        }

        telemetry.emit(metric: .timeclockOfflineLogout, attributes: [:])
        await performAssociateLogout(reason: DeferredLogoutKind.offlineFailClosed.reasonString)
    }

    public func handleUnrecoverableAuthFailure() async {
        switch associateState {
        case .active, .draining:
            break
        case .laneClosed:
            await revokeAssociateWhileLaneClosed(kind: .unrecoverableAuthFailure)
            return
        default:
            return
        }

        if holdController.isHeld {
            pendingDeferredLogout = .unrecoverableAuthFailure
            return
        }

        await performAssociateLogout(reason: DeferredLogoutKind.unrecoverableAuthFailure.reasonString)
    }

    private func revokeAssociateWhileLaneClosed(kind: DeferredLogoutKind) async {
        guard lastKnownProfile != nil else {
            return
        }
        lastKnownProfile = nil
        if kind == .offlineFailClosed {
            telemetry.emit(metric: .timeclockOfflineLogout, attributes: [:])
        }
        await authController.logoutAndRevoke(reason: kind.reasonString)
    }

    // MARK: - Private Timers & Watchdog Handling

    private func ensureHoldWatchdogWired() {
        guard !isHoldWatchdogWired else { return }
        isHoldWatchdogWired = true
        holdController.setOnWatchdogExpired { [weak self] in
            guard let self else { return }
            Task {
                await self.handleHoldWatchdogExpired()
            }
        }
    }

    private func installScreenReaderObserverIfNeeded() async {
        guard screenReaderObserver == nil else { return }
        screenReaderObserver = await sanitizer.observeScreenReaderChanges { _ in
            // Screen reader state is read dynamically via `sanitizer.isScreenReaderActive` on every
            // session activation and activity reset so changes apply immediately.
        }
    }

    private func scheduleIdleTimer(
        forSessionId sessionId: String,
        expectedCustomerGeneration: UInt64
    ) async {
        idleTimerGeneration &+= 1
        let expectedIdleTimerGen = idleTimerGeneration
        idleTimerTask?.cancel()
        idleTimerTask = nil

        let isScreenReaderActive = await sanitizer.isScreenReaderActive
        guard idleTimerGeneration == expectedIdleTimerGen,
              customerSessionGeneration == expectedCustomerGeneration,
              case .active(let currentId, _) = customerState,
              currentId == sessionId
        else {
            return
        }

        idleTimerTask?.cancel()
        let timeoutMs = config.customerSession.effectiveIdleTimeoutMs(
            isScreenReaderActive: isScreenReaderActive
        )
        let clock = self.clock
        idleTimerTask = Task<Void, Never> { [weak self] in
            do {
                try await clock.sleep(milliseconds: timeoutMs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleIdleTimerFired(
                sessionId: sessionId,
                expectedCustomerGeneration: expectedCustomerGeneration,
                expectedIdleTimerGeneration: expectedIdleTimerGen
            )
        }
    }

    private func handleIdleTimerFired(
        sessionId: String,
        expectedCustomerGeneration: UInt64,
        expectedIdleTimerGeneration: UInt64
    ) async {
        guard idleTimerGeneration == expectedIdleTimerGeneration,
              customerSessionGeneration == expectedCustomerGeneration,
              case .active(let currentId, _) = customerState,
              currentId == sessionId
        else {
            return
        }

        if holdController.isHeld {
            pendingIdleTimeoutSessionId = sessionId
            return
        }

        let recoveryStartNs = DispatchTime.now().uptimeNanoseconds
        let expectedAssociateGen = associateSessionGeneration

        telemetry.emit(
            metric: .sessionIdleTimeout,
            attributes: [
                "session_id": .string(sessionId),
            ]
        )

        await teardownCurrentCustomerSession(reason: "idle_timeout", isCrash: false)
        guard associateSessionGeneration == expectedAssociateGen else {
            return
        }

        await finishPostCustomerTeardown(
            recoveryStartNs: recoveryStartNs,
            expectedAssociateGeneration: expectedAssociateGen
        )
    }

    private func scheduleDrainTimer(expectedAssociateGeneration: UInt64) {
        drainTimerTask?.cancel()
        let drainDurationMs = config.timeclock.maxDrainDurationMs
        let clock = self.clock

        drainTimerTask = Task<Void, Never> { [weak self] in
            do {
                try await clock.sleep(milliseconds: drainDurationMs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleDrainTimerExpired(expectedAssociateGeneration: expectedAssociateGeneration)
        }
    }

    private func handleDrainTimerExpired(expectedAssociateGeneration: UInt64) async {
        guard associateSessionGeneration == expectedAssociateGeneration,
              case .draining = associateState
        else {
            return
        }

        telemetry.emit(
            metric: .timeclockDrainExpired,
            attributes: [
                "max_drain_duration_ms": .int64(config.timeclock.maxDrainDurationMs),
            ]
        )

        if holdController.isHeld {
            pendingDeferredLogout = .drainExpired
            return
        }

        await performAssociateLogout(reason: DeferredLogoutKind.drainExpired.reasonString)
    }

    private func handleHoldWatchdogExpired() async {
        syncSnapshot()

        if let deferred = pendingDeferredLogout {
            pendingDeferredLogout = nil
            pendingIdleTimeoutSessionId = nil
            await executeDeferredLogout(deferred)
            return
        }

        if case .active = customerState {
            pendingIdleTimeoutSessionId = nil
            let recoveryStartNs = DispatchTime.now().uptimeNanoseconds
            let expectedAssociateGen = associateSessionGeneration

            await teardownCurrentCustomerSession(reason: "hold_watchdog_expired", isCrash: false)
            guard associateSessionGeneration == expectedAssociateGen else {
                return
            }
            await finishPostCustomerTeardown(
                recoveryStartNs: recoveryStartNs,
                expectedAssociateGeneration: expectedAssociateGen
            )
        }
    }

    private func flushDeferredActionsAfterHoldRelease() async {
        if let deferred = pendingDeferredLogout {
            pendingDeferredLogout = nil
            pendingIdleTimeoutSessionId = nil
            await executeDeferredLogout(deferred)
            return
        }

        if let pendingSessionId = pendingIdleTimeoutSessionId {
            pendingIdleTimeoutSessionId = nil
            if case .active(let currentId, _) = customerState, currentId == pendingSessionId {
                let recoveryStartNs = DispatchTime.now().uptimeNanoseconds
                let expectedAssociateGen = associateSessionGeneration

                telemetry.emit(
                    metric: .sessionIdleTimeout,
                    attributes: [
                        "session_id": .string(pendingSessionId),
                    ]
                )

                await teardownCurrentCustomerSession(reason: "idle_timeout_after_hold", isCrash: false)
                guard associateSessionGeneration == expectedAssociateGen else {
                    return
                }
                await finishPostCustomerTeardown(
                    recoveryStartNs: recoveryStartNs,
                    expectedAssociateGeneration: expectedAssociateGen
                )
            }
        }
    }

    private func executeDeferredLogout(_ kind: DeferredLogoutKind) async {
        if kind == .offlineFailClosed {
            telemetry.emit(metric: .timeclockOfflineLogout, attributes: [:])
        }
        await performAssociateLogout(reason: kind.reasonString)
    }

    // MARK: - Deterministic Teardown & Pre-Boot

    private func teardownCurrentCustomerSession(reason: String, isCrash: Bool) async {
        if let existing = inFlightTeardown {
            await existing.task.value
            return
        }

        guard let sessionId = customerState.sessionId else {
            return
        }
        if case .tearingDown = customerState {
            return
        }

        let activeStartedMs: Int64?
        if case .active(_, let startedMs) = customerState {
            activeStartedMs = startedMs
        } else {
            activeStartedMs = nil
        }

        idleTimerGeneration &+= 1
        idleTimerTask?.cancel()
        idleTimerTask = nil
        pendingIdleTimeoutSessionId = nil
        holdController.cancel()
        customerSessionGeneration &+= 1
        let expectedCustomerGen = customerSessionGeneration

        customerState = .tearingDown(sessionId: sessionId)
        syncSnapshot()

        let task = Task<Void, Never> {
            await self.runCustomerTeardownSteps(
                sessionId: sessionId,
                reason: reason,
                isCrash: isCrash,
                activeStartedMs: activeStartedMs,
                expectedCustomerGeneration: expectedCustomerGen
            )
        }
        inFlightTeardown = (sessionId: sessionId, task: task)

        await task.value
    }

    private func runCustomerTeardownSteps(
        sessionId: String,
        reason: String,
        isCrash: Bool,
        activeStartedMs: Int64?,
        expectedCustomerGeneration: UInt64
    ) async {
        // 1. Mask customer view immediately before any teardown work.
        await runtimeHost.maskCustomerView()

        // 2. Dismiss keyboard and sanitize input state.
        await sanitizer.dismissKeyboardAndSanitize()

        // 3. Synchronously fire snapshot-safe teardown listeners (instance + KioskHost.shared)
        //    BEFORE tearing down the runtime so EMV/scanner/logging SDKs flush cleanly.
        invokeInstanceTeardownListenersSnapshot()
        KioskHost.shared.invokeTeardownListenersSnapshot()

        // 4. Cancel all in-flight and queued customer HTTP requests tagged with the retiring sessionId.
        networkController?.cancelAllCustomerRequests(forSessionId: sessionId)
        networkController?.updateActiveCustomerSessionId(nil)

        // 5. Clear clipboard and stop TTS/VoiceOver synthesis.
        await sanitizer.clearClipboard()
        await sanitizer.stopSpeechSynthesis()

        // 6. Non-blocking runtime teardown (stop Fabric surface on main thread, retire RCTHost async).
        await runtimeHost.teardownNonBlocking(sessionId: sessionId, reason: reason)

        if customerSessionGeneration == expectedCustomerGeneration,
           case .tearingDown(let tearingDownId) = customerState,
           tearingDownId == sessionId
        {
            customerState = .unmounted
            syncSnapshot()
        }

        if inFlightTeardown?.sessionId == sessionId {
            inFlightTeardown = nil
        }

        // 7. Auto-clear crash strikes if this non-crash session stayed healthy for >= healthyResetDurationMs.
        if !isCrash, let startedMs = activeStartedMs {
            let elapsedMs = clock.nowMonotonicMs - startedMs
            if elapsedMs >= config.customerSession.healthyResetDurationMs {
                crashBreaker.markHealthySessionCompleted()
            }
        }
    }

    private func finishPostCustomerTeardown(
        recoveryStartNs: UInt64,
        expectedAssociateGeneration: UInt64
    ) async {
        guard associateSessionGeneration == expectedAssociateGeneration else {
            return
        }

        if let deferred = pendingDeferredLogout {
            pendingDeferredLogout = nil
            pendingIdleTimeoutSessionId = nil
            await executeDeferredLogout(deferred)
            return
        }

        switch associateState {
        case .draining:
            // Never pre-boot a new customer runtime once associate is draining.
            await performAssociateLogout(reason: "shift_clocked_out_drain_complete")

        case .active:
            do {
                let didPreboot = try await prebootNextCustomerSession(
                    expectedAssociateGeneration: expectedAssociateGeneration
                )
                guard didPreboot,
                      associateSessionGeneration == expectedAssociateGeneration,
                      case .active = associateState
                else {
                    return
                }
                let recoveryEndNs = DispatchTime.now().uptimeNanoseconds
                let elapsedMs = Double(recoveryEndNs >= recoveryStartNs ? (recoveryEndNs - recoveryStartNs) : 0) / 1_000_000.0
                telemetry.emit(
                    metric: .sessionRecoveryMs,
                    attributes: [
                        "duration_ms": .double(elapsedMs),
                    ]
                )
            } catch {
                await reportRuntimeCrash(reason: "preboot_failed:\(error.localizedDescription)")
            }

        default:
            return
        }
    }

    @discardableResult
    private func prebootNextCustomerSession(expectedAssociateGeneration: UInt64) async throws -> Bool {
        guard associateSessionGeneration == expectedAssociateGeneration,
              case .active = associateState,
              case .unmounted = customerState
        else {
            return false
        }

        let nextSessionId = UUID().uuidString
        customerSessionGeneration &+= 1
        let expectedCustomerGen = customerSessionGeneration

        customerState = .booting(sessionId: nextSessionId)
        networkController?.updateActiveCustomerSessionId(nextSessionId)
        syncSnapshot()

        do {
            try await runtimeHost.preboot(sessionId: nextSessionId)
        } catch {
            if customerSessionGeneration == expectedCustomerGen,
               case .booting(let bootingId) = customerState,
               bootingId == nextSessionId
            {
                customerState = .unmounted
                networkController?.updateActiveCustomerSessionId(nil)
                syncSnapshot()
            }
            throw error
        }

        guard associateSessionGeneration == expectedAssociateGeneration,
              customerSessionGeneration == expectedCustomerGen,
              case .active = associateState
        else {
            await runtimeHost.teardownNonBlocking(sessionId: nextSessionId, reason: "preboot_superseded")
            return false
        }

        await runtimeHost.mountReadySurface(sessionId: nextSessionId)

        guard associateSessionGeneration == expectedAssociateGeneration,
              customerSessionGeneration == expectedCustomerGen,
              case .active = associateState
        else {
            await runtimeHost.teardownNonBlocking(sessionId: nextSessionId, reason: "preboot_superseded")
            return false
        }

        customerState = .ready(sessionId: nextSessionId)
        syncSnapshot()
        return true
    }

    private func performAssociateLogout(reason: String) async {
        associateSessionGeneration &+= 1
        let expectedAssociateGen = associateSessionGeneration
        cancelAllTimersAndClearDeferred()

        lastKnownProfile = nil
        associateState = .loggingOut
        syncSnapshot()

        if case .booting = customerState {
            customerSessionGeneration &+= 1
            customerState = .unmounted
            networkController?.updateActiveCustomerSessionId(nil)
            syncSnapshot()
            await sanitizer.clearClipboard()
            await sanitizer.stopSpeechSynthesis()
        } else if customerState.sessionId != nil {
            await teardownCurrentCustomerSession(reason: "associate_logout:\(reason)", isCrash: false)
        } else {
            await sanitizer.clearClipboard()
            await sanitizer.stopSpeechSynthesis()
        }

        // Always revoke associate tokens even if a 3rd-strike crash tripped `.laneClosed`
        // while customer teardown was in flight (fail-closed token revocation).
        await authController.logoutAndRevoke(reason: reason)

        guard associateSessionGeneration == expectedAssociateGen else {
            return
        }

        associateState = .loggedOut
        customerState = .unmounted
        networkController?.updateActiveCustomerSessionId(nil)
        networkController?.updateAssociateStateHeader(.active)
        syncSnapshot()

        telemetry.emit(
            metric: .associateLogout,
            attributes: [
                "reason": .string(reason),
            ]
        )

        await runtimeHost.showLoginScreen(errorMessage: nil)
    }

    private func cancelAllTimersAndClearDeferred() {
        idleTimerGeneration &+= 1
        idleTimerTask?.cancel()
        idleTimerTask = nil
        drainTimerTask?.cancel()
        drainTimerTask = nil
        holdController.cancel()
        screenReaderObserver?.cancel()
        screenReaderObserver = nil
        pendingDeferredLogout = nil
        pendingIdleTimeoutSessionId = nil
    }

    private func invokeInstanceTeardownListenersSnapshot() {
        let snapshot: [@Sendable () -> Void] = teardownListeners.read { entries in
            entries.map(\.handler)
        }
        for handler in snapshot {
            handler()
        }
    }

    private func syncSnapshot() {
        let activeProfile: AssociateProfile?
        switch associateState {
        case .active(let profile), .draining(let profile, _):
            activeProfile = profile
        default:
            activeProfile = nil
        }

        snapshotBox.write(
            KioskLifecycleSnapshot(
                associateState: associateState,
                customerState: customerState,
                isHoldActive: holdController.isHeld,
                activeProfile: activeProfile,
                activeCustomerSessionId: customerState.sessionId
            )
        )
    }
}
