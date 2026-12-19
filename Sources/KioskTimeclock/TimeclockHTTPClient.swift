import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Control-plane HTTP client for enterprise Time & Attendance (T&A) shift verification
/// and optional device bind/unbind endpoints.
///
/// Uses the shell-isolated `HTTPTransport` (never coupled to customer `SessionTag` cancellation).
public struct TimeclockHTTPClient: Sendable {
    private let config: KioskHostConfig.TimeclockConfig
    private let transport: any HTTPTransport
    private let logger: KioskLogger

    public init(
        config: KioskHostConfig.TimeclockConfig,
        transport: any HTTPTransport,
        logger: KioskLogger = KioskLogger(category: "KioskTimeclock.HTTP")
    ) {
        self.config = config
        self.transport = transport
        self.logger = logger
    }

    /// Queries the authoritative T&A `GET /shift/status` endpoint using `accessToken`.
    ///
    /// Strictly parses `"CLOCKED_IN"` or `"CLOCKED_OUT"` — never defaults to `.clockedIn`
    /// on malformed or unknown responses.
    public func fetchShiftStatus(accessToken: String) async throws -> ShiftStatus {
        let request = HTTPRequest(
            url: config.statusEndpointUrl,
            method: "GET",
            headers: [
                "Authorization": "Bearer \(accessToken)",
                "Accept": "application/json"
            ]
        )

        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw KioskTimeclockError.networkUnavailable(reason: "Timeclock transport error")
        }

        if response.statusCode == 401 {
            throw KioskTimeclockError.unauthorized
        }

        guard (200...299).contains(response.statusCode) else {
            throw KioskTimeclockError.httpError(statusCode: response.statusCode)
        }

        return try parseShiftStatus(from: response.body)
    }

    /// Binds an associate & Airship channel to the kiosk on the optional `deviceBindEndpointUrl`.
    /// No-op when `config.deviceBindEndpointUrl == nil`.
    public func bindDevice(
        associateId: String,
        channelId: String,
        kioskId: String,
        accessToken: String
    ) async throws {
        try await sendDeviceBindAction(
            action: "bind",
            associateId: associateId,
            channelId: channelId,
            kioskId: kioskId,
            accessToken: accessToken
        )
    }

    /// Unbinds an associate & Airship channel from the kiosk on the optional `deviceBindEndpointUrl`.
    /// No-op when `config.deviceBindEndpointUrl == nil`.
    public func unbindDevice(
        associateId: String,
        channelId: String,
        kioskId: String,
        accessToken: String
    ) async throws {
        try await sendDeviceBindAction(
            action: "unbind",
            associateId: associateId,
            channelId: channelId,
            kioskId: kioskId,
            accessToken: accessToken
        )
    }

    // MARK: - Private Helpers

    private func sendDeviceBindAction(
        action: String,
        associateId: String,
        channelId: String,
        kioskId: String,
        accessToken: String
    ) async throws {
        guard let endpointURL = config.deviceBindEndpointUrl else {
            return
        }

        let payload: [String: String] = [
            "associateId": associateId,
            "channelId": channelId,
            "kioskId": kioskId,
            "action": action
        ]
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: payload, options: [])
        } catch {
            throw KioskTimeclockError.deviceBindFailed(statusCode: nil)
        }

        var headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        if !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }

        let request = HTTPRequest(
            url: endpointURL,
            method: "POST",
            headers: headers,
            body: body
        )

        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("Device bind request transport failure", metadata: ["action": action])
            throw KioskTimeclockError.deviceBindFailed(statusCode: nil)
        }

        guard (200...299).contains(response.statusCode) else {
            throw KioskTimeclockError.deviceBindFailed(statusCode: response.statusCode)
        }
    }

    private func parseShiftStatus(from data: Data) throws -> ShiftStatus {
        guard !data.isEmpty else {
            throw KioskTimeclockError.invalidResponse(reason: "Empty response body")
        }

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw KioskTimeclockError.invalidResponse(reason: "Malformed JSON payload")
        }

        guard let dictionary = jsonObject as? [String: Any] else {
            throw KioskTimeclockError.invalidResponse(reason: "JSON root is not an object")
        }

        let candidateKeys = ["status", "shiftStatus", "shift_status"]
        var rawStatus: String?
        for key in candidateKeys {
            if let value = dictionary[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    rawStatus = trimmed
                    break
                }
            }
        }

        guard let statusString = rawStatus else {
            throw KioskTimeclockError.invalidResponse(reason: "Missing shift status field")
        }

        guard let status = ShiftStatus(rawValue: statusString.uppercased()) else {
            throw KioskTimeclockError.invalidResponse(reason: "Unknown shift status value")
        }

        return status
    }
}
