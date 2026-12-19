import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(KioskCore)
import KioskCore
#endif

/// Cross-platform FIPS 180-4 SHA-256 hasher and RFC 4648 §5 Base64URL encoder
/// used for RFC 7636 PKCE `S256` code challenge derivation.
public enum SHA256Hasher: Sendable {
    /// Computes the 32-byte SHA-256 digest of `data`.
    public static func hash(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(CryptoKit.SHA256.hash(data: data))
        #else
        return pureSwiftHash(data)
        #endif
    }

    /// Computes `BASE64URL-ENCODE(SHA256(ASCII/UTF-8(string)))` without `=` padding.
    public static func base64URLEncodedHash(of string: String) -> String {
        base64URLEncode(hash(Data(string.utf8)))
    }

    /// Encodes `data` as unpadded Base64URL (`+` -> `-`, `/` -> `_`, no `=`).
    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Pure-Swift FIPS 180-4 SHA-256 implementation for Linux and cross-platform verification.
    internal static func pureSwiftHash(_ data: Data) -> Data {
        // Initial hash values H^(0) (first 32 bits of fractional parts of square roots of first 8 primes)
        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        // FIPS 180-4 §4.2.2 round constants K[0..63]
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]

        // Pre-processing: padding the message (FIPS 180-4 §5.1.1)
        let messageByteCount = data.count
        let messageBitLength = UInt64(messageByteCount) &* 8

        var padded = [UInt8]()
        let remainder = (messageByteCount + 1) % 64
        let zeroPadCount = remainder <= 56 ? (56 - remainder) : (64 - remainder + 56)
        padded.reserveCapacity(messageByteCount + 1 + zeroPadCount + 8)
        padded.append(contentsOf: data)
        padded.append(0x80)
        if zeroPadCount > 0 {
            padded.append(contentsOf: repeatElement(UInt8(0), count: zeroPadCount))
        }
        // Append 64-bit big-endian bit length
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8((messageBitLength >> shift) & 0xff))
        }

        var w = [UInt32](repeating: 0, count: 64)

        @inline(__always)
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x >> n) | (x << (32 - n))
        }

        // Process message in 512-bit (64-byte) blocks
        var offset = 0
        while offset < padded.count {
            for i in 0..<16 {
                let idx = offset + i * 4
                w[i] = (UInt32(padded[idx]) << 24)
                    | (UInt32(padded[idx + 1]) << 16)
                    | (UInt32(padded[idx + 2]) << 8)
                    | UInt32(padded[idx + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4
            var f = h5
            var g = h6
            var h = h7

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            h5 = h5 &+ f
            h6 = h6 &+ g
            h7 = h7 &+ h

            offset += 64
        }

        var digest = [UInt8]()
        digest.reserveCapacity(32)
        for word in [h0, h1, h2, h3, h4, h5, h6, h7] {
            digest.append(UInt8((word >> 24) & 0xff))
            digest.append(UInt8((word >> 16) & 0xff))
            digest.append(UInt8((word >> 8) & 0xff))
            digest.append(UInt8(word & 0xff))
        }
        return Data(digest)
    }
}
