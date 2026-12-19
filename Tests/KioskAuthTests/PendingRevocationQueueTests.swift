import Foundation
import XCTest
import KioskCore
import KioskAuth

final class PendingRevocationQueueTests: XCTestCase {
    func testMaxOneSlotOverwriteAndEmptyFlush() async throws {
        let store = InMemorySecureTokenStore()
        let config = AuthTestFixtures.makeConfig().pfed
        let telemetry = RecordingTelemetrySink()
        let queue = PendingRevocationQueue(tokenStore: store, telemetry: telemetry)

        let transport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        // Empty flush returns false with 0 HTTP calls
        let emptyResult = await queue.flushIfPresent(config: config, transport: transport)
        XCTAssertFalse(emptyResult)
        XCTAssertTrue(transport.requests.isEmpty)

        // Enqueue twice synchronously -> strictly max-1 slot (second overwrites first)
        queue.enqueue("rt-first-token")
        queue.enqueue("rt-second-token")
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-second-token")

        // Flush sends POST form-encoded and clears slot on 200
        let flushed = await queue.flushIfPresent(config: config, transport: transport)
        XCTAssertTrue(flushed)
        XCTAssertNil(try store.loadPendingRevocationToken())
        XCTAssertEqual(transport.requests.count, 1)

        let req = transport.requests[0]
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.url, config.revocationEndpoint)
        XCTAssertEqual(req.headerValue(forName: "Content-Type"), "application/x-www-form-urlencoded")
        let body = String(data: req.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("token=rt-second-token"))
        XCTAssertTrue(body.contains("token_type_hint=refresh_token"))
        XCTAssertTrue(body.contains("client_id=\(config.clientId)"))

        // PII-free telemetry check
        XCTAssertEqual(telemetry.events.count, 1)
        XCTAssertEqual(telemetry.events[0].name, KioskMetricName.authTokenRevoke.rawValue)
        XCTAssertFalse("\(telemetry.events[0].attributes)".contains("rt-second-token"))
    }

    func testTransientErrorPreservesSlotAndPermanent4xxClearsSlot() async throws {
        let store = InMemorySecureTokenStore()
        let config = AuthTestFixtures.makeConfig().pfed
        let queue = PendingRevocationQueue(tokenStore: store)

        // 500 preserves slot
        queue.enqueue("rt-transient")
        let serverErrorTransport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 503, finalURL: req.url)
        }
        let r503 = await queue.flushIfPresent(config: config, transport: serverErrorTransport)
        XCTAssertFalse(r503)
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-transient")

        // 429 preserves slot
        let rateLimitTransport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 429, finalURL: req.url)
        }
        let r429 = await queue.flushIfPresent(config: config, transport: rateLimitTransport)
        XCTAssertFalse(r429)
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-transient")

        // Network error preserves slot
        let networkErrorTransport = MockHTTPTransport { _ in
            throw MockTransportError()
        }
        let rNet = await queue.flushIfPresent(config: config, transport: networkErrorTransport)
        XCTAssertFalse(rNet)
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-transient")

        // Permanent 400 clears slot and returns false
        let badReqTransport = MockHTTPTransport { req in
            HTTPResponse(statusCode: 400, finalURL: req.url)
        }
        let r400 = await queue.flushIfPresent(config: config, transport: badReqTransport)
        XCTAssertFalse(r400)
        XCTAssertNil(try store.loadPendingRevocationToken())
    }

    func testFlushDoesNotDeleteNewerTokenEnqueuedConcurrently() async throws {
        let store = InMemorySecureTokenStore()
        let config = AuthTestFixtures.makeConfig().pfed
        let queue = PendingRevocationQueue(tokenStore: store)
        let gate = AsyncGate()

        queue.enqueue("rt-older")

        let transport = MockHTTPTransport { req in
            await gate.arriveAndWait()
            return HTTPResponse(statusCode: 200, finalURL: req.url)
        }

        let flushTask = Task {
            await queue.flushIfPresent(config: config, transport: transport)
        }

        await gate.waitUntilArrived()
        // Enqueue a newer token while the older token's revocation is in-flight
        queue.enqueue("rt-newer")
        await gate.release()

        let result = await flushTask.value
        XCTAssertTrue(result)
        // Newer token MUST still be preserved
        XCTAssertEqual(try store.loadPendingRevocationToken(), "rt-newer")
    }
}
