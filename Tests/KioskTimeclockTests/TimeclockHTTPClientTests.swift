import Foundation
import XCTest
import KioskCore
import KioskTimeclock

final class TimeclockHTTPClientTests: XCTestCase {
    func testFetchShiftStatusParsesClockedInAndClockedOut() async throws {
        let config = TimeclockTestFixtures.makeConfig()
        let statusBox = LockedBox("CLOCKED_IN")
        let transport = TimeclockMockTransport { req in
            let body = #"{"status":"\#(statusBox.read())"}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8), finalURL: req.url)
        }

        let client = TimeclockHTTPClient(config: config, transport: transport)

        let statusIn = try await client.fetchShiftStatus(accessToken: "token-123")
        XCTAssertEqual(statusIn, .clockedIn)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].method, "GET")
        XCTAssertEqual(transport.requests[0].url, config.statusEndpointUrl)
        XCTAssertEqual(transport.requests[0].headerValue(forName: "Authorization"), "Bearer token-123")
        XCTAssertEqual(transport.requests[0].headerValue(forName: "Accept"), "application/json")

        statusBox.write("CLOCKED_OUT")
        let statusOut = try await client.fetchShiftStatus(accessToken: "token-123")
        XCTAssertEqual(statusOut, .clockedOut)
    }

    func testFetchShiftStatusErrorMappingAndStrictParsing() async {
        let config = TimeclockTestFixtures.makeConfig()

        // 401 -> unauthorized
        let client401 = TimeclockHTTPClient(
            config: config,
            transport: TimeclockMockTransport { req in
                HTTPResponse(statusCode: 401, finalURL: req.url)
            }
        )
        do {
            _ = try await client401.fetchShiftStatus(accessToken: "tok")
            XCTFail("Expected unauthorized")
        } catch let error as KioskTimeclockError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 500 -> httpError(500)
        let client500 = TimeclockHTTPClient(
            config: config,
            transport: TimeclockMockTransport { req in
                HTTPResponse(statusCode: 500, finalURL: req.url)
            }
        )
        do {
            _ = try await client500.fetchShiftStatus(accessToken: "tok")
            XCTFail("Expected httpError(500)")
        } catch let error as KioskTimeclockError {
            XCTAssertEqual(error, .httpError(statusCode: 500))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Transport failure -> networkUnavailable
        let clientNet = TimeclockHTTPClient(
            config: config,
            transport: TimeclockMockTransport { _ in
                throw TimeclockTransportFailure()
            }
        )
        do {
            _ = try await clientNet.fetchShiftStatus(accessToken: "tok")
            XCTFail("Expected networkUnavailable")
        } catch let error as KioskTimeclockError {
            guard case .networkUnavailable = error else {
                return XCTFail("Expected networkUnavailable, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Strict JSON parsing: empty, malformed, missing key, unknown enum value MUST throw invalidResponse
        let badPayloads = [
            "",
            "not-json",
            "[]",
            "{}",
            #"{"status":""}"#,
            #"{"status":"ON_BREAK_UNKNOWN"}"#
        ]
        for payload in badPayloads {
            let clientBad = TimeclockHTTPClient(
                config: config,
                transport: TimeclockMockTransport { req in
                    HTTPResponse(statusCode: 200, body: Data(payload.utf8), finalURL: req.url)
                }
            )
            do {
                _ = try await clientBad.fetchShiftStatus(accessToken: "tok")
                XCTFail("Expected invalidResponse for payload: \(payload)")
            } catch let error as KioskTimeclockError {
                guard case .invalidResponse = error else {
                    return XCTFail("Expected invalidResponse, got \(error)")
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testBindAndUnbindDeviceNoOpAndConfiguredEndpoint() async throws {
        // When deviceBindEndpointUrl is nil -> 0 HTTP calls
        let transportNil = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }
        let clientNil = TimeclockHTTPClient(
            config: TimeclockTestFixtures.makeConfig(deviceBindEndpointUrl: nil),
            transport: transportNil
        )
        try await clientNil.bindDevice(associateId: "a1", channelId: "c1", kioskId: "k1", accessToken: "t1")
        try await clientNil.unbindDevice(associateId: "a1", channelId: "c1", kioskId: "k1", accessToken: "t1")
        XCTAssertTrue(transportNil.requests.isEmpty)

        // When configured -> POST with Bearer token and JSON body
        let transportConfigured = TimeclockMockTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }
        let clientConfigured = TimeclockHTTPClient(
            config: TimeclockTestFixtures.makeConfig(deviceBindEndpointUrl: TimeclockTestFixtures.bindURL),
            transport: transportConfigured
        )
        try await clientConfigured.bindDevice(associateId: "a1", channelId: "c1", kioskId: "k1", accessToken: "t1")
        try await clientConfigured.unbindDevice(associateId: "a1", channelId: "c1", kioskId: "k1", accessToken: "t1")
        XCTAssertEqual(transportConfigured.requests.count, 2)
        XCTAssertEqual(transportConfigured.requests[0].method, "POST")
        XCTAssertEqual(transportConfigured.requests[0].url, TimeclockTestFixtures.bindURL)
        XCTAssertEqual(transportConfigured.requests[0].headerValue(forName: "Authorization"), "Bearer t1")

        // Non-2xx -> deviceBindFailed
        let clientFail = TimeclockHTTPClient(
            config: TimeclockTestFixtures.makeConfig(deviceBindEndpointUrl: TimeclockTestFixtures.bindURL),
            transport: TimeclockMockTransport { req in
                HTTPResponse(statusCode: 503, finalURL: req.url)
            }
        )
        do {
            try await clientFail.bindDevice(associateId: "a1", channelId: "c1", kioskId: "k1", accessToken: "t1")
            XCTFail("Expected deviceBindFailed")
        } catch let error as KioskTimeclockError {
            XCTAssertEqual(error, .deviceBindFailed(statusCode: 503))
        }
    }
}
