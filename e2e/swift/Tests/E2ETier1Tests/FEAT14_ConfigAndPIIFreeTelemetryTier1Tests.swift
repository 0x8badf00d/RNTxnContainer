import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import E2ETestSupport

final class FEAT14_ConfigAndPIIFreeTelemetryTier1Tests: XCTestCase {

    func test_T1_FEAT14_01_KioskHostConfigValidatesCanonicalPRDDefaults() throws {
        let config = E2EConfigFactory.makeConfig()

        XCTAssertNoThrow(try config.validate())

        XCTAssertEqual(config.timeclock.pollIntervalMs, 300_000)
        XCTAssertEqual(config.timeclock.offlineLogoutThresholdMs, 900_000)
        XCTAssertEqual(config.timeclock.maxDrainDurationMs, 300_000)
        XCTAssertEqual(config.timeclock.debounceWindowMs, 2_000)
        XCTAssertEqual(config.timeclock.networkRetryDelayMs, 5_000)

        XCTAssertEqual(config.network.proactiveRefreshBufferSec, 30)
        XCTAssertEqual(config.network.maxRetryBodyBytes, 1_048_576)
        XCTAssertTrue(
            config.network.allowedInternalDomains.isDisjoint(with: config.network.allowedPublicAssetDomains)
        )

        XCTAssertEqual(config.customerSession.hardIdleTimeoutMs, 60_000)
        XCTAssertEqual(config.customerSession.screenReaderMultiplier, 2.5)
        XCTAssertEqual(config.customerSession.maxHoldDurationMs, 90_000)
        XCTAssertEqual(config.customerSession.crashCircuitBreakerCount, 3)
        XCTAssertEqual(config.customerSession.crashCircuitBreakerWindowMs, 30_000)
        XCTAssertEqual(config.customerSession.healthyResetDurationMs, 60_000)
    }

    func test_T1_FEAT14_02_OnHostMetricReceivesPIIFreeCanonicalTelemetryEvents() throws {
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())
        let handler = try XCTUnwrap(config.onHostMetric)

        handler("kiosk.session.activated", ["session_index": .int(1), "voiceover": .bool(false)])
        handler("kiosk.session.recovery_ms", ["duration_ms": .double(142.5), "reason": .string("COMPLETED")])
        handler("kiosk.associate.login_succeeded", ["store_id": .string("STORE-042")])

        XCTAssertEqual(telemetry.events.count, 3)
        XCTAssertEqual(telemetry.events(named: "kiosk.session.activated").first?.attributes["session_index"], .int(1))
        XCTAssertEqual(telemetry.events(named: "kiosk.session.recovery_ms").first?.attributes["duration_ms"], .double(142.5))
        XCTAssertEqual(
            telemetry.events(named: "kiosk.associate.login_succeeded").first?.attributes["store_id"],
            .string("STORE-042")
        )
        XCTAssertTrue(telemetry.findPIIViolations().isEmpty)
        XCTAssertTrue(telemetry.isPIIFree)
    }
}
