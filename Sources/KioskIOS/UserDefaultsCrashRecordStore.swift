import Foundation
#if os(iOS) && canImport(UIKit)
import UIKit
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// `UserDefaults`-backed implementation of ``CrashRecordStore`` (PRD §4 FR-8, §5.5).
///
/// Persists recent `[CrashRecord]` entries (including `monotonicMs`, `bootSessionId`, and `reason`)
/// across OS process relaunches so the Crash Circuit Breaker (`>= 3` crashes in `30 s`) cannot be
/// bypassed by repeated process terminations.
///
/// Declared under `NSPrivacyAccessedAPICategoryUserDefaults` reason `CA92.1` in `PrivacyInfo.xcprivacy`.
public final class UserDefaultsCrashRecordStore: CrashRecordStore, @unchecked Sendable {
    public static let defaultStorageKey = "com.internal.kioskhost.recentCrashTimestamps"

    public let storageKey: String

    private let userDefaults: UserDefaults
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = UserDefaultsCrashRecordStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
    }

    public convenience init(
        suiteName: String,
        storageKey: String = UserDefaultsCrashRecordStore.defaultStorageKey
    ) {
        let defaults = UserDefaults(suiteName: suiteName) ?? UserDefaults.standard
        self.init(userDefaults: defaults, storageKey: storageKey)
    }

    public func loadCrashRecords() throws -> [CrashRecord] {
        lock.lock()
        defer { lock.unlock() }

        guard let data = userDefaults.data(forKey: storageKey) else {
            return []
        }

        do {
            return try decoder.decode([CrashRecord].self, from: data)
        } catch {
            throw KioskStorageError.decodingFailed(reason: error.localizedDescription)
        }
    }

    public func saveCrashRecords(_ records: [CrashRecord]) throws {
        lock.lock()
        defer { lock.unlock() }

        let data: Data
        do {
            data = try encoder.encode(records)
        } catch {
            throw KioskStorageError.encodingFailed(reason: error.localizedDescription)
        }

        userDefaults.set(data, forKey: storageKey)
    }

    public func clearCrashRecords() throws {
        lock.lock()
        defer { lock.unlock() }

        userDefaults.removeObject(forKey: storageKey)
    }
}
