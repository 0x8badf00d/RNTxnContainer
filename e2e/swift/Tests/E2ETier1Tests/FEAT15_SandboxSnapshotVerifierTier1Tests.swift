import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskVerification
import E2ETestSupport

final class FEAT15_SandboxSnapshotVerifierTier1Tests: XCTestCase {

    func test_T1_FEAT15_01_SandboxSnapshotVerifierPassesWhenPostTeardownMatchesBaseline() {
        let config = E2EConfigFactory.makeConfig()
        let inspector = FakeSandboxInspector(
            filesystemPaths: ["Library/Preferences/kiosk.shell.plist"]
        )
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )

        verifier.captureBaseline()
        inspector.addFile("Library/Caches/kiosk-public-cdn/catalog-100.png")

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertTrue(result.isClean)
    }

    func test_T1_FEAT15_02_SandboxSnapshotVerifierFailsOnResidualCustomerFileCookiesInternalCacheAndClipboard() {
        let config = E2EConfigFactory.makeConfig()
        let inspector = FakeSandboxInspector(
            filesystemPaths: ["Library/Preferences/kiosk.shell.plist"]
        )
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )

        verifier.captureBaseline()

        inspector.addFile("Documents/leaked-customer-receipt.json")
        inspector.setHTTPCookieCount(2)
        inspector.addCachedURL("https://api.internal.kiosk.example.com/v1/customer/profile")
        inspector.setClipboardHasContent(true)

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertFalse(result.isClean)
        XCTAssertFalse(result.unexpectedFilesystemPaths.isEmpty)
        XCTAssertGreaterThan(result.httpCookieCount, 0)
        XCTAssertFalse(result.unexpectedInternalCachedURLs.isEmpty)
        XCTAssertTrue(result.clipboardHasContent)
    }

    func test_T1_FEAT15_03_SandboxSnapshotVerifierEnforcesCleanKeychainAuthNamespaceAfterLogout() {
        let config = E2EConfigFactory.makeConfig()
        let tokenStore = InMemoryTokenStore(
            initialTokens: E2EConfigFactory.makeOAuthTokens()
        )
        let inspector = FakeSandboxInspector(linkedTokenStore: tokenStore)
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )

        verifier.captureBaseline()
        tokenStore.wipeAuthNamespace()

        let cleanResult = verifier.verifyCleanAfterAssociateLogout()
        XCTAssertTrue(cleanResult.isClean)

        tokenStore.injectDirtyNamespaceKey("kiosk.auth.leaked")
        let dirtyResult = verifier.verifyCleanAfterAssociateLogout()
        XCTAssertFalse(dirtyResult.isClean)
        XCTAssertTrue(dirtyResult.unexpectedKeychainAuthKeys.contains("kiosk.auth.leaked"))
    }
}
