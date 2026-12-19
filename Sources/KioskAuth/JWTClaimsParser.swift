import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// Parses JWT payloads from PingFederate `id_token` / `access_token` into `AssociateProfile`
/// without logging or exposing raw tokens.
public enum JWTClaimsParser: Sendable {
    /// Decodes the Base64URL-encoded JSON payload of a 3-segment JWT string.
    public static func decodePayload(from jwt: String) throws -> [String: Any] {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3, !segments[0].isEmpty, !segments[1].isEmpty else {
            throw KioskAuthError.invalidJWT(reason: "Malformed JWT segment count")
        }

        let payloadData = try decodeBase64URL(String(segments[1]))

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: payloadData, options: [])
        } catch {
            throw KioskAuthError.invalidJWT(reason: "JWT payload is not valid JSON")
        }

        guard let dictionary = jsonObject as? [String: Any] else {
            throw KioskAuthError.invalidJWT(reason: "JWT payload is not a JSON object")
        }

        return dictionary
    }

    /// Extracts an `AssociateProfile` from `idToken` (preferred) and/or `accessToken` fallback.
    ///
    /// - If `idToken` is non-nil, it MUST be a valid JWT; an opaque (non-JWT) `accessToken` is
    ///   tolerated when `idToken` is valid.
    /// - If `idToken` is `nil`, `accessToken` MUST be a valid JWT.
    public static func parseAssociateProfile(
        idToken: String?,
        accessToken: String? = nil,
        defaultStoreId: String
    ) throws -> AssociateProfile {
        let idClaims: [String: Any]?
        if let idToken {
            idClaims = try decodePayload(from: idToken)
        } else {
            idClaims = nil
        }

        let accessClaims: [String: Any]?
        if let accessToken, !accessToken.isEmpty {
            if idClaims != nil {
                // Tolerate opaque accessToken when idToken is a valid JWT.
                accessClaims = try? decodePayload(from: accessToken)
            } else {
                accessClaims = try decodePayload(from: accessToken)
            }
        } else if idClaims == nil {
            throw KioskAuthError.invalidJWT(reason: "No JWT provided")
        } else {
            accessClaims = nil
        }

        func firstNonEmptyString(keys: [String]) -> String? {
            for dict in [idClaims, accessClaims].compactMap({ $0 }) {
                for key in keys {
                    if let raw = dict[key] as? String {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return trimmed
                        }
                    }
                }
            }
            return nil
        }

        func firstStringArray(keys: [String]) -> [String] {
            for dict in [idClaims, accessClaims].compactMap({ $0 }) {
                for key in keys {
                    if let array = dict[key] as? [String] {
                        let cleaned = array
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        if !cleaned.isEmpty {
                            return cleaned
                        }
                    } else if let str = dict[key] as? String {
                        let delimiters = CharacterSet(charactersIn: ", ")
                        let cleaned = str
                            .components(separatedBy: delimiters)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        if !cleaned.isEmpty {
                            return cleaned
                        }
                    }
                }
            }
            return []
        }

        guard let associateId = firstNonEmptyString(keys: ["sub", "associateId", "associate_id"]) else {
            throw KioskAuthError.missingRequiredClaim(claim: "sub")
        }

        let displayName: String
        if let explicitName = firstNonEmptyString(keys: ["name", "displayName", "display_name", "preferred_username"]) {
            displayName = explicitName
        } else if let given = firstNonEmptyString(keys: ["given_name"]),
                  let family = firstNonEmptyString(keys: ["family_name"]) {
            displayName = "\(given) \(family)"
        } else {
            displayName = associateId
        }

        let roles = firstStringArray(keys: ["roles", "role", "groups"])
        let permissions = firstStringArray(keys: ["permissions", "permission", "scp", "scope"])

        let resolvedStoreId = firstNonEmptyString(keys: ["store_id", "storeId"])
            ?? defaultStoreId.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !resolvedStoreId.isEmpty else {
            throw KioskAuthError.missingRequiredClaim(claim: "store_id")
        }

        return AssociateProfile(
            associateId: associateId,
            displayName: displayName,
            roles: roles,
            permissions: permissions,
            storeId: resolvedStoreId
        )
    }

    private static func decodeBase64URL(_ input: String) throws -> Data {
        guard input.count % 4 != 1 else {
            throw KioskAuthError.invalidJWT(reason: "Invalid Base64URL length")
        }

        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let padLength = (4 - base64.count % 4) % 4
        if padLength > 0 {
            base64.append(String(repeating: "=", count: padLength))
        }

        guard let data = Data(base64Encoded: base64) else {
            throw KioskAuthError.invalidJWT(reason: "Invalid Base64URL encoding")
        }
        return data
    }
}
