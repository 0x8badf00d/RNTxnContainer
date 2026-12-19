import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Static native peripheral extension API (PRD §6, `PROJECT.md`).
///
/// Consuming apps and hardware SDK adapters (EMV card readers, barcode scanners, breadcrumb loggers)
/// call these static hooks directly without coupling to internal lifecycle actors:
/// - `KioskHost.notifyActivity()` resets the 60 s idle timer and flips `READY -> ACTIVE`.
/// - `KioskHost.setHoldTeardown(_:)` pauses idle/drain/logout teardown during active EMV PIN pad prompts (max 90 s).
/// - `KioskHost.addTeardownListener(_:)` registers a synchronous, snapshot-safe teardown hook returning `KioskCancellable`.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class KioskHost: @unchecked Sendable {
    private struct ListenerEntry: Sendable {
        let id: UUID
        let handler: @Sendable () -> Void
    }

    private struct State: Sendable {
        weak var controller: KioskLifecycleController?
        var listeners: [ListenerEntry] = []
    }

    public static let shared = KioskHost()

    private let state = LockedBox(State())

    private init() {}

    /// Binds (or unbinds when `nil`) the active `KioskLifecycleController` for static peripheral calls.
    public static func bind(_ controller: KioskLifecycleController?) {
        shared.bind(controller)
    }

    /// Resets the native idle timer (and flips `READY -> ACTIVE`) on hardware scanner or user input.
    public static func notifyActivity() {
        shared.notifyActivity()
    }

    /// Pauses idle reset and associate logout during active EMV PIN pad handshakes (capped at 90 s).
    public static func setHoldTeardown(_ active: Bool) {
        shared.setHoldTeardown(active)
    }

    /// Registers a listener invoked synchronously on every customer session reset so EMV/scanner/logging
    /// SDKs can flush buffers and cancel prompts before runtime teardown.
    @discardableResult
    public static func addTeardownListener(
        _ listener: @escaping @Sendable () -> Void
    ) -> any KioskCancellable {
        shared.addTeardownListener(listener)
    }

    // MARK: - Instance Methods

    public func bind(_ controller: KioskLifecycleController?) {
        state.withLock { $0.controller = controller }
    }

    public func notifyActivity() {
        guard let controller = state.read({ $0.controller }) else { return }
        Task {
            await controller.notifyActivity()
        }
    }

    public func setHoldTeardown(_ active: Bool) {
        guard let controller = state.read({ $0.controller }) else { return }
        Task {
            await controller.setHoldTeardown(active)
        }
    }

    @discardableResult
    public func addTeardownListener(
        _ listener: @escaping @Sendable () -> Void
    ) -> any KioskCancellable {
        let id = UUID()
        state.withLock { box in
            box.listeners.append(ListenerEntry(id: id, handler: listener))
        }
        return AnyKioskCancellable { [weak self] in
            self?.removeTeardownListener(id: id)
        }
    }

    /// Snapshots all registered listeners inside the lock and invokes them synchronously outside the lock.
    ///
    /// Re-entrant `cancel()`/`close()` calls inside any listener never deadlock and never disturb the
    /// in-flight invocation snapshot.
    internal func invokeTeardownListenersSnapshot() {
        let snapshot: [@Sendable () -> Void] = state.read { box in
            box.listeners.map(\.handler)
        }
        for handler in snapshot {
            handler()
        }
    }

    /// Removes all listeners (primarily for test cleanup).
    internal func removeAllTeardownListeners() {
        state.withLock { $0.listeners.removeAll() }
    }

    private func removeTeardownListener(id: UUID) {
        state.withLock { box in
            box.listeners.removeAll { $0.id == id }
        }
    }
}
