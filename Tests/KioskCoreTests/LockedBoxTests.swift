import Foundation
import XCTest
import KioskCore

final class LockedBoxTests: XCTestCase {
    private enum SentinelError: Error, Equatable {
        case boom
    }

    private struct CoupledState: Sendable, Equatable {
        var primary: Int
        var doubled: Int
    }

    func testInitialValueReadAndProjection() {
        let box = LockedBox("initial")
        XCTAssertEqual(box.read(), "initial")
        XCTAssertEqual(box.value, "initial")
        XCTAssertEqual(box.read { $0.count }, 7)
    }

    func testWriteAndValueSetter() {
        let box = LockedBox(10)
        box.write(20)
        XCTAssertEqual(box.read(), 20)
        box.value = 30
        XCTAssertEqual(box.read(), 30)
    }

    func testExchangeReturnsPreviousValueAndStoresNewValue() {
        let box = LockedBox("first")
        let previous = box.exchange("second")
        XCTAssertEqual(previous, "first")
        XCTAssertEqual(box.read(), "second")
    }

    func testWithLockMutatesAndReturnsValue() {
        let box = LockedBox([1, 2, 3])
        let newCount = box.withLock { array -> Int in
            array.append(4)
            return array.count
        }
        XCTAssertEqual(newCount, 4)
        XCTAssertEqual(box.read(), [1, 2, 3, 4])
    }

    func testWithLockUnlocksWhenBodyThrows() {
        let box = LockedBox(42)
        XCTAssertThrowsError(
            try box.withLock { value -> Int in
                value = 99
                throw SentinelError.boom
            }
        ) { error in
            XCTAssertEqual(error as? SentinelError, .boom)
        }
        // Lock must have been released on throw; immediate re-acquisition must succeed.
        XCTAssertEqual(box.read(), 99)
        box.write(100)
        XCTAssertEqual(box.read(), 100)
    }

    func testConcurrentPerformAtomicityStress() {
        let counter = LockedBox(0)
        let threads = 64
        let incrementsPerThread = 1_000

        DispatchQueue.concurrentPerform(iterations: threads) { _ in
            for _ in 0..<incrementsPerThread {
                counter.withLock { $0 += 1 }
            }
        }

        XCTAssertEqual(counter.read(), threads * incrementsPerThread)
    }

    func testTaskGroupStructuredConcurrencyReadWriteStress() async {
        let state = LockedBox(0)
        let taskCount = 64
        let opsPerTask = 250

        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<taskCount {
                group.addTask {
                    var lastRead = 0
                    for _ in 0..<opsPerTask {
                        state.withLock { $0 += 1 }
                        lastRead = state.read { $0 }
                    }
                    return lastRead
                }
            }
            for await observed in group {
                XCTAssertGreaterThan(observed, 0)
            }
        }

        XCTAssertEqual(state.read(), taskCount * opsPerTask)
    }

    func testConcurrentSnapshotConsistencyZeroTornReads() async {
        let state = LockedBox(CoupledState(primary: 0, doubled: 0))
        let tornReads = LockedBox(0)

        await withTaskGroup(of: Void.self) { group in
            for writerId in 1...16 {
                group.addTask {
                    for step in 1...500 {
                        let next = writerId * 1_000 + step
                        state.write(CoupledState(primary: next, doubled: next * 2))
                    }
                }
            }
            for _ in 1...16 {
                group.addTask {
                    for _ in 1...1_000 {
                        let snapshot = state.read()
                        if snapshot.doubled != snapshot.primary * 2 {
                            tornReads.withLock { $0 += 1 }
                        }
                    }
                }
            }
        }

        XCTAssertEqual(tornReads.read(), 0)
    }
}
