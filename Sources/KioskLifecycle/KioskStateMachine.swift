import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Pure value-type two-tier (Associate × Customer) state transition reducer enforcing PRD §2 & §5 invariants.
public struct KioskStateMachine: Sendable, Equatable {
    public enum Event: Sendable, Equatable {
        case beginBootSweep
        case bootSweepCompleted(laneClosedReason: String?)
        case beginAuthentication
        case authenticationSucceeded(AssociateProfile)
        case authenticationFailed
        case customerPrebootStarted(sessionId: String)
        case customerReady(sessionId: String)
        case customerActivated(startedMonotonicMs: Int64)
        case customerTeardownStarted
        case customerTeardownCompleted
        case shiftClockedOut(drainDeadlineMonotonicMs: Int64)
        case beginLogout
        case logoutCompleted
        case tripCircuitBreaker(reason: String)
        case recoverFromLaneClosed(restoredProfile: AssociateProfile?)
    }

    public private(set) var associateState: AssociateSessionState
    public private(set) var customerState: CustomerSessionState

    public init(
        associateState: AssociateSessionState = .loggedOut,
        customerState: CustomerSessionState = .unmounted
    ) {
        self.associateState = associateState
        self.customerState = customerState
    }

    /// Validates and applies a state transition event, throwing `KioskLifecycleError.invalidStateTransition`
    /// if the event violates two-tier lifecycle invariants.
    public mutating func transition(_ event: Event) throws {
        switch event {
        case .beginBootSweep:
            switch associateState {
            case .loggedOut, .bootingShell:
                associateState = .bootingShell
                customerState = .unmounted
            default:
                throw invalidTransition(event: "beginBootSweep")
            }

        case .bootSweepCompleted(let laneClosedReason):
            guard case .bootingShell = associateState else {
                throw invalidTransition(event: "bootSweepCompleted")
            }
            if let laneClosedReason {
                associateState = .laneClosed(reason: laneClosedReason)
            } else {
                associateState = .loggedOut
            }
            customerState = .unmounted

        case .beginAuthentication:
            guard case .loggedOut = associateState, case .unmounted = customerState else {
                throw invalidTransition(event: "beginAuthentication")
            }
            associateState = .authenticating

        case .authenticationSucceeded(let profile):
            guard case .authenticating = associateState else {
                throw invalidTransition(event: "authenticationSucceeded")
            }
            associateState = .active(profile)

        case .authenticationFailed:
            guard case .authenticating = associateState else {
                throw invalidTransition(event: "authenticationFailed")
            }
            associateState = .loggedOut
            customerState = .unmounted

        case .customerPrebootStarted(let sessionId):
            guard case .active = associateState, case .unmounted = customerState else {
                throw invalidTransition(event: "customerPrebootStarted")
            }
            customerState = .booting(sessionId: sessionId)

        case .customerReady(let sessionId):
            guard case .booting(let bootingId) = customerState, bootingId == sessionId else {
                throw invalidTransition(event: "customerReady")
            }
            customerState = .ready(sessionId: sessionId)

        case .customerActivated(let startedMonotonicMs):
            guard case .active = associateState,
                  case .ready(let sessionId) = customerState
            else {
                throw invalidTransition(event: "customerActivated")
            }
            customerState = .active(sessionId: sessionId, startedMonotonicMs: startedMonotonicMs)

        case .customerTeardownStarted:
            switch customerState {
            case .booting(let sessionId),
                 .ready(let sessionId),
                 .active(let sessionId, _):
                customerState = .tearingDown(sessionId: sessionId)
            default:
                throw invalidTransition(event: "customerTeardownStarted")
            }

        case .customerTeardownCompleted:
            guard case .tearingDown = customerState else {
                throw invalidTransition(event: "customerTeardownCompleted")
            }
            customerState = .unmounted

        case .shiftClockedOut(let drainDeadlineMonotonicMs):
            switch associateState {
            case .draining:
                // Idempotent: preserve original drain deadline without extending it.
                return
            case .active(let profile):
                if case .active = customerState {
                    associateState = .draining(
                        profile,
                        drainDeadlineMonotonicMs: drainDeadlineMonotonicMs
                    )
                } else {
                    associateState = .loggingOut
                }
            default:
                throw invalidTransition(event: "shiftClockedOut")
            }

        case .beginLogout:
            switch associateState {
            case .active, .draining, .authenticating:
                associateState = .loggingOut
            case .loggingOut:
                return
            default:
                throw invalidTransition(event: "beginLogout")
            }

        case .logoutCompleted:
            guard case .loggingOut = associateState else {
                throw invalidTransition(event: "logoutCompleted")
            }
            associateState = .loggedOut
            customerState = .unmounted

        case .tripCircuitBreaker(let reason):
            associateState = .laneClosed(reason: reason)
            customerState = .unmounted

        case .recoverFromLaneClosed(let restoredProfile):
            guard case .laneClosed = associateState else {
                throw invalidTransition(event: "recoverFromLaneClosed")
            }
            if let restoredProfile {
                associateState = .active(restoredProfile)
            } else {
                associateState = .loggedOut
            }
            customerState = .unmounted
        }
    }

    private func invalidTransition(event: String) -> KioskLifecycleError {
        .invalidStateTransition(
            from: "associate=\(associateStateLabel),customer=\(customerStateLabel)",
            event: event
        )
    }

    private var associateStateLabel: String {
        switch associateState {
        case .bootingShell: return "bootingShell"
        case .loggedOut: return "loggedOut"
        case .authenticating: return "authenticating"
        case .active: return "active"
        case .draining: return "draining"
        case .loggingOut: return "loggingOut"
        case .laneClosed: return "laneClosed"
        }
    }

    private var customerStateLabel: String {
        switch customerState {
        case .unmounted: return "unmounted"
        case .booting: return "booting"
        case .ready: return "ready"
        case .active: return "active"
        case .tearingDown: return "tearingDown"
        }
    }
}
