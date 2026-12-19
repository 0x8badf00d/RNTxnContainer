import Foundation
import XCTest
import KioskCore
@testable import KioskAuth

final class SHA256AndPKCETests: XCTestCase {
    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    func testFIPS180_4_SHA256Vectors() {
        let vectors: [(String, String)] = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (
                "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
                "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
            ),
            (
                "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
                "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
            )
        ]

        for (input, expectedHex) in vectors {
            let inputData = Data(input.utf8)
            XCTAssertEqual(hexString(SHA256Hasher.hash(inputData)), expectedHex)
            XCTAssertEqual(hexString(SHA256Hasher.pureSwiftHash(inputData)), expectedHex)
        }

        // FIPS 180-4 1,000,000 repetitions of 'a'
        let millionAs = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)
        let expectedMillion = "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        XCTAssertEqual(hexString(SHA256Hasher.hash(millionAs)), expectedMillion)
        XCTAssertEqual(hexString(SHA256Hasher.pureSwiftHash(millionAs)), expectedMillion)
    }

    func testRFC7636AppendixBPKCEVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let expectedChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

        let challenge = SHA256Hasher.base64URLEncodedHash(of: verifier)
        XCTAssertEqual(challenge, expectedChallenge)
        XCTAssertEqual(challenge.count, 43)
        XCTAssertFalse(challenge.contains("+"))
        XCTAssertFalse(challenge.contains("/"))
        XCTAssertFalse(challenge.contains("="))
    }

    func testPKCEGeneratorEntropyCharsetAndRedaction() {
        let unreservedCharset = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        var verifiers = Set<String>()
        var states = Set<String>()

        for _ in 0..<64 {
            let pkce = PKCEGenerator.generate()
            XCTAssertEqual(pkce.codeChallengeMethod, "S256")
            XCTAssertGreaterThanOrEqual(pkce.codeVerifier.count, 43)
            XCTAssertLessThanOrEqual(pkce.codeVerifier.count, 128)
            XCTAssertTrue(
                pkce.codeVerifier.unicodeScalars.allSatisfy { unreservedCharset.contains($0) },
                "Verifier contained disallowed character"
            )
            XCTAssertFalse(pkce.codeVerifier.contains("+"))
            XCTAssertFalse(pkce.codeVerifier.contains("/"))
            XCTAssertFalse(pkce.codeVerifier.contains("="))

            XCTAssertEqual(
                pkce.codeChallenge,
                SHA256Hasher.base64URLEncodedHash(of: pkce.codeVerifier)
            )
            XCTAssertEqual(pkce.codeChallenge.count, 43)
            XCTAssertFalse(pkce.state.isEmpty)
            XCTAssertNotEqual(pkce.state, pkce.codeVerifier)
            XCTAssertNotEqual(pkce.state, pkce.codeChallenge)

            // Ensure redaction in description/debugDescription
            XCTAssertFalse(pkce.description.contains(pkce.codeVerifier))
            XCTAssertFalse(pkce.description.contains(pkce.state))

            verifiers.insert(pkce.codeVerifier)
            states.insert(pkce.state)
        }

        XCTAssertEqual(verifiers.count, 64)
        XCTAssertEqual(states.count, 64)
    }
}
