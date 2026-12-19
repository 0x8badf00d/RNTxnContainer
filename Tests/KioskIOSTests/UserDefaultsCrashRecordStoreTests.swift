import Foundation
import XCTest
@testable import KioskCore
@testable import KioskIOS
@testable import KioskLifecycle

private final class TestMonotonicClock: MonotonicClock, @unchecked Sendable {
    private let stateBox: LockedBox<(nowMs: Int64, bootSessionId: String)>

    init(initialMs: Int64 = 10_000, bootSessionId: String = "boot-session-1") {
        self.stateBox = LockedBox((initialMs, bootSessionId))
    }

    var nowMonotonicMs: Int64 {
        stateBox.read().nowMs
    }

    var bootSessionId: String {
        stateBox.read().bootSessionId
    }

    func advance(byMs delta: Int64) {
        stateBox.withLock { $0.nowMs += delta }
    }

    func simulateReboot(newBootSessionId: String, resetMs: Int64 = 500) {
        stateBox.write((resetMs, newBootSessionId))
    }

    func sleep(milliseconds: Int64) async throws {
        // No-op in deterministic unit tests.
    }
}

final class UserDefaultsCrashRecordStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: UserDefaultsCrashRecordStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.internal.kioskhost.tests.crashstore.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        store = UserDefaultsCrashRecordStore(
            userDefaults: defaults,
            storageKey: "test.crash.records.\(UUID().uuidString)"
        )
    }

    override func tearDown() {
        if let store {
            try? store.clearCrashRecords()
        }
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        store = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testLoadReturnsEmptyArrayWhenNoRecordsPersisted() throws {
        let records = try store.loadCrashRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testSaveAndLoadRoundTripPreservesAllFields() throws {
        let expected = [
            CrashRecord(monotonicMs: 1_000, bootSessionId: "boot-a", reason: "js_fatal_1"),
            CrashRecord(monotonicMs: 5_500, bootSessionId: "boot-a", reason: "js_fatal_2"),
            CrashRecord(monotonicMs: 12_000, bootSessionId: "boot-b", reason: "native_signal"),
        ]

        try store.saveCrashRecords(expected)
        let loaded = try store.loadCrashRecords()

        XCTAssertEqual(loaded, expected)
    }

    func testSaveOverwritesPreviouslyStoredRecords() throws {
        let first = [CrashRecord(monotonicMs: 100, bootSessionId: "boot-1", reason: "first")]
        let second = [CrashRecord(monotonicMs: 200, bootSessionId: "boot-2", reason: "second")]

        try store.saveCrashRecords(first)
        try store.saveCrashRecords(second)

        let loaded = try store.loadCrashRecords()
        XCTAssertEqual(loaded, second)
    }

    func testClearCrashRecordsRemovesPersistedData() throws {
        let records = [CrashRecord(monotonicMs: 500, bootSessionId: "boot-1", reason: "crash")]
        try store.saveCrashRecords(records)
        XCTAssertEqual(try store.loadCrashRecords().count, 1)

        try store.clearCrashRecords()
        XCTAssertTrue(try store.loadCrashRecords().isEmpty)
    }

    func testCorruptedJSONThrowsDecodingFailedError() throws {
        defaults.set(Data("not-valid-json".utf8), forKey: store.storageKey)

        XCTAssertThrowsError(try store.loadCrashRecords()) { error in
            guard case KioskStorageError.decodingFailed = error else {
                XCTFail("Expected KioskStorageError.decodingFailed, got \(error)")
                return
            }
        }
    }

    func testIntegrationWithCrashCircuitBreakerSurvivesSimulatedProcessRelaunch() throws {
        let clock = TestMonotonicClock(initialMs: 10_000, bootSessionId: "boot-42")
        let config = KioskHostConfig.CustomerSessionConfig(
            crashCircuitBreakerCount: 3,
            crashCircuitBreakerWindowMs: 30_000
        )

        // First process instance records 2 crashes.
        let breaker1 = CrashCircuitBreaker(config: config, store: store, clock: clock)
        XCTAssertFalse(breaker1.recordCrash(reason: "crash_1"))
        clock.advance(byMs: 5_000)
        XCTAssertFalse(breaker1.recordCrash(reason: "crash_2"))
        XCTAssertFalse(breaker1.isTripped())

        // Simulated OS relaunch (fresh CrashCircuitBreaker backed by same UserDefaultsCrashRecordStore).
        let breaker2 = CrashCircuitBreaker(config: config, store: store, clock: clock)
        clock.advance(byMs: 5_000)
        XCTAssertTrue(breaker2.recordCrash(reason: "crash_3"))
        XCTAssertTrue(breaker2.isTripped())

        // Manual associate recovery clears persisted crash records.
        breaker2.resetManually()
        XCTAssertFalse(breaker2.isTripped())
        XCTAssertTrue(try store.loadCrashRecords().isEmpty)
    }

    func testConcurrentReadsAndWritesAreThreadSafe() async throws {
        let targetStore = self.store!

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    let record = CrashRecord(
                        monotonicMs: Int64(i * 100),
                        bootSessionId: "boot-concurrent",
                        reason: "reason-\(i)"
                    )
                    try targetStore.saveCrashRecords([record])
                    _ = try targetStore.loadCrashRecords()
                }
            }
            try await group.waitForAll()
        }

        let finalRecords = try targetStore.loadCrashRecords()
        XCTAssertEqual(finalRecords.count, 1)
    }
}
