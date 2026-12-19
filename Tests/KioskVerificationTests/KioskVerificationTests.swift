import Foundation
import XCTest
@testable import KioskCore
@testable import KioskVerification

private final class MockSandboxInspector: SandboxInspector, Sendable {
    private struct State: Sendable {
        var files: Set<String> = []
        var keychainKeys: Set<String> = []
        var cookieCount: Int = 0
        var cachedURLs: Set<String> = []
        var clipboardHasContent: Bool = false
        var shouldThrowFilesystemError: Bool = false
        var shouldThrowKeychainError: Bool = false
    }

    private let state = LockedBox(State())

    func setFiles(_ files: Set<String>) { state.withLock { $0.files = files } }
    func setKeychainKeys(_ keys: Set<String>) { state.withLock { $0.keychainKeys = keys } }
    func setCookieCount(_ count: Int) { state.withLock { $0.cookieCount = count } }
    func setCachedURLs(_ urls: Set<String>) { state.withLock { $0.cachedURLs = urls } }
    func setClipboardHasContent(_ hasContent: Bool) { state.withLock { $0.clipboardHasContent = hasContent } }
    func setThrowFilesystemError(_ shouldThrow: Bool) { state.withLock { $0.shouldThrowFilesystemError = shouldThrow } }
    func setThrowKeychainError(_ shouldThrow: Bool) { state.withLock { $0.shouldThrowKeychainError = shouldThrow } }

    func captureFilesystemSnapshot(excludedSubpaths: Set<String>) throws -> Set<String> {
        let snapshot = state.read()
        if snapshot.shouldThrowFilesystemError {
            throw KioskVerificationError.filesystemInspectionFailed(reason: "simulated_io_error")
        }
        return snapshot.files.filter { path in
            !excludedSubpaths.contains { excluded in
                path == excluded || path.hasPrefix(excluded + "/")
            }
        }
    }

    func captureKeychainAuthKeys() throws -> Set<String> {
        let snapshot = state.read()
        if snapshot.shouldThrowKeychainError {
            throw KioskStorageError.keychainOperationFailed(status: -25308, operation: "copyMatching")
        }
        return snapshot.keychainKeys
    }

    func captureHTTPCookieCount() throws -> Int {
        state.read { $0.cookieCount }
    }

    func captureInternalCachedURLs(internalDomains: Set<String>) throws -> Set<String> {
        let urls = state.read { $0.cachedURLs }
        return urls.filter { raw in
            guard let host = URL(string: raw)?.host?.lowercased() else { return false }
            return internalDomains.contains(host)
        }
    }

    func captureClipboardHasContent() async -> Bool {
        state.read { $0.clipboardHasContent }
    }
}

final class KioskVerificationTests: XCTestCase {
    func testFailsClosedWhenBaselineNotCaptured() {
        let inspector = MockSandboxInspector()
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: ["api.internal.example.com"]
        )

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(result.isClean)
        XCTAssertFalse(result.baselineWasCaptured)
        XCTAssertTrue(result.violations.contains(.baselineNotCaptured))

        XCTAssertThrowsError(try verifier.assertCleanAfterCustomerTeardown()) { error in
            XCTAssertEqual(error as? KioskVerificationError, .baselineNotCaptured)
        }
    }

    func testCleanCustomerTeardownAllowsActiveAssociateKeychainAndExcludedCDNCache() throws {
        let inspector = MockSandboxInspector()
        inspector.setFiles(["Library/Preferences/kiosk.shell.plist"])
        inspector.setKeychainKeys(["oauth_tokens"]) // associate remains logged in during customer reset

        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: ["api.internal.example.com"],
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )
        verifier.captureBaseline()

        // Public CDN image cached on disk + public URLCache entry are allowed
        inspector.setFiles([
            "Library/Preferences/kiosk.shell.plist",
            "Library/Caches/kiosk-public-cdn/sku-123.png",
        ])
        inspector.setCachedURLs(["https://cdn.public.example.com/sku-123.png"])

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertTrue(result.isClean)
        XCTAssertTrue(result.unexpectedFilesystemPaths.isEmpty)
        XCTAssertTrue(result.residualFiles.isEmpty)
        XCTAssertTrue(result.unexpectedKeychainAuthKeys.isEmpty)
        XCTAssertTrue(result.residualKeychainKeys.isEmpty)
        XCTAssertEqual(result.httpCookieCount, 0)
        XCTAssertTrue(result.unexpectedInternalCachedURLs.isEmpty)
        XCTAssertFalse(result.clipboardHasContent)
        XCTAssertNoThrow(try verifier.assertCleanAfterCustomerTeardown())
    }

    func testDirtyCustomerTeardownDetectsAllLeakVectors() {
        let inspector = MockSandboxInspector()
        inspector.setFiles(["Library/Preferences/kiosk.shell.plist"])

        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: ["API.INTERNAL.EXAMPLE.COM"]
        )
        verifier.captureBaseline()

        inspector.setFiles([
            "Library/Preferences/kiosk.shell.plist",
            "Documents/leaked-cart.sqlite",
        ])
        inspector.setCookieCount(2)
        inspector.setCachedURLs(["https://api.internal.example.com/v1/checkout"])
        inspector.setClipboardHasContent(true)

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(result.isClean)
        XCTAssertEqual(result.unexpectedFilesystemPaths, ["Documents/leaked-cart.sqlite"])
        XCTAssertEqual(result.residualFiles, ["Documents/leaked-cart.sqlite"])
        XCTAssertEqual(result.httpCookieCount, 2)
        XCTAssertEqual(result.unexpectedInternalCachedURLs, ["https://api.internal.example.com/v1/checkout"])
        XCTAssertTrue(result.clipboardHasContent)
        XCTAssertThrowsError(try verifier.assertCleanAfterCustomerTeardown())
    }

    func testAssociateLogoutEnforcesEmptyKeychainNamespace() async {
        let inspector = MockSandboxInspector()
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: ["api.internal.example.com"]
        )
        verifier.captureBaseline()

        inspector.setKeychainKeys(["oauth_tokens"])
        let dirtyLogout = verifier.verifyCleanAfterAssociateLogout()
        XCTAssertFalse(dirtyLogout.isClean)
        XCTAssertEqual(dirtyLogout.unexpectedKeychainAuthKeys, ["oauth_tokens"])
        XCTAssertEqual(dirtyLogout.residualKeychainKeys, ["oauth_tokens"])

        inspector.setKeychainKeys([])
        let cleanLogout = await verifier.verifyCleanAfterAssociateLogoutAsync()
        XCTAssertTrue(cleanLogout.isClean)
        XCTAssertTrue(cleanLogout.unexpectedKeychainAuthKeys.isEmpty)
    }

    func testInspectionErrorFailsClosed() {
        let inspector = MockSandboxInspector()
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: ["api.internal.example.com"]
        )
        verifier.captureBaseline()

        inspector.setThrowFilesystemError(true)
        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(result.isClean)
        XCTAssertFalse(result.inspectionErrors.isEmpty)
    }
}
