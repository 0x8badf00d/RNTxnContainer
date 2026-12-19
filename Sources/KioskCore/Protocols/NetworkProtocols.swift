import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable, Equatable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var isOneShotBody: Bool

    public init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        isOneShotBody: Bool = false
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.isOneShotBody = isOneShotBody
    }

    public func headerValue(forName name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    public mutating func setHeader(_ value: String, forName name: String) {
        removeHeader(forName: name)
        headers[name] = value
    }

    public mutating func removeHeader(forName name: String) {
        let target = name.lowercased()
        let keysToRemove = headers.keys.filter { $0.lowercased() == target }
        for key in keysToRemove {
            headers.removeValue(forKey: key)
        }
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    public let finalURL: URL

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        body: Data = Data(),
        finalURL: URL
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.finalURL = finalURL
    }

    public func headerValue(forName name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    public func settingHeader(_ value: String, forName name: String) -> HTTPResponse {
        var updated = headers
        let target = name.lowercased()
        for key in updated.keys where key.lowercased() == target {
            updated.removeValue(forKey: key)
        }
        updated[name] = value
        return HTTPResponse(statusCode: statusCode, headers: updated, body: body, finalURL: finalURL)
    }

    public func removingHeader(forName name: String) -> HTTPResponse {
        var updated = headers
        let target = name.lowercased()
        for key in updated.keys where key.lowercased() == target {
            updated.removeValue(forKey: key)
        }
        return HTTPResponse(statusCode: statusCode, headers: updated, body: body, finalURL: finalURL)
    }
}

public protocol HTTPTransport: Sendable {
    /// Executes an HTTP request with zero cookie persistence (`NO_COOKIES`), honoring Swift `Task`
    /// cancellation. Customer transports should surface raw `3xx` responses without auto-following
    /// so `CustomerNetworkPolicyEngine` can strip cross-host auth headers and block unallowlisted hosts.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}
