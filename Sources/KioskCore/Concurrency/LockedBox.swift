import Foundation
#if canImport(os)
import os
#endif

/// Thread-safe synchronization box for `Sendable` values.
///
/// Uses `OSAllocatedUnfairLock` on Apple platforms (iOS 16+ / macOS 13+) and `NSLock` on Linux.
/// Intended for sub-microsecond synchronous snapshot reads (e.g., synchronous TurboModule bridges)
/// without hopping to `MainActor`.
///
/// - Important: The underlying lock is non-reentrant. Never invoke methods on the same `LockedBox`
///   from inside a `withLock` or `read(_:)` closure.
@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
public final class LockedBox<Value: Sendable>: @unchecked Sendable {
    #if canImport(os)
    private let lock: OSAllocatedUnfairLock<Value>
    #else
    private let lock = NSLock()
    private var storage: Value
    #endif

    public init(_ initialValue: Value) {
        #if canImport(os)
        self.lock = OSAllocatedUnfairLock(initialState: initialValue)
        #else
        self.storage = initialValue
        #endif
    }

    /// Executes `body` while holding exclusive access to the protected value.
    @discardableResult
    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        #if canImport(os)
        return try lock.withLockUnchecked(body)
        #else
        lock.lock()
        defer { lock.unlock() }
        return try body(&storage)
        #endif
    }

    /// Atomically returns a copy of the current value.
    public func read() -> Value {
        withLock { $0 }
    }

    /// Atomically projects a read-only view of the current value.
    public func read<R>(_ transform: (Value) throws -> R) rethrows -> R {
        try withLock { try transform($0) }
    }

    /// Atomically replaces the stored value.
    public func write(_ newValue: Value) {
        withLock { $0 = newValue }
    }

    /// Atomically replaces the stored value and returns the previous value.
    @discardableResult
    public func exchange(_ newValue: Value) -> Value {
        withLock { current in
            let previous = current
            current = newValue
            return previous
        }
    }

    /// Convenience point-in-time accessor.
    ///
    /// - Warning: Compound assignments such as `box.value += 1` acquire the lock separately for
    ///   `get` and `set` and are NOT atomic. Use `withLock { $0 += 1 }` for read-modify-write.
    public var value: Value {
        get { read() }
        set { write(newValue) }
    }
}
