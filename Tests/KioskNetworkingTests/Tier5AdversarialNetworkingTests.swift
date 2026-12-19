import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KioskCore
@testable import KioskNetworking

/// Tier-5 White-Box Adversarial Networking Tests covering 307/308 cross-host redirects
/// and same-host port-change redirects.
final class Tier5AdversarialNetworkingTests: XCTestCase {
    private actor StubTokenProvider: AccessTokenProvider {
        func validAccessToken() async throws -> String {
            "tier5-access-token"
        }

        func refreshAfterUnauthorized(failedAccessToken: String) async throws -> String {
            "tier5-refreshed-token"
        }
    }

    private final class RecordingTransport: HTTPTransport, Sendable {
        typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

        private let handler: Handler
        private let recordedBox = LockedBox<[HTTPRequest]>([])

        init(handler: @escaping Handler) {
            self.handler = handler
        }

        var recordedRequests: [HTTPRequest] {
            recordedBox.read()
        }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            recordedBox.withLock { $0.append(request) }
            return try await handler(request)
        }
    }

    private func makeConfig() -> KioskHostConfig.NetworkConfig {
        KioskHostConfig.NetworkConfig(
            allowedInternalDomains: [
                "api.internal.kiosk.example.com",
                "checkout.internal.kiosk.example.com",
            ],
            allowedPublicAssetDomains: [
                "cdn.public.example.com",
            ],
            proactiveRefreshBufferSec: 30,
            maxRetryBodyBytes: 1_048_576
        )
    }

    func test307And308CrossHostRedirectPreservesMethodAndBodyWhileStrippingAuthHeaders() async throws {
        for statusCode in [307, 308] {
            let transport = RecordingTransport { request in
                if request.url.host == "api.internal.kiosk.example.com" {
                    return HTTPResponse(
                        statusCode: statusCode,
                        headers: [
                            "Location": "https://checkout.internal.kiosk.example.com/v1/submit",
                        ],
                        body: Data(),
                        finalURL: request.url
                    )
                }
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data("ok".utf8),
                    finalURL: request.url
                )
            }

            let engine = CustomerNetworkPolicyEngine(
                config: makeConfig(),
                transport: transport,
                tokenProvider: StubTokenProvider()
            )
            engine.updateActiveCustomerSessionId("sess-redirect-\(statusCode)")
            engine.updateAssociateStateHeader(.draining)

            let payload = Data(#"{"cartId":"cart-99"}"#.utf8)
            let initialRequest = HTTPRequest(
                url: URL(string: "https://api.internal.kiosk.example.com/v1/submit")!,
                method: "POST",
                headers: ["Content-Type": "application/json"],
                body: payload
            )

            let response = try await engine.execute(initialRequest)
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(transport.recordedRequests.count, 2)

            let firstHop = transport.recordedRequests[0]
            let secondHop = transport.recordedRequests[1]

            // First hop had associate auth + draining header.
            XCTAssertEqual(firstHop.headerValue(forName: "Authorization"), "Bearer tier5-access-token")
            XCTAssertEqual(firstHop.headerValue(forName: "X-Kiosk-Associate-State"), "DRAINING")

            // 307/308 cross-host hop MUST preserve POST + body, and MUST strip auth + associate state.
            XCTAssertEqual(secondHop.url.absoluteString, "https://checkout.internal.kiosk.example.com/v1/submit")
            XCTAssertEqual(secondHop.method, "POST", "HTTP \(statusCode) must preserve POST method")
            XCTAssertEqual(secondHop.body, payload, "HTTP \(statusCode) must preserve request body")
            XCTAssertNil(
                secondHop.headerValue(forName: "Authorization"),
                "HTTP \(statusCode) cross-host redirect must strip Authorization"
            )
            XCTAssertNil(
                secondHop.headerValue(forName: "X-Kiosk-Associate-State"),
                "HTTP \(statusCode) cross-host redirect must strip X-Kiosk-Associate-State"
            )
        }
    }

    func testSameHostPortChangeRedirectStripsAuthAndAssociateStateHeaders() async throws {
        let transport = RecordingTransport { request in
            if request.url.port == nil {
                return HTTPResponse(
                    statusCode: 302,
                    headers: [
                        "Location": "https://api.internal.kiosk.example.com:8443/v1/cart",
                    ],
                    body: Data(),
                    finalURL: request.url
                )
            }
            return HTTPResponse(
                statusCode: 200,
                headers: [:],
                body: Data("ok".utf8),
                finalURL: request.url
            )
        }

        let engine = CustomerNetworkPolicyEngine(
            config: makeConfig(),
            transport: transport,
            tokenProvider: StubTokenProvider()
        )
        engine.updateActiveCustomerSessionId("sess-port-redirect")
        engine.updateAssociateStateHeader(.active)

        let response = try await engine.execute(
            HTTPRequest(
                url: URL(string: "https://api.internal.kiosk.example.com/v1/cart")!,
                method: "GET"
            )
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(transport.recordedRequests.count, 2)

        let firstHop = transport.recordedRequests[0]
        let secondHop = transport.recordedRequests[1]

        XCTAssertEqual(firstHop.headerValue(forName: "Authorization"), "Bearer tier5-access-token")
        XCTAssertEqual(firstHop.headerValue(forName: "X-Kiosk-Associate-State"), "ACTIVE")

        XCTAssertEqual(secondHop.url.absoluteString, "https://api.internal.kiosk.example.com:8443/v1/cart")
        XCTAssertNil(
            secondHop.headerValue(forName: "Authorization"),
            "Port-change redirect changes origin and must strip Authorization"
        )
        XCTAssertNil(
            secondHop.headerValue(forName: "X-Kiosk-Associate-State"),
            "Port-change redirect changes origin and must strip X-Kiosk-Associate-State"
        )
    }
}
