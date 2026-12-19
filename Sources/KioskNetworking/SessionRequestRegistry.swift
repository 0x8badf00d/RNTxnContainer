import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Thread-safe registry mapping customer `sessionId` tags to in-flight request cancellation handlers.
///
/// Guarantees:
/// - Requests are tagged prior to dispatch so both queued and in-flight calls are deterministically cancelled on teardown.
/// - Cancelling a session marks it ended (bounded FIFO set for O(1) soak memory), so late-arriving registrations for a
///   retiring session are cancelled immediately outside the lock without deadlocking.
/// - External `cancel()` closures are NEVER invoked while holding the internal `LockedBox`.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class SessionRequestRegistry: Sendable {
    private static let maxRetainedEndedSessions = 512

    private struct Entry: Sendable {
        let sessionId: String
        let cancel: @Sendable () -> Void
    }

    private struct State: Sendable {
        var entries: [UUID: Entry] = [:]
        var sessionEntries: [String: Set<UUID>] = [:]
        var activeSessions: Set<String> = []
        var endedSessions: Set<String> = []
        var endedSessionOrder: [String] = []
    }

    private let state = LockedBox(State())

    public init() {}

    /// Registers an in-flight request cancellation callback under `sessionId`.
    ///
    /// If `sessionId` has already been cancelled via `cancelAll(forSessionId:)`, `cancel` is invoked
    /// immediately outside the lock and the request is not retained.
    @discardableResult
    public func register(
        sessionId: String,
        cancel: @escaping @Sendable () -> Void
    ) -> UUID {
        let id = UUID()
        let shouldCancelImmediately: Bool = state.withLock { box in
            if box.endedSessions.contains(sessionId) {
                return true
            }
            box.entries[id] = Entry(sessionId: sessionId, cancel: cancel)
            box.sessionEntries[sessionId, default: []].insert(id)
            box.activeSessions.insert(sessionId)
            return false
        }
        if shouldCancelImmediately {
            cancel()
        }
        return id
    }

    /// Unregisters a completed or externally cancelled request token.
    public func unregister(_ id: UUID) {
        state.withLock { box in
            guard let entry = box.entries.removeValue(forKey: id) else {
                return
            }
            if var ids = box.sessionEntries[entry.sessionId] {
                ids.remove(id)
                if ids.isEmpty {
                    box.sessionEntries.removeValue(forKey: entry.sessionId)
                } else {
                    box.sessionEntries[entry.sessionId] = ids
                }
            }
        }
    }

    /// Cancels and removes all requests registered under `sessionId` and marks the session ended.
    ///
    /// - Returns: The number of registered request cancellation handlers invoked.
    @discardableResult
    public func cancelAll(forSessionId sessionId: String) -> Int {
        let handlers: [@Sendable () -> Void] = state.withLock { box in
            box.activeSessions.remove(sessionId)
            if !box.endedSessions.contains(sessionId) {
                box.endedSessions.insert(sessionId)
                box.endedSessionOrder.append(sessionId)
                if box.endedSessionOrder.count > Self.maxRetainedEndedSessions {
                    let evicted = box.endedSessionOrder.removeFirst()
                    box.endedSessions.remove(evicted)
                }
            }
            guard let ids = box.sessionEntries.removeValue(forKey: sessionId) else {
                return []
            }
            var collected: [@Sendable () -> Void] = []
            collected.reserveCapacity(ids.count)
            for id in ids {
                if let entry = box.entries.removeValue(forKey: id) {
                    collected.append(entry.cancel)
                }
            }
            return collected
        }

        for cancel in handlers {
            cancel()
        }
        return handlers.count
    }

    /// Returns `true` if `sessionId` has registered requests and has not been cancelled.
    public func isSessionActive(_ sessionId: String) -> Bool {
        state.read { $0.activeSessions.contains(sessionId) }
    }

    /// Returns `true` if `cancelAll(forSessionId:)` has been called for `sessionId`.
    public func isSessionEnded(_ sessionId: String) -> Bool {
        state.read { $0.endedSessions.contains(sessionId) }
    }

    /// Returns the current number of active in-flight requests tracked for `sessionId`.
    public func activeRequestCount(forSessionId sessionId: String) -> Int {
        state.read { $0.sessionEntries[sessionId]?.count ?? 0 }
    }
}
