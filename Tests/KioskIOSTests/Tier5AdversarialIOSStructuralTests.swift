import Foundation
import XCTest

/// Tier-5 White-Box Adversarial Structural Contract Tests verifying all 6 iOS/ObjC++ bridge
/// hardening fixes (IOS-1 through IOS-6) on both Linux CI and macOS/Xcode.
final class Tier5AdversarialIOSStructuralTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - IOS-1: KioskHTTPRequestHandler Immutable Bound Session Fencing

    func testIOS1_KioskHTTPRequestHandlerCapturesImmutableBoundSessionIdInInit() throws {
        let source = try readRepoFile("ios/KioskReactNative/KioskHTTPRequestHandler.mm")

        XCTAssertTrue(
            source.contains("NSString *_boundSessionId;"),
            "KioskHTTPRequestHandler must store an immutable _boundSessionId ivar"
        )
        XCTAssertTrue(
            source.contains("- (instancetype)init"),
            "KioskHTTPRequestHandler must capture _boundSessionId in -init"
        )
        XCTAssertTrue(
            source.contains("sessionId:_boundSessionId"),
            "KioskHTTPRequestHandler must pass _boundSessionId to executeCustomerRequest"
        )

        // Ensure sendRequest:withDelegate: never dynamically reads currentCustomerSessionId.
        guard let sendRange = source.range(of: "- (id)sendRequest:") else {
            return XCTFail("Missing -sendRequest:withDelegate: in KioskHTTPRequestHandler.mm")
        }
        let sendSection = String(source[sendRange.lowerBound...])
        XCTAssertFalse(
            sendSection.contains("currentCustomerSessionId"),
            "sendRequest:withDelegate: must NEVER dynamically read currentCustomerSessionId"
        )
    }

    // MARK: - IOS-2: KioskURLProtocol Synchronized Lifecycle & Zero Post-Stop Callbacks

    func testIOS2_KioskURLProtocolSynchronizesStopLoadingAndGuardsAllClientCallbacks() throws {
        let source = try readRepoFile("Sources/KioskIOS/KioskURLProtocol.swift")

        XCTAssertTrue(
            source.contains("private struct LifecycleState: Sendable"),
            "KioskURLProtocol must track isStopped + task in a synchronized LifecycleState"
        )
        XCTAssertTrue(
            source.contains("private let lifecycleBox = LockedBox<LifecycleState>"),
            "KioskURLProtocol must use lifecycleBox instead of unsynchronized activeTaskBox"
        )
        XCTAssertTrue(
            source.contains("if alreadyStopped {\n            executionTask.cancel()"),
            "KioskURLProtocol must cancel executionTask immediately if stopLoading() raced ahead"
        )
        XCTAssertTrue(
            source.contains("consumeTerminalClientDelivery()"),
            "KioskURLProtocol must gate terminal URLProtocolClient callbacks behind consumeTerminalClientDelivery()"
        )
        XCTAssertFalse(
            source.contains("proto.client?.urlProtocol("),
            "KioskURLProtocol must NOT call unguarded proto.client?.urlProtocol(...) directly"
        )
    }

    // MARK: - IOS-3: KioskHostBridge.reportRuntimeCrash Strict Session Fencing

    func testIOS3_KioskHostBridgeReportRuntimeCrashRejectsNilActiveSessionWhenBound() throws {
        let source = try readRepoFile("ios/KioskReactNative/KioskHostBridge.swift")

        guard let startRange = source.range(of: "public func reportRuntimeCrash(reason: String, boundSessionId: String?)"),
              let endRange = source.range(of: "// MARK: - React Native Networking Bridge") else {
            return XCTFail("Could not locate reportRuntimeCrash in KioskHostBridge.swift")
        }
        let methodBody = String(source[startRange.lowerBound..<endRange.lowerBound])

        XCTAssertTrue(
            methodBody.contains("guard assembly.lifecycleController.currentSnapshot.activeCustomerSessionId == boundSessionId else"),
            "reportRuntimeCrash must strictly require activeCustomerSessionId == boundSessionId when boundSessionId != nil"
        )
        XCTAssertFalse(
            methodBody.contains("if let activeId, activeId != boundSessionId"),
            "reportRuntimeCrash must NOT bypass fencing when activeCustomerSessionId is nil"
        )
    }

    // MARK: - IOS-4: KioskShellAssembly.start() Routes Boot Crash Breaker Through LifecycleController

    func testIOS4_KioskShellAssemblyStartEvaluatesBootCrashBreakerViaLifecycleController() throws {
        let source = try readRepoFile("Sources/KioskIOS/KioskShellAssembly.swift")

        guard let startRange = source.range(of: "public func start() async -> BootSweepResult"),
              let endRange = source.range(of: "public func performAssociateSignIn()") else {
            return XCTFail("Could not locate start() in KioskShellAssembly.swift")
        }
        let startBody = String(source[startRange.lowerBound..<endRange.lowerBound])

        XCTAssertTrue(
            startBody.contains("await lifecycleController.evaluateBootCrashBreaker("),
            "KioskShellAssembly.start() must delegate boot crash breaker check to lifecycleController.evaluateBootCrashBreaker()"
        )
        XCTAssertFalse(
            startBody.contains("await runtimeHost.showLaneClosedScreen("),
            "KioskShellAssembly.start() must not call runtimeHost.showLaneClosedScreen directly without updating lifecycleController state"
        )
    }

    // MARK: - IOS-5: Bounded 16 MiB Stream Ceiling in KioskHostBridge & KioskURLProtocol

    func testIOS5_BoundedStreamCeilingAlignedBetweenKioskHostBridgeAndKioskURLProtocol() throws {
        let bridgeSource = try readRepoFile("ios/KioskReactNative/KioskHostBridge.swift")
        let protocolSource = try readRepoFile("Sources/KioskIOS/KioskURLProtocol.swift")

        XCTAssertTrue(
            bridgeSource.contains("public static let maxStreamBodyBytes: Int = 16 * 1024 * 1024"),
            "KioskHostBridge must enforce a 16 MiB streaming body ceiling"
        )
        XCTAssertTrue(
            bridgeSource.contains("if data.count + bytesRead > maxBytes"),
            "KioskHostBridge.readInputStream must check cumulative bytes against maxBytes before appending"
        )

        XCTAssertTrue(
            protocolSource.contains("public static let defaultMaxStreamBodyBytes: Int = 16 * 1024 * 1024"),
            "KioskURLProtocol must enforce a 16 MiB default streaming body ceiling"
        )
        XCTAssertTrue(
            protocolSource.contains("readStream(stream, maxBytes: effectiveStreamCeiling)"),
            "KioskURLProtocol must read streams up to effectiveStreamCeiling (not fail at maxRetryBodyBytes)"
        )
        XCTAssertTrue(
            protocolSource.contains("isOneShot = !replayability.isReplayable"),
            "KioskURLProtocol must classify > maxRetryBodyBytes streams as isOneShot = true"
        )
    }

    // MARK: - IOS-6: RCTKioskAssociate Bound Session Fencing

    func testIOS6_RCTKioskAssociateCapturesBoundSessionIdAndFencesLogout() throws {
        let assocSource = try readRepoFile("ios/KioskReactNative/TurboModules/RCTKioskAssociate.mm")
        let bridgeSource = try readRepoFile("ios/KioskReactNative/KioskHostBridge.swift")

        XCTAssertTrue(
            assocSource.contains("NSString *_boundSessionId;"),
            "RCTKioskAssociate must capture an immutable _boundSessionId"
        )
        XCTAssertTrue(
            assocSource.contains("[KioskHostBridge.shared requestAssociateLogoutWithBoundSessionId:_boundSessionId]"),
            "RCTKioskAssociate.requestAssociateLogout must route through fenced requestAssociateLogoutWithBoundSessionId:"
        )
        XCTAssertTrue(
            bridgeSource.contains("@objc(requestAssociateLogoutWithBoundSessionId:)"),
            "KioskHostBridge must expose requestAssociateLogoutWithBoundSessionId:"
        )
        XCTAssertTrue(
            bridgeSource.contains("public func requestAssociateLogout(boundSessionId: String)"),
            "KioskHostBridge must implement fenced requestAssociateLogout(boundSessionId:)"
        )
    }
}
