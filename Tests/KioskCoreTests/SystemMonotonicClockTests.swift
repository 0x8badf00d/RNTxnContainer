import Foundation
import XCTest
import KioskCore

final class SystemMonotonicClockTests: XCTestCase {
    private struct MinimalFakeClock: MonotonicClock {
        let nowMonotonicMs: Int64
        let bootSessionId: String
        func sleep(milliseconds: Int64) async throws {
            try Task.checkCancellation()
        }
    }

    func testDefaultModeIsSystemUptimeAndReturnsNonNegativeValues() {
        let clock = SystemMonotonicClock()
        XCTAssertEqual(clock.mode, .systemUptime)
        XCTAssertGreaterThanOrEqual(clock.nowMonotonicMs, 0)
        XCTAssertGreaterThanOrEqual(clock.nowSystemUptimeMs, 0)
        XCTAssertGreaterThanOrEqual(clock.nowContinuousMonotonicMs, 0)
    }

    func testContinuousModeReportsContinuousMonotonicMs() {
        let clock = SystemMonotonicClock(mode: .continuous)
        XCTAssertEqual(clock.mode, .continuous)
        let before = clock.nowContinuousMonotonicMs
        let primary = clock.nowMonotonicMs
        let after = clock.nowContinuousMonotonicMs
        XCTAssertGreaterThanOrEqual(primary, before)
        XCTAssertGreaterThanOrEqual(after, primary)
    }

    func testRapidPollingIsStrictlyNonDecreasingInBothModes() {
        for mode in SystemMonotonicClock.ClockMode.allCases {
            let clock = SystemMonotonicClock(mode: mode)
            var previous = clock.nowMonotonicMs
            for _ in 0..<10_000 {
                let current = clock.nowMonotonicMs
                XCTAssertGreaterThanOrEqual(current, previous, "Clock regressed in mode \(mode)")
                previous = current
            }
        }
    }

    func testMonotonicClocksAdvanceAcrossRealSleep() async throws {
        let clock = SystemMonotonicClock(mode: .systemUptime)
        let startUptime = clock.nowMonotonicMs
        let startContinuous = clock.nowContinuousMonotonicMs

        try await clock.sleep(milliseconds: 40)

        let endUptime = clock.nowMonotonicMs
        let endContinuous = clock.nowContinuousMonotonicMs
        XCTAssertGreaterThanOrEqual(endUptime - startUptime, 20)
        XCTAssertGreaterThanOrEqual(endContinuous - startContinuous, 20)
    }

    func testBootSessionIdIsNonEmptyTrimmedStableAndMatchesLinuxKernelBootId() {
        let clockA = SystemMonotonicClock(mode: .systemUptime)
        let clockB = SystemMonotonicClock(mode: .continuous)

        let idA = clockA.bootSessionId
        let idB = clockB.bootSessionId

        XCTAssertFalse(idA.isEmpty)
        XCTAssertEqual(idA, idA.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(idA, idB)

        #if os(Linux)
        if let kernelBootId = try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8) {
            let expected = kernelBootId.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(idA, expected)
            XCTAssertNotNil(UUID(uuidString: idA))
        }
        #endif
    }

    func testSleepZeroNegativeAndInt64MinReturnImmediatelyWithoutOverflow() async throws {
        for mode in SystemMonotonicClock.ClockMode.allCases {
            let clock = SystemMonotonicClock(mode: mode)
            let start = clock.nowContinuousMonotonicMs
            try await clock.sleep(milliseconds: 0)
            try await clock.sleep(milliseconds: -1)
            try await clock.sleep(milliseconds: -60_000)
            try await clock.sleep(milliseconds: Int64.min)
            let elapsed = clock.nowContinuousMonotonicMs - start
            XCTAssertLessThan(elapsed, 1_000)
        }
    }

    func testSleepCancellationThrowsCancellationErrorInSystemUptimeMode() async {
        let clock = SystemMonotonicClock(mode: .systemUptime)
        let start = clock.nowContinuousMonotonicMs

        let sleepingTask = Task {
            try await clock.sleep(milliseconds: 10_000)
        }
        try? await clock.sleep(milliseconds: 20)
        sleepingTask.cancel()

        do {
            try await sleepingTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let elapsed = clock.nowContinuousMonotonicMs - start
        XCTAssertLessThan(elapsed, 2_000)
    }

    func testSleepCancellationThrowsCancellationErrorInContinuousMode() async {
        let clock = SystemMonotonicClock(mode: .continuous)
        let start = clock.nowContinuousMonotonicMs

        let sleepingTask = Task {
            try await clock.sleep(milliseconds: 10_000)
        }
        try? await clock.sleep(milliseconds: 20)
        sleepingTask.cancel()

        do {
            try await sleepingTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let elapsed = clock.nowContinuousMonotonicMs - start
        XCTAssertLessThan(elapsed, 2_000)
    }

    func testSleepInt64MaxClampsSafelyWithoutOverflowAndCancelsCleanly() async {
        for mode in SystemMonotonicClock.ClockMode.allCases {
            let clock = SystemMonotonicClock(mode: mode)
            let start = clock.nowContinuousMonotonicMs

            let sleepingTask = Task {
                try await clock.sleep(milliseconds: Int64.max)
            }
            try? await clock.sleep(milliseconds: 20)
            sleepingTask.cancel()

            do {
                try await sleepingTask.value
                XCTFail("Expected CancellationError in mode \(mode)")
            } catch is CancellationError {
                // Expected
            } catch {
                XCTFail("Expected CancellationError in mode \(mode), got \(error)")
            }

            let elapsed = clock.nowContinuousMonotonicMs - start
            XCTAssertLessThan(elapsed, 2_000)
        }
    }

    func testSleepInPreCancelledTaskThrowsImmediatelyAndMinimalFakeConforms() async {
        let clock = SystemMonotonicClock()
        for duration: Int64 in [0, 100] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await clock.sleep(milliseconds: duration)
            }
            do {
                try await task.value
                XCTFail("Expected CancellationError for pre-cancelled sleep(\(duration))")
            } catch is CancellationError {
                // Expected
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
        }

        let fake = MinimalFakeClock(nowMonotonicMs: 123_456, bootSessionId: "boot-test-1")
        XCTAssertEqual(fake.nowContinuousMonotonicMs, 123_456)
    }
}
