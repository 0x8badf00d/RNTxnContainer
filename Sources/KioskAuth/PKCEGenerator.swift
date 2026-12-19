import Foundation
#if canImport(KioskCore)
import KioskCore
#endif

/// RFC 7636 PKCE `S256` challenge bundle paired with an independent CSRF `state` token.
public struct PKCEChallenge: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let codeVerifier: String
    public let codeChallenge: String
    public let codeChallengeMethod: String
    public let state: String

    public init(
        codeVerifier: String,
        codeChallenge: String,
        codeChallengeMethod: String = "S256",
        state: String
    ) {
        self.codeVerifier = codeVerifier
        self.codeChallenge = codeChallenge
        self.codeChallengeMethod = codeChallengeMethod
        self.state = state
    }

    public var description: String {
        "PKCEChallenge(codeChallengeMethod: \(codeChallengeMethod), codeVerifier: [REDACTED], state: [REDACTED])"
    }

    public var debugDescription: String {
        description
    }
}

/// Cryptographically secure RFC 7636 `S256` PKCE & CSRF `state` generator.
public enum PKCEGenerator: Sendable {
    /// Generates a fresh PKCE `S256` challenge and independent CSRF `state` using the system CSPRNG.
    ///
    /// - Parameters:
    ///   - verifierByteCount: Number of random bytes for `codeVerifier` (clamped to `32...96` so the
    ///     unpadded Base64URL encoding is strictly within RFC 7636 §4.1's `43...128` character bounds).
    ///   - stateByteCount: Number of random bytes for `state` (clamped to at least `32` bytes).
    public static func generate(
        verifierByteCount: Int = 32,
        stateByteCount: Int = 32
    ) -> PKCEChallenge {
        let clampedVerifierBytes = min(max(verifierByteCount, 32), 96)
        let clampedStateBytes = max(stateByteCount, 32)

        let codeVerifier = SHA256Hasher.base64URLEncode(randomBytes(count: clampedVerifierBytes))
        let codeChallenge = SHA256Hasher.base64URLEncodedHash(of: codeVerifier)
        let state = SHA256Hasher.base64URLEncode(randomBytes(count: clampedStateBytes))

        return PKCEChallenge(
            codeVerifier: codeVerifier,
            codeChallenge: codeChallenge,
            codeChallengeMethod: "S256",
            state: state
        )
    }

    private static func randomBytes(count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        var index = 0
        while index < count {
            var value = rng.next()
            let remaining = count - index
            let chunk = min(MemoryLayout<UInt64>.size, remaining)
            for _ in 0..<chunk {
                bytes[index] = UInt8(value & 0xff)
                value >>= 8
                index += 1
            }
        }
        return Data(bytes)
    }
}
