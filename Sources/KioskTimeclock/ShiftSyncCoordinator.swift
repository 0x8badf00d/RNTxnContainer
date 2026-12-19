import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Actor conforming to `ShiftSyncControlling` that coordinates Time & Attendance (T&A)
/// shift verification across Airship silent push tickles, foreground resume, post-login checks,
/// and 5-minute monotonic periodic polling.
///
/// Key invariants:
/// - `start(for:)` anchors the monotonic offline window, wires Airship tickles, and starts the
///   5-minute periodic poll loop without issuing an immediate `/shift/status` request.
/// - `triggerCheck(_:)` works both when started and when invoked standalone, coalescing triggers
///   within `config.debounceWindowMs` (default 2s) and coalescing concurrent in-flight checks.
/// - APNs silent push tickles NEVER trust payload contents; they strictly trigger `GET /shift/status`.
/// - HTTP 401 triggers single-flight `AccessTokenProvider.refreshAfterUnauthorized` and retries once.
/// - Network/transient failures retry once after `config.networkRetryDelayMs` (default 5s).
/// - If time since last successful shift verification reaches `config.offlineLogoutThresholdMs`
///   (default 15m) on sleep-inclusive monotonic time (`nowContinuousMonotonicMs`), emits
///   `kiosk.timeclock.offline_logout` and notifies `delegate.handleOfflineFailClosed()`.
/// - Monotonic `sessionGeneration` guard prevents post-`stop()` late responses from firing delegates.
public actor ShiftSyncCoordinator: ShiftSyncControlling {
    private let config: KioskHostConfig.TimeclockConfig
    private let client: TimeclockHTTPClient
    private let tokenProvider: any AccessTokenProvider
    private let airship: any AirshipBridge
    private let clock: any MonotonicClock
    private weak var delegate: (any LifecycleShiftDelegate)?
    private let telemetry: (any KioskTelemetrySink)?
    private let logger: KioskLogger

    private var sessionGeneration: UInt64 = 0
    private var isRunning: Bool = false
    private var activeAssociate: AssociateProfile?
    private var lastVerifiedMonotonicMs: Int64?
    private var lastCheckAttemptMonotonicMs: Int64?
    private var lastCheckAttemptContinuousMs: Int64?
    private var isCheckInFlight: Bool = false
    private var pollTask: Task<Void, Never>?

    public init(
        config: KioskHostConfig.TimeclockConfig,
        client: TimeclockHTTPClient,
        tokenProvider: any AccessTokenProvider,
        airship: any AirshipBridge,
        clock: any MonotonicClock,
        delegate: (any LifecycleShiftDelegate)? = nil,
        telemetry: (any KioskTelemetrySink)? = nil,
        logger: KioskLogger = KioskLogger(category: "KioskTimeclock.ShiftSync")
    ) {
        self.config = config
        self.client = client
        self.tokenProvider = tokenProvider
        self.airship = airship
        self.clock = clock
        self.delegate = delegate
        self.telemetry = telemetry
        self.logger = logger
    }

    /// Updates the weak `LifecycleShiftDelegate` reference.
    public func setDelegate(_ delegate: (any LifecycleShiftDelegate)?) {
        self.delegate = delegate
    }

    // MARK: - ShiftSyncControlling

    public func start(for associate: AssociateProfile) async {
        sessionGeneration &+= 1
        let generation = sessionGeneration

        pollTask?.cancel()
        pollTask = nil

        isRunning = true
        activeAssociate = associate
        lastVerifiedMonotonicMs = clock.nowContinuousMonotonicMs
        lastCheckAttemptMonotonicMs = nil
        lastCheckAttemptContinuousMs = nil
        isCheckInFlight = false

        airship.setSilentPushTickleHandler { [weak self] in
            guard let self else { return }
            Task {
                await self.handleSilentPushTickle(forGeneration: generation)
            }
        }

        startPeriodicPollLoop(generation: generation)
    }

    public func stop() async {
        sessionGeneration &+= 1
        isRunning = false
        activeAssociate = nil
        lastCheckAttemptMonotonicMs = nil
        lastCheckAttemptContinuousMs = nil
        isCheckInFlight = false
        pollTask?.cancel()
        pollTask = nil
        airship.setSilentPushTickleHandler {}
    }

    public func triggerCheck(_ trigger: ShiftSyncTrigger) async {
        let nowMonotonicMs = clock.nowMonotonicMs
        let nowContinuousMs = clock.nowContinuousMonotonicMs

        // Coalesce concurrent in-flight checks.
        if isCheckInFlight {
            return
        }

        // Coalesce triggers within the monotonic debounce window (strictly `< debounceWindowMs`).
        // Taking the max of active-uptime (`nowMonotonicMs`) and sleep-inclusive
        // (`nowContinuousMonotonicMs`) deltas ensures active-uptime coalescing while never
        // suppressing a post-sleep foreground check after device suspend.
        if let lastAttemptUptime = lastCheckAttemptMonotonicMs,
           let lastAttemptContinuous = lastCheckAttemptContinuousMs,
           config.debounceWindowMs > 0 {
            let elapsedMs = max(nowMonotonicMs - lastAttemptUptime, nowContinuousMs - lastAttemptContinuous)
            if elapsedMs < config.debounceWindowMs {
                return
            }
        }

        let generation = sessionGeneration
        if lastVerifiedMonotonicMs == nil {
            lastVerifiedMonotonicMs = nowContinuousMs
        }
        if trigger != .periodicPoll {
            lastCheckAttemptMonotonicMs = nowMonotonicMs
            lastCheckAttemptContinuousMs = nowContinuousMs
        }
        isCheckInFlight = true
        defer {
            if sessionGeneration == generation {
                isCheckInFlight = false
            }
        }

        await performShiftCheck(trigger: trigger, generation: generation)
    }

    public func verifyShiftImmediately() async throws -> ShiftStatus {
        let generation = sessionGeneration
        do {
            let status = try await fetchShiftStatusWithSingleFlight401Retry()
            guard sessionGeneration == generation else {
                return status
            }
            lastVerifiedMonotonicMs = clock.nowContinuousMonotonicMs
            emitPollTelemetry(
                trigger: .postLogin,
                result: status == .clockedIn ? "clocked_in" : "clocked_out"
            )
            return status
        } catch let authError as KioskAuthError where authError == .invalidGrant {
            if sessionGeneration == generation {
                emitPollTelemetry(trigger: .postLogin, result: "invalid_grant")
                await delegate?.handleUnrecoverableAuthFailure()
            }
            throw authError
        } catch {
            if sessionGeneration == generation {
                emitPollTelemetry(trigger: .postLogin, result: "error")
            }
            throw error
        }
    }

    // MARK: - Periodic Poll Loop

    private func startPeriodicPollLoop(generation: UInt64) {
        pollTask?.cancel()
        guard config.pollIntervalMs > 0 else {
            pollTask = nil
            return
        }

        let intervalMs = config.pollIntervalMs
        let initialDeadlineMs = clock.nowMonotonicMs + intervalMs
        pollTask = Task { [weak self] in
            var nextDeadlineMs = initialDeadlineMs
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.clock.sleep(untilMonotonicMs: nextDeadlineMs)
                } catch {
                    return
                }
                if Task.isCancelled {
                    return
                }
                guard await self.handlePeriodicPollTick(forGeneration: generation) else {
                    return
                }
                nextDeadlineMs = self.clock.nowMonotonicMs + intervalMs
            }
        }
    }

    private func handleSilentPushTickle(forGeneration generation: UInt64) async {
        guard isActiveGeneration(generation) else {
            return
        }
        await triggerCheck(.airshipPush)
    }

    private func handlePeriodicPollTick(forGeneration generation: UInt64) async -> Bool {
        guard isActiveGeneration(generation) else {
            return false
        }
        await triggerCheck(.periodicPoll)
        return isActiveGeneration(generation)
    }

    private func isActiveGeneration(_ generation: UInt64) -> Bool {
        isRunning && sessionGeneration == generation
    }

    // MARK: - Core Shift Check Execution

    private func performShiftCheck(trigger: ShiftSyncTrigger, generation: UInt64) async {
        do {
            let status = try await fetchShiftStatusWithSingleFlight401Retry()
            guard sessionGeneration == generation else { return }
            await handleShiftStatusSuccess(status, trigger: trigger, generation: generation)
            return
        } catch is CancellationError {
            return
        } catch let authError as KioskAuthError where authError == .invalidGrant {
            guard sessionGeneration == generation else { return }
            emitPollTelemetry(trigger: trigger, result: "invalid_grant")
            await delegate?.handleUnrecoverableAuthFailure()
            return
        } catch let authError as KioskAuthError where authError == .staleAuthGeneration || authError == .notAuthenticated {
            return
        } catch {
            // Transient / network / 5xx / invalid response -> perform 1x retry after networkRetryDelayMs.
            guard sessionGeneration == generation else { return }
        }

        if config.networkRetryDelayMs > 0 {
            do {
                try await clock.sleep(milliseconds: config.networkRetryDelayMs)
            } catch {
                return
            }
        }

        guard !Task.isCancelled, sessionGeneration == generation else { return }

        do {
            let status = try await fetchShiftStatusWithSingleFlight401Retry()
            guard sessionGeneration == generation else { return }
            await handleShiftStatusSuccess(status, trigger: trigger, generation: generation)
        } catch is CancellationError {
            return
        } catch let authError as KioskAuthError where authError == .invalidGrant {
            guard sessionGeneration == generation else { return }
            emitPollTelemetry(trigger: trigger, result: "invalid_grant")
            await delegate?.handleUnrecoverableAuthFailure()
        } catch let authError as KioskAuthError where authError == .staleAuthGeneration || authError == .notAuthenticated {
            return
        } catch {
            guard sessionGeneration == generation else { return }
            let nowMs = clock.nowContinuousMonotonicMs
            let anchorMs = lastVerifiedMonotonicMs ?? nowMs
            let elapsedMs = max(0, nowMs - anchorMs)

            emitPollTelemetry(
                trigger: trigger,
                result: "network_error",
                retried: true,
                offlineElapsedMs: elapsedMs
            )

            if elapsedMs >= config.offlineLogoutThresholdMs {
                logger.warning(
                    "Timeclock offline threshold exceeded; triggering fail-closed logout",
                    metadata: [
                        "elapsedMs": "\(elapsedMs)",
                        "thresholdMs": "\(config.offlineLogoutThresholdMs)"
                    ]
                )
                telemetry?.emit(
                    metric: .timeclockOfflineLogout,
                    attributes: [
                        "elapsedMs": .int64(elapsedMs),
                        "thresholdMs": .int64(config.offlineLogoutThresholdMs)
                    ]
                )
                await delegate?.handleOfflineFailClosed()
            }
        }
    }

    private func handleShiftStatusSuccess(
        _ status: ShiftStatus,
        trigger: ShiftSyncTrigger,
        generation: UInt64
    ) async {
        guard sessionGeneration == generation else { return }
        lastVerifiedMonotonicMs = clock.nowContinuousMonotonicMs

        switch status {
        case .clockedIn:
            emitPollTelemetry(trigger: trigger, result: "clocked_in")
            // Any push- or foreground-triggered check resets the 5-minute periodic poll timer.
            if isRunning && trigger != .periodicPoll {
                startPeriodicPollLoop(generation: generation)
            }

        case .clockedOut:
            emitPollTelemetry(trigger: trigger, result: "clocked_out")
            await delegate?.handleShiftClockedOut()
        }
    }

    private func fetchShiftStatusWithSingleFlight401Retry() async throws -> ShiftStatus {
        let accessToken = try await tokenProvider.validAccessToken()
        do {
            return try await client.fetchShiftStatus(accessToken: accessToken)
        } catch KioskTimeclockError.unauthorized {
            let refreshedToken = try await tokenProvider.refreshAfterUnauthorized(
                failedAccessToken: accessToken
            )
            return try await client.fetchShiftStatus(accessToken: refreshedToken)
        }
    }

    private func emitPollTelemetry(
        trigger: ShiftSyncTrigger,
        result: String,
        retried: Bool = false,
        offlineElapsedMs: Int64? = nil
    ) {
        var attributes: [String: KioskMetricValue] = [
            "trigger": .string(trigger.rawValue),
            "result": .string(result),
            "retried": .bool(retried)
        ]
        if let offlineElapsedMs {
            attributes["offlineElapsedMs"] = .int64(offlineElapsedMs)
        }
        telemetry?.emit(metric: .timeclockPoll, attributes: attributes)
    }
}
