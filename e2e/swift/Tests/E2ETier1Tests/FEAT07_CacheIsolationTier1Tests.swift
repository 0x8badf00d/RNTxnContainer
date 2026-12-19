import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import KioskCore
import KioskNetworking
import KioskVerification
import E2ETestSupport

private final class CacheTestTokenProvider: AccessTokenProvider, @unchecked Sendable {
    func validAccessToken() async throws -> String { "e2e-cache-token" }
    func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String { "e2e-cache-token" }
}

final class FEAT07_CacheIsolationTier1Tests: XCTestCase {

    func test_T1_FEAT07_01_InternalAPIResponseOverridesCacheControlToNoStore() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Cache-Control": "public, max-age=3600"],
                body: Data(#"{"customer":"pii"}"#.utf8)
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: CacheTestTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/customer"))
        let response = try await engine.execute(HTTPRequest(url: url, method: "GET"), sessionId: "sess-cc-1")

        let cacheControl = response.headers.first { $0.key.caseInsensitiveCompare("Cache-Control") == .orderedSame }?.value ?? ""
        XCTAssertTrue(cacheControl.lowercased().contains("no-store"))
        XCTAssertFalse(cacheControl.lowercased().contains("max-age=3600"))
    }

    func test_T1_FEAT07_02_InternalAPIResponseMissingCacheControlGetsNoStoreInjected() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "api.internal.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(for: req, statusCode: 200, headers: [:], body: Data("{}".utf8))
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: CacheTestTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let url = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/receipt"))
        let response = try await engine.execute(HTTPRequest(url: url, method: "GET"), sessionId: "sess-cc-2")

        let cacheControl = response.headers.first { $0.key.caseInsensitiveCompare("Cache-Control") == .orderedSame }?.value ?? ""
        XCTAssertTrue(cacheControl.lowercased().contains("no-store"))
    }

    func test_T1_FEAT07_03_PublicAssetCDNResponsePreservesCacheControlForDiskCache() async throws {
        let transport = ScriptedHTTPTransport()
        let telemetry = RecordingTelemetrySink()
        let config = E2EConfigFactory.makeConfig(onHostMetric: telemetry.makeMetricHandler())

        transport.registerRoute(host: "cdn.public.kiosk.example.com") { req in
            ScriptedHTTPTransport.response(
                for: req,
                statusCode: 200,
                headers: ["Cache-Control": "public, max-age=86400"],
                body: Data([0x89, 0x50, 0x4E, 0x47])
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: config.network,
            transport: transport,
            tokenProvider: CacheTestTokenProvider(),
            associateStateHeaderProvider: { .active },
            telemetry: telemetry
        )

        let url = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/catalog/item-42.png"))
        let response = try await engine.execute(HTTPRequest(url: url, method: "GET"), sessionId: "sess-cdn-1")

        let cacheControl = response.headers.first { $0.key.caseInsensitiveCompare("Cache-Control") == .orderedSame }?.value ?? ""
        XCTAssertEqual(cacheControl, "public, max-age=86400")
        XCTAssertFalse(cacheControl.lowercased().contains("no-store"))
    }

    func test_T1_FEAT07_04_SandboxVerifierAllowsPublicCDNCacheToPersistAcrossCustomerResets() {
        let config = E2EConfigFactory.makeConfig()
        let inspector = FakeSandboxInspector(
            filesystemPaths: ["Library/Caches/kiosk-public-cdn/sku.png"],
            cachedURLs: ["https://cdn.public.kiosk.example.com/sku.png"]
        )
        let verifier = SandboxSnapshotVerifier(
            inspector: inspector,
            internalDomains: config.network.allowedInternalDomains,
            excludedSubpaths: ["Library/Caches/kiosk-public-cdn"]
        )

        verifier.captureBaseline()
        inspector.addFile("Library/Caches/kiosk-public-cdn/sku-2.png")
        inspector.addCachedURL("https://cdn.public.kiosk.example.com/sku-2.png")

        let result = verifier.verifyCleanAfterCustomerTeardown()
        XCTAssertTrue(result.isClean)
    }

    func test_T1_FEAT07_05_DomainAllowlistRoutesInternalAndPublicCDNToDisjointClassifications() throws {
        let config = E2EConfigFactory.makeConfig()
        XCTAssertNoThrow(try config.validate())

        let policy = DomainAllowlistPolicy(config: config.network)
        let internalURL = try XCTUnwrap(URL(string: "https://api.internal.kiosk.example.com/v1/tx"))
        let cdnURL = try XCTUnwrap(URL(string: "https://cdn.public.kiosk.example.com/thumb.webp"))

        XCTAssertEqual(policy.classify(url: internalURL), .internalDomain)
        XCTAssertEqual(policy.classify(url: cdnURL), .publicAssetDomain)
        XCTAssertTrue(
            config.network.allowedInternalDomains.isDisjoint(with: config.network.allowedPublicAssetDomains)
        )
    }
}
