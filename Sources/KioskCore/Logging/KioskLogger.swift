import Foundation
#if canImport(os)
import os
#endif

public enum KioskLogLevel: Int, Sendable, Equatable, Comparable, CaseIterable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3
    case fault = 4

    public static func < (lhs: KioskLogLevel, rhs: KioskLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        case .fault: return "FAULT"
        }
    }
}

public struct KioskLogEntry: Sendable, Equatable {
    public let level: KioskLogLevel
    public let category: String
    public let message: String
    public let metadata: [String: String]
    public let monotonicMs: Int64?

    public init(
        level: KioskLogLevel,
        category: String,
        message: String,
        metadata: [String: String] = [:],
        monotonicMs: Int64? = nil
    ) {
        self.level = level
        self.category = category
        self.message = message
        self.metadata = metadata
        self.monotonicMs = monotonicMs
    }
}

public typealias KioskLogSink = @Sendable (KioskLogEntry) -> Void

/// PII- and credential-redaction engine used by `KioskLogger` and `KioskMetricDispatcher`.
///
/// Implemented as a 100% pure-Swift, O(1)-stack, linear-time `[UInt8]` scanner with zero
/// regular-expression engine calls and strict UTF-8 scalar-boundary preservation.
public enum KioskRedactor: Sendable {
    public static let redactedMarker = "[REDACTED]"

    private static let redactedBytes: [UInt8] = Array("[REDACTED]".utf8)
    private static let quotedRedactedBytes: [UInt8] = Array("\"[REDACTED]\"".utf8)
    private static let escapedQuotedRedactedBytes: [UInt8] = Array(#"\"[REDACTED]\""#.utf8)
    private static let spaceRedactedBytes: [UInt8] = Array(" [REDACTED]".utf8)
    private static let bearerLowerBytes: [UInt8] = Array("bearer".utf8)
    private static let basicLowerBytes: [UInt8] = Array("basic".utf8)
    private static let digestLowerBytes: [UInt8] = Array("digest".utf8)
    private static let tokenLowerBytes: [UInt8] = Array("token".utf8)

    private struct ByteFlags {
        var hasColon = false
        var hasPercent = false
        var hasEquals = false
        var hasQuote = false
        var hasBackslash = false
        var hasDot = false
        var hasAt = false
        var hasDash = false
        var hasDigit = false
        var hasBearerLetter = false
        var hasLowerE = false
    }

    private struct KeyFlags: OptionSet {
        let rawValue: UInt8
        static let sensitive = KeyFlags(rawValue: 1 << 0)
        static let numeric = KeyFlags(rawValue: 1 << 1)
        static let cookieHeader = KeyFlags(rawValue: 1 << 2)
        static let authHeader = KeyFlags(rawValue: 1 << 3)
        static let lineHeader = KeyFlags(rawValue: 1 << 4)
    }

    private enum PercentStopMode {
        case none
        case cookie
        case standard
        case standardAndStructural
    }

    private struct UnquotedConfig {
        let percentStop: PercentStopMode
        let stopWhitespace: Bool
        let stopNewlineOnly: Bool
        let stopAmp: Bool
        let stopSemi: Bool
        let stopParen: Bool
        let stopBeforeAdjacentSensitiveKey: Bool

        static let bearer = UnquotedConfig(
            percentStop: .standard, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: true, stopSemi: true, stopParen: true, stopBeforeAdjacentSensitiveKey: false
        )
        static let keyEquals = UnquotedConfig(
            percentStop: .standard, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: true, stopSemi: true, stopParen: false, stopBeforeAdjacentSensitiveKey: true
        )
        static let urlEncodedCookie = UnquotedConfig(
            percentStop: .cookie, stopWhitespace: false, stopNewlineOnly: true,
            stopAmp: true, stopSemi: false, stopParen: false, stopBeforeAdjacentSensitiveKey: false
        )
        static let urlEncodedHeader = UnquotedConfig(
            percentStop: .standard, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: true, stopSemi: true, stopParen: true, stopBeforeAdjacentSensitiveKey: false
        )
        static let urlEncodedKeyColon = UnquotedConfig(
            percentStop: .standardAndStructural, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: true, stopSemi: true, stopParen: true, stopBeforeAdjacentSensitiveKey: false
        )
        static let inlineCookie = UnquotedConfig(
            percentStop: .none, stopWhitespace: false, stopNewlineOnly: true,
            stopAmp: false, stopSemi: false, stopParen: false, stopBeforeAdjacentSensitiveKey: false
        )
        static let inlineAuth = UnquotedConfig(
            percentStop: .none, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: false, stopSemi: true, stopParen: true, stopBeforeAdjacentSensitiveKey: true
        )
        static let inlineKeyColon = UnquotedConfig(
            percentStop: .none, stopWhitespace: true, stopNewlineOnly: false,
            stopAmp: false, stopSemi: true, stopParen: true, stopBeforeAdjacentSensitiveKey: true
        )
    }

    /// Returns `true` iff the single quote at `q` is an intra-word apostrophe (`user's`),
    /// a punctuation-bounded possessive (`(user)'s`, `[user]'s`, `{user}'s`, `"user"'s`),
    /// or a decade contraction (`'90s`).
    @inline(__always)
    private static func isSingleQuoteApostrophe(_ bytes: [UInt8], at q: Int) -> Bool {
        let n = bytes.count
        guard q < n else { return false }
        let prev = q > 0 ? bytes[q - 1] : 0
        let afterQ = q + 1
        if q > 0 && (isASCIIAlnum(prev) || prev >= 0x80)
            && afterQ < n && (isASCIILetter(bytes[afterQ]) || bytes[afterQ] >= 0x80)
        {
            return !startsAdjacentKeyOrBearer(bytes, at: afterQ)
        }
        if q > 0
            && (prev == 0x29 || prev == 0x22 || prev == 0x5D || prev == 0x7D) // ')', '"', ']', '}'
            && afterQ < n && (bytes[afterQ] == 0x73 || bytes[afterQ] == 0x53) // 's' or 'S'
            && (afterQ + 1 >= n || !isASCIIWord(bytes[afterQ + 1]))
        {
            return true
        }
        if (q == 0 || (!isASCIIWord(prev) && prev < 0x80 && prev != 0x3D && prev != 0x3A))
            && q + 3 < n
            && isASCIIDigit(bytes[q + 1])
            && isASCIIDigit(bytes[q + 2])
            && (bytes[q + 3] == 0x73 || bytes[q + 3] == 0x53) // 's' or 'S'
            && (q + 4 >= n || !isASCIIWord(bytes[q + 4]))
        {
            return true
        }
        return false
    }

    /// Exact O(1)-space, O(N)-time line-scoped quote state tracker maintained left-to-right
    /// across `bytes` in `redactKeyEquals`, `redactInlineAuthHeaders`, and `redactInlineKeyColon`.
    private struct QuoteTracker {
        var cursor = 0
        var inDoubleQuote = false
        var inSingleQuote = false
        var inEscapedDoubleQuote = false
        var inLevel2EscapedDoubleQuote = false

        mutating func advance(to target: Int, in bytes: [UInt8]) {
            while cursor < target {
                let b = bytes[cursor]
                if b == 0x0A || b == 0x0D { // '\n', '\r' — reset quote state per line
                    inDoubleQuote = false
                    inSingleQuote = false
                    inEscapedDoubleQuote = false
                    inLevel2EscapedDoubleQuote = false
                    cursor += 1
                    continue
                }
                if b == 0x22 { // '"' (not preceded by '\' since '\' runs are consumed below)
                    if !inSingleQuote {
                        if inDoubleQuote {
                            inDoubleQuote = false
                            inEscapedDoubleQuote = false
                            inLevel2EscapedDoubleQuote = false
                        } else if !(cursor > 0 && isASCIIDigit(bytes[cursor - 1])) {
                            // Ignore digit-preceded inch marks (e.g. `width=5"`) when not inside a double-quoted string
                            inDoubleQuote = true
                        }
                    }
                    cursor += 1
                    continue
                }
                if b == 0x27 { // '\''
                    if !inDoubleQuote {
                        if inSingleQuote {
                            if !isSingleQuoteApostrophe(bytes, at: cursor) {
                                inSingleQuote = false
                            }
                        } else {
                            let prev = cursor > 0 ? bytes[cursor - 1] : 0
                            let isWordOrDigitPreceded = cursor > 0 && (isASCIIAlnum(prev) || prev >= 0x80)
                            if !isWordOrDigitPreceded && !isSingleQuoteApostrophe(bytes, at: cursor) {
                                // Ignore intra-word/UTF-8 apostrophes, digit-preceded foot marks (`5'`),
                                // punctuation-bounded possessives (`(user)'s`, `[user]'s`), and decade contractions (`'90s`)
                                inSingleQuote = true
                            }
                        }
                    }
                    cursor += 1
                    continue
                }
                if b == 0x5C { // '\'
                    var endBS = cursor + 1
                    while endBS < target && bytes[endBS] == 0x5C { endBS += 1 }
                    let k = endBS - cursor
                    if endBS < target && bytes[endBS] == 0x22 {
                        if (k & 1) == 0 {
                            if !inSingleQuote {
                                inDoubleQuote.toggle()
                                if !inDoubleQuote {
                                    inEscapedDoubleQuote = false
                                    inLevel2EscapedDoubleQuote = false
                                }
                            }
                        } else if (k & 3) == 1 {
                            if inDoubleQuote || !inSingleQuote {
                                if inEscapedDoubleQuote {
                                    inEscapedDoubleQuote = false
                                    inLevel2EscapedDoubleQuote = false
                                } else if !(cursor > 0 && isASCIIDigit(bytes[cursor - 1])) {
                                    inEscapedDoubleQuote = true
                                }
                            }
                        } else if (k & 7) == 3 {
                            if inEscapedDoubleQuote || (!inDoubleQuote && !inSingleQuote) {
                                if inLevel2EscapedDoubleQuote {
                                    inLevel2EscapedDoubleQuote = false
                                } else if !(cursor > 0 && isASCIIDigit(bytes[cursor - 1])) {
                                    inLevel2EscapedDoubleQuote = true
                                }
                            }
                        }
                        cursor = endBS + 1
                        continue
                    }
                    if endBS < target && bytes[endBS] == 0x27 {
                        if (k & 1) == 0 && !inDoubleQuote {
                            if inSingleQuote {
                                inSingleQuote = false
                            } else {
                                inSingleQuote = true
                            }
                        }
                        cursor = endBS + 1
                        continue
                    }
                    if endBS < target && (bytes[endBS] == 0x6E || bytes[endBS] == 0x72) { // '\n' or '\r' escape
                        if (k & 1) == 1 && inDoubleQuote {
                            inEscapedDoubleQuote = false
                            inLevel2EscapedDoubleQuote = false
                        } else if (k & 3) == 2 && inEscapedDoubleQuote {
                            inLevel2EscapedDoubleQuote = false
                        }
                        cursor = endBS + 1
                        continue
                    }
                    cursor = endBS
                    continue
                }
                cursor += 1
            }
        }
    }

    private enum EscapedScanResult {
        case closed(afterClose: Int)
        case unclosed(skipTo: Int)
    }

    // MARK: - ASCII Byte Predicates (UTF-8 Safe: all return false for bytes >= 0x80)

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    @inline(__always)
    private static func isASCIILetter(_ b: UInt8) -> Bool {
        let lower = b | 0x20
        return lower >= 0x61 && lower <= 0x7A
    }

    @inline(__always)
    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    private static func isASCIIHexDigit(_ b: UInt8) -> Bool {
        isASCIIDigit(b) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    @inline(__always)
    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        isASCIILetter(b) || isASCIIDigit(b)
    }

    @inline(__always)
    private static func isASCIIWord(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == 0x5F // [A-Za-z0-9_]
    }

    @inline(__always)
    private static func isKeyChar(_ b: UInt8) -> Bool {
        isASCIIWord(b) || b == 0x2D // [A-Za-z0-9_-] (also Base64URL)
    }

    @inline(__always)
    private static func isIdentDotHyphen(_ b: UInt8) -> Bool {
        isKeyChar(b) || b == 0x2E // [A-Za-z0-9_.-]
    }

    @inline(__always)
    private static func isAlnumOrHyphen(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == 0x2D // [A-Za-z0-9-]
    }

    @inline(__always)
    private static func isHorizontalSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 // ' ', '\t'
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D) // ' ', '\t', '\n', '\v', '\f', '\r'
    }

    @inline(__always)
    private static func isJSONPostQuotePunct(_ b: UInt8) -> Bool {
        b == 0x2C || b == 0x7D || b == 0x5D // ',', '}', ']'
    }

    @inline(__always)
    private static func isEmailLocal(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x25 || b == 0x2B || b == 0x2D
    }

    @inline(__always)
    private static func isPhoneSep(_ b: UInt8) -> Bool {
        b == 0x2D || b == 0x2E || b == 0x20 || b == 0x09 // '-', '.', ' ', '\t'
    }

    @inline(__always)
    private static func isSensitiveKeyStart(_ b: UInt8) -> Bool {
        switch asciiLower(b) {
        case 0x61, 0x63, 0x65, 0x69, 0x70, 0x72, 0x73, 0x74, 0x78: // a, c, e, i, p, r, s, t, x
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func matchesLiteral(_ bytes: [UInt8], at idx: Int, _ lit: [UInt8]) -> Bool {
        guard idx + lit.count <= bytes.count else { return false }
        for offset in 0..<lit.count where bytes[idx + offset] != lit[offset] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func matchesASCIICaseInsensitive(_ bytes: [UInt8], at idx: Int, _ lowerLit: [UInt8]) -> Bool {
        guard idx + lowerLit.count <= bytes.count else { return false }
        for offset in 0..<lowerLit.count where asciiLower(bytes[idx + offset]) != lowerLit[offset] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func matchesPercentHex(_ bytes: [UInt8], at idx: Int, _ h1Lower: UInt8, _ h2Lower: UInt8) -> Bool {
        idx + 2 < bytes.count
            && bytes[idx] == 0x25
            && asciiLower(bytes[idx + 1]) == h1Lower
            && asciiLower(bytes[idx + 2]) == h2Lower
    }

    /// Returns `true` iff `bytes[(idx - 3)..<idx]` is one of the 11 URL-encoded delimiter triples:
    /// `%3f` (`?`), `%26` (`&`), `%3b` (`;`), `%20` (` `), `%3a` (`:`), `%3d` (`=`),
    /// `%0a` (`\n`), `%0d` (`\r`), `%09` (`\t`), `%22` (`"`), `%27` (`'`), matched case-insensitively.
    @inline(__always)
    private static func isURLEncodedDelimiter(_ bytes: [UInt8], endingAt idx: Int) -> Bool {
        guard idx >= 3, bytes[idx - 3] == 0x25 else { return false }
        let h1 = asciiLower(bytes[idx - 2])
        let h2 = asciiLower(bytes[idx - 1])
        switch (h1, h2) {
        case (0x33, 0x66), // %3f
             (0x32, 0x36), // %26
             (0x33, 0x62), // %3b
             (0x32, 0x30), // %20
             (0x33, 0x61), // %3a
             (0x33, 0x64), // %3d
             (0x30, 0x61), // %0a
             (0x30, 0x64), // %0d
             (0x30, 0x39), // %09
             (0x32, 0x32), // %22
             (0x32, 0x37): // %27
            return true
        default:
            return false
        }
    }

    /// Returns `true` iff `bytes[(idx - 3)..<idx]` is any valid `%XX` two-hex-digit percent escape.
    @inline(__always)
    private static func isPercentEncodedByte(_ bytes: [UInt8], endingAt idx: Int) -> Bool {
        idx >= 3 && bytes[idx - 3] == 0x25 && isASCIIHexDigit(bytes[idx - 2]) && isASCIIHexDigit(bytes[idx - 1])
    }

    @inline(__always)
    private static func isPercentStop(_ bytes: [UInt8], at idx: Int, mode: PercentStopMode) -> Bool {
        guard idx + 2 < bytes.count, bytes[idx] == 0x25 else { return false }
        let h1 = asciiLower(bytes[idx + 1])
        let h2 = asciiLower(bytes[idx + 2])
        switch mode {
        case .none:
            return false
        case .cookie:
            // Stop at %26 (&), %23 (#), %0a (\n), %0d (\r); preserve %3b (;), %20 ( ), %09 (\t)
            return (h1 == 0x32 && (h2 == 0x36 || h2 == 0x33))
                || (h1 == 0x30 && (h2 == 0x61 || h2 == 0x64))
        case .standard:
            // Stop at %26 (&), %23 (#), %20 ( ), %09 (\t), %3b (;), %0a (\n), %0d (\r)
            return (h1 == 0x32 && (h2 == 0x36 || h2 == 0x33 || h2 == 0x30))
                || (h1 == 0x30 && (h2 == 0x61 || h2 == 0x64 || h2 == 0x39))
                || (h1 == 0x33 && h2 == 0x62)
        case .standardAndStructural:
            // Standard percent stops plus URL-encoded structural terminators (%2c, %7d, %5d, %29)
            return (h1 == 0x32 && (h2 == 0x36 || h2 == 0x33 || h2 == 0x30 || h2 == 0x63 || h2 == 0x39))
                || (h1 == 0x30 && (h2 == 0x61 || h2 == 0x64 || h2 == 0x39))
                || (h1 == 0x33 && h2 == 0x62)
                || (h1 == 0x37 && h2 == 0x64)
                || (h1 == 0x35 && h2 == 0x64)
        }
    }

    @inline(__always)
    private static func consumeURLEncodedWhitespace(_ bytes: [UInt8], from start: Int) -> Int {
        var i = start
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x2B {
                i += 1
            } else if b == 0x25, i + 2 < n {
                let h1 = asciiLower(bytes[i + 1])
                let h2 = asciiLower(bytes[i + 2])
                if (h1 == 0x32 && h2 == 0x30) || (h1 == 0x30 && h2 == 0x39) {
                    i += 3
                } else {
                    break
                }
            } else {
                break
            }
        }
        return i
    }

    @inline(__always)
    private static func countPrecedingBackslashes(_ bytes: [UInt8], before idx: Int) -> Int {
        var count = 0
        var p = idx - 1
        while p >= 0 && bytes[p] == 0x5C {
            count += 1
            p -= 1
        }
        return count
    }

    private static func scanByteFlags(_ bytes: [UInt8]) -> ByteFlags {
        var flags = ByteFlags()
        for b in bytes {
            switch b {
            case 0x3A: flags.hasColon = true
            case 0x25: flags.hasPercent = true
            case 0x3D: flags.hasEquals = true
            case 0x22: flags.hasQuote = true
            case 0x5C: flags.hasBackslash = true
            case 0x2E: flags.hasDot = true
            case 0x40: flags.hasAt = true
            case 0x2D: flags.hasDash = true
            case 0x30...0x39: flags.hasDigit = true
            case 0x42, 0x62: flags.hasBearerLetter = true
            case 0x65: flags.hasLowerE = true
            default: break
            }
        }
        return flags
    }

    // MARK: - Zero-Allocation Exact Sensitive Key Classifier

    @inline(__always)
    private static func eqWord(_ bytes: [UInt8], _ pos: Int, _ end: Int, _ lit: StaticString) -> Int? {
        let len = lit.utf8CodeUnitCount
        guard pos + len <= end else { return nil }
        return lit.withUTF8Buffer { buf in
            for j in 0..<len where asciiLower(bytes[pos + j]) != buf[j] {
                return nil
            }
            return pos + len
        }
    }

    @inline(__always)
    private static func match1(_ bytes: [UInt8], _ start: Int, _ end: Int, _ w1: StaticString) -> Bool {
        eqWord(bytes, start, end, w1) == end
    }

    @inline(__always)
    private static func match2(
        _ bytes: [UInt8],
        _ start: Int,
        _ end: Int,
        _ w1: StaticString,
        _ w2: StaticString,
        requireHyphen: Bool = false
    ) -> Bool {
        guard let p1 = eqWord(bytes, start, end, w1) else { return false }
        var p = p1
        if requireHyphen {
            guard p < end, bytes[p] == 0x2D else { return false }
            p += 1
        } else if p < end && (bytes[p] == 0x5F || bytes[p] == 0x2D) {
            p += 1
        }
        return eqWord(bytes, p, end, w2) == end
    }

    @inline(__always)
    private static func match3(
        _ bytes: [UInt8],
        _ start: Int,
        _ end: Int,
        _ w1: StaticString,
        _ w2: StaticString,
        _ w3: StaticString,
        requireHyphens: Bool = false
    ) -> Bool {
        guard let p1 = eqWord(bytes, start, end, w1) else { return false }
        var p = p1
        if requireHyphens {
            guard p < end, bytes[p] == 0x2D else { return false }
            p += 1
        } else if p < end && (bytes[p] == 0x5F || bytes[p] == 0x2D) {
            p += 1
        }
        guard let p2 = eqWord(bytes, p, end, w2) else { return false }
        p = p2
        if requireHyphens {
            guard p < end, bytes[p] == 0x2D else { return false }
            p += 1
        } else if p < end && (bytes[p] == 0x5F || bytes[p] == 0x2D) {
            p += 1
        }
        return eqWord(bytes, p, end, w3) == end
    }

    private static func classifyKey(_ bytes: [UInt8], _ start: Int, _ end: Int) -> KeyFlags {
        let len = end - start
        guard len >= 3 && len <= 24 else { return [] }
        switch asciiLower(bytes[start]) {
        case 0x61: // 'a'
            if match1(bytes, start, end, "authorization") {
                return [.sensitive, .authHeader, .lineHeader]
            }
            if match2(bytes, start, end, "access", "token") {
                return [.sensitive]
            }
            if match2(bytes, start, end, "authorization", "code") || match2(bytes, start, end, "auth", "code") {
                return [.sensitive, .numeric]
            }
            if match2(bytes, start, end, "api", "key", requireHyphen: true) {
                return [.sensitive, .authHeader, .lineHeader]
            }
            if match2(bytes, start, end, "api", "key") {
                return [.sensitive]
            }
            return []

        case 0x63: // 'c'
            if match1(bytes, start, end, "cookie") {
                return [.sensitive, .cookieHeader, .lineHeader]
            }
            if match1(bytes, start, end, "code")
                || match1(bytes, start, end, "cvv")
                || match1(bytes, start, end, "cvv2")
                || match1(bytes, start, end, "cvc")
                || match2(bytes, start, end, "card", "number")
            {
                return [.sensitive, .numeric]
            }
            if match2(bytes, start, end, "code", "verifier")
                || match2(bytes, start, end, "client", "secret")
                || match2(bytes, start, end, "credit", "card")
            {
                return [.sensitive]
            }
            return []

        case 0x65: // 'e'
            if match1(bytes, start, end, "email") || match2(bytes, start, end, "email", "address") {
                return [.sensitive]
            }
            return []

        case 0x69: // 'i'
            if match2(bytes, start, end, "id", "token") {
                return [.sensitive]
            }
            return []

        case 0x70: // 'p'
            if match2(bytes, start, end, "proxy", "authorization", requireHyphen: true) {
                return [.sensitive, .authHeader, .lineHeader]
            }
            if match1(bytes, start, end, "pin")
                || match1(bytes, start, end, "pan")
                || match1(bytes, start, end, "passcode")
                || match1(bytes, start, end, "phone")
                || match2(bytes, start, end, "phone", "number")
            {
                return [.sensitive, .numeric]
            }
            if match1(bytes, start, end, "password")
                || match1(bytes, start, end, "passwd")
                || match2(bytes, start, end, "proxy", "authorization")
                || match3(bytes, start, end, "pending", "revocation", "token")
            {
                return [.sensitive]
            }
            return []

        case 0x72: // 'r'
            if match2(bytes, start, end, "refresh", "token") {
                return [.sensitive]
            }
            return []

        case 0x73: // 's'
            if match2(bytes, start, end, "set", "cookie", requireHyphen: true) {
                return [.sensitive, .cookieHeader, .lineHeader]
            }
            if match1(bytes, start, end, "ssn")
                || match2(bytes, start, end, "security", "code")
                || match3(bytes, start, end, "social", "security", "number")
            {
                return [.sensitive, .numeric]
            }
            if match1(bytes, start, end, "secret") || match2(bytes, start, end, "set", "cookie") {
                return [.sensitive]
            }
            return []

        case 0x74: // 't'
            if match1(bytes, start, end, "token") {
                return [.sensitive]
            }
            return []

        case 0x78: // 'x'
            if match3(bytes, start, end, "x", "api", "key", requireHyphens: true) {
                return [.sensitive, .authHeader, .lineHeader]
            }
            if match3(bytes, start, end, "x", "api", "key") || match3(bytes, start, end, "x", "auth", "token") {
                return [.sensitive]
            }
            return []

        default:
            return []
        }
    }

    // MARK: - Shared O(1)-Stack Value Scanners

    /// Skips optional ASCII JSON whitespace and (when `allowEscaped` is true) Level-1/Level-2 escaped `\n`, `\r`, `\t` / `\\n`, `\\r`, `\\t`.
    @inline(__always)
    private static func skipJSONWhitespace(_ bytes: [UInt8], from start: Int, allowEscaped: Bool) -> Int {
        var p = start
        let n = bytes.count
        while p < n {
            let b = bytes[p]
            if isASCIIWhitespace(b) {
                p += 1
            } else if allowEscaped && b == 0x5C && p + 1 < n {
                let next = bytes[p + 1]
                if next == 0x6E || next == 0x72 || next == 0x74 {
                    p += 2
                } else if next == 0x5C && p + 2 < n {
                    let next2 = bytes[p + 2]
                    if next2 == 0x6E || next2 == 0x72 || next2 == 0x74 {
                        p += 3
                    } else {
                        break
                    }
                } else {
                    break
                }
            } else {
                break
            }
        }
        return p
    }

    private enum ClosingQuoteKind {
        case doubleQuote        // '"'
        case singleQuote        // '\''
        case escapedDoubleQuote // '\"'
        case level2EscapedQuote // '\\\"'
    }

    @inline(__always)
    private static func precedingKeySep(_ bytes: [UInt8], before quoteIdx: Int, floor: Int) -> UInt8? {
        var k = quoteIdx - 1
        while k >= floor && isHorizontalSpace(bytes[k]) { k -= 1 }
        guard k >= floor else { return nil }
        let sep = bytes[k]
        if sep == 0x3A { return sep } // ':'
        if sep == 0x3D { // '=' — exclude Base64 '==' double padding
            if k > floor && bytes[k - 1] == 0x3D { return nil }
            return sep
        }
        return nil
    }

    @inline(__always)
    private static func isPrecededByStandaloneOpenDelimiter(_ bytes: [UInt8], before quoteIdx: Int) -> Bool {
        guard quoteIdx > 0 else { return false }
        let prev = bytes[quoteIdx - 1]
        if isASCIIWhitespace(prev)
            || prev == 0x2C // ','
            || prev == 0x7B // '{'
            || prev == 0x5B // '['
            || prev == 0x28 // '('
            || prev == 0x3B // ';'
            || prev == 0x26 // '&'
            || prev == 0x3A // ':'
        {
            return true
        }
        return isEscapedWhitespaceBoundary(bytes, endingAt: quoteIdx)
    }

    /// Scans forward from `start` on the current line/string to check whether a matching closing quote
    /// of `kind` appears before a line break or a subsequent `key=Q`/`key: Q`/standalone opening quote.
    /// Because every lookahead stops at the first matching quote of `kind` (with max lookahead depth 2),
    /// each inter-quote span is visited at most 3 times across the input (provably amortized O(N) total time, O(1) stack).
    private static func hasClosingQuoteBeforeFieldOrLineEnd(
        _ bytes: [UInt8],
        from start: Int,
        kind: ClosingQuoteKind,
        lookaheadDepth: Int = 0
    ) -> Bool {
        let n = bytes.count
        switch kind {
        case .doubleQuote, .singleQuote:
            let quote: UInt8 = (kind == .doubleQuote) ? 0x22 : 0x27
            var q = start
            while q < n {
                let b = bytes[q]
                if b == 0x0A || b == 0x0D { return false }
                if b == quote {
                    if kind == .singleQuote && isSingleQuoteApostrophe(bytes, at: q) {
                        q += 1
                        continue
                    }
                    let afterQ = q + 1
                    let isTrailingBoundary = afterQ >= n
                        || isASCIIWhitespace(bytes[afterQ])
                        || isJSONPostQuotePunct(bytes[afterQ])
                        || bytes[afterQ] == 0x29 // ')'
                        || bytes[afterQ] == 0x3B // ';'
                        || bytes[afterQ] == 0x26 // '&'
                    if q == start {
                        return isTrailingBoundary
                    }
                    if precedingKeySep(bytes, before: q, floor: start) != nil {
                        if lookaheadDepth > 0 {
                            return false
                        }
                        if afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D {
                            if hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 1) {
                                return false
                            }
                        }
                        return true
                    }
                    if isPrecededByStandaloneOpenDelimiter(bytes, before: q) {
                        if lookaheadDepth > 0 {
                            var hasNonWS = false
                            var scan = start
                            while scan < q {
                                if !isASCIIWhitespace(bytes[scan]) {
                                    hasNonWS = true
                                    break
                                }
                                scan += 1
                            }
                            guard !hasNonWS && isTrailingBoundary else { return false }
                            if lookaheadDepth == 1
                                && afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D
                                && hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 2)
                            {
                                return false
                            }
                            return true
                        }
                        if afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D {
                            if hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 1) {
                                return false
                            }
                        }
                        return true
                    }
                    return true
                }
                if b == 0x5C {
                    if q + 1 < n {
                        q += (bytes[q + 1] < 0x80) ? 2 : 1
                    } else {
                        return false
                    }
                } else {
                    q += 1
                }
            }
            return false

        case .escapedDoubleQuote, .level2EscapedQuote:
            let isLevel2 = (kind == .level2EscapedQuote)
            var q = start
            while q < n {
                let b = bytes[q]
                if b == 0x0A || b == 0x0D || b == 0x22 { return false }
                if b == 0x5C {
                    var j = q + 1
                    while j < n && bytes[j] == 0x5C { j += 1 }
                    let k = j - q
                    if j < n && bytes[j] == 0x22 {
                        let isMatch: Bool
                        let isOuterStop: Bool
                        if isLevel2 {
                            isMatch = (k & 7) == 3
                            isOuterStop = (k & 1) == 0 || (k & 3) == 1
                        } else {
                            isMatch = (k & 3) == 1
                            isOuterStop = (k & 1) == 0
                        }
                        if isOuterStop { return false }
                        if isMatch {
                            let afterQ = j + 1
                            let nextNonWS = skipJSONWhitespace(bytes, from: afterQ, allowEscaped: true)
                            let isTrailingBoundary = nextNonWS >= n
                                || nextNonWS > afterQ
                                || isJSONPostQuotePunct(bytes[afterQ])
                                || bytes[afterQ] == 0x22
                                || (isLevel2 && bytes[afterQ] == 0x5C && afterQ + 1 < n && bytes[afterQ + 1] == 0x22)
                                || bytes[afterQ] == 0x29
                                || bytes[afterQ] == 0x3B
                                || bytes[afterQ] == 0x26
                            if q == start {
                                return isTrailingBoundary
                            }
                            if precedingKeySep(bytes, before: q, floor: start) != nil {
                                if lookaheadDepth > 0 {
                                    return false
                                }
                                if afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D && bytes[afterQ] != 0x22 {
                                    if hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 1) {
                                        return false
                                    }
                                }
                                return true
                            }
                            if isPrecededByStandaloneOpenDelimiter(bytes, before: q) {
                                if lookaheadDepth > 0 {
                                    let wsEnd = skipJSONWhitespace(bytes, from: start, allowEscaped: true)
                                    guard wsEnd >= q && isTrailingBoundary else { return false }
                                    if lookaheadDepth == 1
                                        && afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D && bytes[afterQ] != 0x22
                                        && hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 2)
                                    {
                                        return false
                                    }
                                    return true
                                }
                                if afterQ < n && bytes[afterQ] != 0x0A && bytes[afterQ] != 0x0D && bytes[afterQ] != 0x22 {
                                    if hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: afterQ, kind: kind, lookaheadDepth: 1) {
                                        return false
                                    }
                                }
                                return true
                            }
                            return true
                        }
                        q = j + 1
                        continue
                    }
                    if j < n && (bytes[j] == 0x6E || bytes[j] == 0x72) {
                        if (!isLevel2 && (k & 1) == 1) || (isLevel2 && (k & 3) == 2) {
                            return false
                        }
                        q = j + 1
                        continue
                    }
                    q = j
                    continue
                }
                q += 1
            }
            return false
        }
    }

    /// When `QuoteTracker` reports we are already inside a matching quote, returns `true` iff the bytes
    /// following the quote at `after` represent a real closing-quote boundary (EOF, newline, JSON
    /// structural punctuation, or a subsequent `key=Q` field) rather than a new opening quote of a
    /// space/punctuation-prefixed secret after inverted quote parity.
    private static func isClosingQuoteFollow(
        _ bytes: [UInt8],
        after: Int,
        kind: ClosingQuoteKind
    ) -> Bool {
        let n = bytes.count
        if after >= n { return true }
        let allowEscaped = (kind == .escapedDoubleQuote || kind == .level2EscapedQuote)
        if !allowEscaped && (bytes[after] == 0x0A || bytes[after] == 0x0D) {
            return true
        }
        let p: Int
        if allowEscaped {
            p = skipJSONWhitespace(bytes, from: after, allowEscaped: true)
        } else {
            var idx = after
            while idx < n && isHorizontalSpace(bytes[idx]) { idx += 1 }
            p = idx
        }
        if p >= n { return true }
        let b = bytes[p]
        if !allowEscaped && (b == 0x0A || b == 0x0D) { return true }
        if allowEscaped && b == 0x22 { return true } // outer JSON closing '"'

        if isJSONPostQuotePunct(b) || b == 0x29 || b == 0x3B || b == 0x26 {
            let nextIdx = p + 1
            if nextIdx >= n { return true }
            let next = bytes[nextIdx]
            if !allowEscaped && (next == 0x0A || next == 0x0D) { return true }
            if allowEscaped && next == 0x22 { return true }
            return !hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: nextIdx, kind: kind)
        }

        if p > after {
            return !hasClosingQuoteBeforeFieldOrLineEnd(bytes, from: p, kind: kind)
        }
        return false
    }

    /// Returns `true` iff `bytes[..<pos]` ends with a JSON-escaped whitespace sequence (`\n`, `\r`, `\t`),
    /// allowing sensitive keys immediately after escaped line breaks (e.g. `msg=\"unclosed\npassword=...`)
    /// to satisfy the word-start boundary check in O(1) time.
    @inline(__always)
    private static func isEscapedWhitespaceBoundary(_ bytes: [UInt8], endingAt pos: Int) -> Bool {
        guard pos >= 2 else { return false }
        let prev = bytes[pos - 1]
        guard prev == 0x6E || prev == 0x72 || prev == 0x74 else { return false } // 'n', 'r', 't'
        return bytes[pos - 2] == 0x5C // '\'
    }

    /// Returns `true` iff `bytes[idx..<(idx + 3)]` is a URL-encoded structural terminator:
    /// `%2c` (`,`), `%7d` (`}`), `%5d` (`]`), or `%29` (`)`), matched case-insensitively.
    @inline(__always)
    private static func isPercentStructuralTerminator(_ bytes: [UInt8], at idx: Int) -> Bool {
        guard idx + 2 < bytes.count, bytes[idx] == 0x25 else { return false }
        let h1 = asciiLower(bytes[idx + 1])
        let h2 = asciiLower(bytes[idx + 2])
        return (h1 == 0x32 && (h2 == 0x63 || h2 == 0x39)) // %2c (','), %29 (')')
            || (h1 == 0x37 && h2 == 0x64)                  // %7d ('}')
            || (h1 == 0x35 && h2 == 0x64)                  // %5d (']')
    }

    /// Returns `true` iff `bytes[valIdx...]` begins a real value after `=` or `%3D` rather than
    /// trailing Base64 padding (`=` / `==` / `%3D` / `%3D%3D`) followed by EOF, whitespace,
    /// closing quotes, URL delimiters, or structural terminators.
    @inline(__always)
    private static func isNonBase64PaddingValueStart(_ bytes: [UInt8], at valIdx: Int) -> Bool {
        let n = bytes.count
        guard valIdx < n else { return false }
        let next = bytes[valIdx]
        if next == 0x3D // '='
            || isASCIIWhitespace(next)
            || next == 0x2C // ','
            || next == 0x7D // '}'
            || next == 0x5D // ']'
            || next == 0x3B // ';'
            || next == 0x26 // '&'
            || next == 0x29 // ')'
        {
            return false
        }
        if next == 0x25 { // '%'
            if matchesPercentHex(bytes, at: valIdx, 0x33, 0x64) // '%3D'
                || isPercentStop(bytes, at: valIdx, mode: .standard)
                || isPercentStructuralTerminator(bytes, at: valIdx)
            {
                return false
            }
            if matchesPercentHex(bytes, at: valIdx, 0x32, 0x32) // '%22' ('"')
                || matchesPercentHex(bytes, at: valIdx, 0x32, 0x37) // '%27' ('\'')
            {
                let afterIdx = valIdx + 3
                if afterIdx >= n { return false }
                let after = bytes[afterIdx]
                if isASCIIWhitespace(after)
                    || isJSONPostQuotePunct(after)
                    || after == 0x29 // ')'
                    || after == 0x3B // ';'
                    || after == 0x26 // '&'
                    || isPercentStop(bytes, at: afterIdx, mode: .standard)
                    || isPercentStructuralTerminator(bytes, at: afterIdx)
                {
                    return false
                }
            }
            return true
        }
        if next == 0x22 || next == 0x27 { // '"' or '\''
            guard valIdx + 1 < n else { return false }
            let after = bytes[valIdx + 1]
            if isASCIIWhitespace(after)
                || isJSONPostQuotePunct(after)
                || after == 0x29
                || after == 0x3B
                || after == 0x26
            {
                return false
            }
            return true
        }
        if next == 0x5C { // '\'
            if valIdx + 1 < n && bytes[valIdx + 1] == 0x22 { // '\"'
                let after = skipJSONWhitespace(bytes, from: valIdx + 2, allowEscaped: true)
                if after >= n
                    || after > valIdx + 2
                    || isJSONPostQuotePunct(bytes[after])
                    || bytes[after] == 0x29
                    || bytes[after] == 0x22
                    || bytes[after] == 0x3B
                    || bytes[after] == 0x26
                {
                    return false
                }
                return true
            }
            if valIdx + 3 < n
                && bytes[valIdx + 1] == 0x5C
                && bytes[valIdx + 2] == 0x5C
                && bytes[valIdx + 3] == 0x22
            { // '\\\"'
                let after = skipJSONWhitespace(bytes, from: valIdx + 4, allowEscaped: true)
                if after >= n
                    || after > valIdx + 4
                    || isJSONPostQuotePunct(bytes[after])
                    || bytes[after] == 0x29
                    || bytes[after] == 0x22
                    || bytes[after] == 0x5C
                    || bytes[after] == 0x3B
                    || bytes[after] == 0x26
                {
                    return false
                }
                return true
            }
            return false
        }
        return true
    }

    /// Returns `true` iff `bytes[idx...]` begins an adjacent `key=value`, `key%3D`, `key:`, `key%3A` pair
    /// (sensitive or non-sensitive) or `Bearer ` token, preventing multi-pass idempotency drift after
    /// quoted values are replaced with unquoted `[REDACTED]` while still collapsing spoofed `[REDACTED]LEAK`
    /// and Base64-padded `[REDACTED]SECRET==` / `%3D` suffixes.
    @inline(__always)
    private static func startsAdjacentKeyOrBearer(_ bytes: [UInt8], at idx: Int) -> Bool {
        let n = bytes.count
        guard idx < n else { return false }
        let first = bytes[idx]
        if (first == 0x42 || first == 0x62)
            && matchesASCIICaseInsensitive(bytes, at: idx, bearerLowerBytes)
            && consumeURLEncodedWhitespace(bytes, from: idx + 6) > idx + 6
        {
            return true
        }
        guard isASCIILetter(first) || first == 0x5F else { return false }
        var keyEnd = idx + 1
        let keyLimit = min(n, idx + 256)
        while keyEnd < keyLimit && isIdentDotHyphen(bytes[keyEnd]) { keyEnd += 1 }
        var p = keyEnd
        while p < n && isHorizontalSpace(bytes[p]) { p += 1 }
        if p < n {
            if bytes[p] == 0x3D { // '=' — reject trailing Base64 '=' / '==' padding
                if isNonBase64PaddingValueStart(bytes, at: p + 1) {
                    return true
                }
                return p + 1 < n
                    && (bytes[p + 1] == 0x22 || bytes[p + 1] == 0x27)
                    && classifyKey(bytes, idx, keyEnd).contains(.sensitive)
            }
            if bytes[p] == 0x3A { // ':'
                return true
            }
        }
        if p == keyEnd {
            if matchesPercentHex(bytes, at: keyEnd, 0x33, 0x64) { // '%3D'
                return isNonBase64PaddingValueStart(bytes, at: keyEnd + 3)
            }
            if matchesPercentHex(bytes, at: keyEnd, 0x33, 0x61) { // '%3A'
                return true
            }
        }
        return false
    }

    /// Scans an unquoted value starting at `start` using exact `k mod 4` JSON backslash parity
    /// and atomic `[REDACTED]` consumption. Runs in O(1) stack and strict O(N) time.
    private static func scanUnquotedValue(_ bytes: [UInt8], from start: Int, _ cfg: UnquotedConfig) -> Int {
        var i = start
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b == 0x5B { // '['
                if matchesLiteral(bytes, at: i, redactedBytes) {
                    i += 10
                    if cfg.stopBeforeAdjacentSensitiveKey && startsAdjacentKeyOrBearer(bytes, at: i) {
                        break
                    }
                    if i < n && bytes[i] == 0x5C {
                        let escIdx: Int?
                        if i + 1 < n && (bytes[i + 1] == 0x6E || bytes[i + 1] == 0x72 || bytes[i + 1] == 0x74) {
                            escIdx = i + 1
                        } else if i + 2 < n && bytes[i + 1] == 0x5C
                            && (bytes[i + 2] == 0x6E || bytes[i + 2] == 0x72 || bytes[i + 2] == 0x74)
                        {
                            escIdx = i + 2
                        } else {
                            escIdx = nil
                        }
                        if let escIdx {
                            let esc = bytes[escIdx]
                            if (cfg.stopWhitespace && (esc == 0x6E || esc == 0x72 || esc == 0x74))
                                || (cfg.stopNewlineOnly && (esc == 0x6E || esc == 0x72))
                            {
                                break
                            }
                        }
                    }
                } else {
                    i += 1
                }
                continue
            }
            if b == 0x5D { break } // ']'
            if b == 0x5C { // '\'
                var j = i + 1
                while j < n && bytes[j] == 0x5C { j += 1 }
                let k = j - i
                if j < n && bytes[j] == 0x22 { // '"'
                    switch k & 3 {
                    case 0, 2:
                        return j // Outer JSON closing ": consume all k backslashes, stop before "
                    case 1:
                        let after = skipJSONWhitespace(bytes, from: j + 1, allowEscaped: true)
                        if after == n
                            || (cfg.stopWhitespace && after > j + 1)
                            || isJSONPostQuotePunct(bytes[after])
                            || bytes[after] == 0x22
                        {
                            return j - 1 // Inner JSON closing \": consume k-1 backslashes, stop before \"
                        }
                        i = j + 1 // Level-1 embedded \" (or \\\\\"): consume k backslashes + ", continue
                        continue
                    default:
                        if cfg.stopWhitespace && (k & 7) == 3 {
                            let after = skipJSONWhitespace(bytes, from: j + 1, allowEscaped: true)
                            if after > j + 1 {
                                return j - 3 // Level-2 closing \\\": consume k-3 backslashes, stop before \\\"
                            }
                        }
                        i = j + 1 // Escaped inner quote \\\": consume k backslashes + ", continue
                        continue
                    }
                } else {
                    i = j
                    continue
                }
            }
            if b == 0x25 && cfg.percentStop != .none {
                if isPercentStop(bytes, at: i, mode: cfg.percentStop) { break }
                i += 1
                continue
            }
            if b == 0x2C || b == 0x7D || b == 0x22 || b == 0x27 { break } // ',', '}', '"', '\''
            if cfg.stopWhitespace && isASCIIWhitespace(b) { break }
            if cfg.stopNewlineOnly && (b == 0x0A || b == 0x0D) { break }
            if cfg.stopAmp && b == 0x26 { break }
            if cfg.stopSemi && b == 0x3B { break }
            if cfg.stopParen && b == 0x29 { break }
            i += 1
        }
        return i
    }

    /// Scans a standard quoted string (`"..."` or `'...'`) starting at `quoteStart`.
    /// Preserves UTF-8 scalar boundaries by checking `bytes[q + 1] < 0x80` after `\`.
    private static func scanQuotedValue(_ bytes: [UInt8], from quoteStart: Int, quote: UInt8) -> Int? {
        var q = quoteStart + 1
        let n = bytes.count
        while q < n {
            let b = bytes[q]
            if b == quote {
                if quote == 0x27 && isSingleQuoteApostrophe(bytes, at: q) {
                    q += 1
                    continue
                }
                return q
            }
            if b == 0x5C {
                if q + 1 < n {
                    q += (bytes[q + 1] < 0x80) ? 2 : 1
                } else {
                    return nil
                }
            } else {
                q += 1
            }
        }
        return nil
    }

    /// Scans a nested escaped JSON string value starting at `openSlash` (where `bytes[openSlash..<openSlash+2] == '\"'`)
    /// using exact `k mod 4` backslash parity.
    private static func scanEscapedJSONStringValue(_ bytes: [UInt8], from openSlash: Int) -> EscapedScanResult {
        var q = openSlash + 2
        let n = bytes.count
        while q < n {
            let b = bytes[q]
            if b == 0x22 {
                return .unclosed(skipTo: q + 1)
            }
            if b == 0x5C {
                var j = q + 1
                while j < n && bytes[j] == 0x5C { j += 1 }
                let k = j - q
                if j < n && bytes[j] == 0x22 {
                    switch k & 3 {
                    case 0, 2:
                        return .unclosed(skipTo: j + 1)
                    case 1:
                        return .closed(afterClose: j + 1)
                    default:
                        q = j + 1
                        continue
                    }
                } else {
                    q = j
                    continue
                }
            }
            q += 1
        }
        return .unclosed(skipTo: n)
    }

    /// Scans a Level-2 triple-escaped quoted string value starting at `openStart` (where `bytes[openStart..<openStart+4] == '\\\"'`)
    /// using exact `k mod 8` backslash parity (`k & 7 == 3` closes; `k & 7 == 7` is an embedded quote;
    /// `k & 1 == 0` or `k & 3 == 1` terminates the enclosing outer/inner JSON string).
    private static func scanLevel2EscapedQuotedValue(_ bytes: [UInt8], from openStart: Int) -> EscapedScanResult {
        var q = openStart + 4
        let n = bytes.count
        while q < n {
            let b = bytes[q]
            if b == 0x22 {
                return .unclosed(skipTo: q + 1)
            }
            if b == 0x5C {
                var j = q + 1
                while j < n && bytes[j] == 0x5C { j += 1 }
                let k = j - q
                if j < n && bytes[j] == 0x22 {
                    if (k & 1) == 0 {
                        return .unclosed(skipTo: j + 1)
                    } else if (k & 3) == 1 {
                        return .unclosed(skipTo: j + 1)
                    } else if (k & 7) == 3 {
                        return .closed(afterClose: j + 1)
                    } else {
                        q = j + 1
                        continue
                    }
                } else {
                    q = j
                    continue
                }
            }
            q += 1
        }
        return .unclosed(skipTo: n)
    }

    /// Scans a JSON number `-?\d+(?:\.\d+)?` starting at `start`.
    private static func scanJSONNumber(_ bytes: [UInt8], from start: Int) -> Int? {
        let n = bytes.count
        var p = start
        if p < n && bytes[p] == 0x2D { p += 1 }
        let intStart = p
        while p < n && isASCIIDigit(bytes[p]) { p += 1 }
        guard p > intStart else { return nil }
        if p < n && bytes[p] == 0x2E {
            var q = p + 1
            while q < n && isASCIIDigit(bytes[q]) { q += 1 }
            if q > p + 1 { p = q }
        }
        return p
    }

    /// Matches optional case-insensitive auth scheme (`Basic|Bearer|Digest|Token`) + 1+ separator bytes.
    private static func consumeOptionalAuthScheme(_ bytes: [UInt8], from start: Int, urlEncoded: Bool) -> Int? {
        let schemeLen: Int
        if matchesASCIICaseInsensitive(bytes, at: start, basicLowerBytes) {
            schemeLen = 5
        } else if matchesASCIICaseInsensitive(bytes, at: start, bearerLowerBytes) {
            schemeLen = 6
        } else if matchesASCIICaseInsensitive(bytes, at: start, digestLowerBytes) {
            schemeLen = 6
        } else if matchesASCIICaseInsensitive(bytes, at: start, tokenLowerBytes) {
            schemeLen = 5
        } else {
            return nil
        }
        let afterScheme = start + schemeLen
        let sepEnd: Int
        if urlEncoded {
            sepEnd = consumeURLEncodedWhitespace(bytes, from: afterScheme)
        } else {
            var p = afterScheme
            while p < bytes.count && isHorizontalSpace(bytes[p]) { p += 1 }
            sepEnd = p
        }
        return sepEnd > afterScheme ? sepEnd : nil
    }

    /// Returns `true` iff `bytes[end...]` continues a dot-separated token chain (`.<keyChar>` or `.[REDACTED]`).
    @inline(__always)
    private static func hasContinuingDotChain(_ bytes: [UInt8], at end: Int) -> Bool {
        let n = bytes.count
        guard end < n, bytes[end] == 0x2E, end + 1 < n else { return false }
        return isKeyChar(bytes[end + 1]) || matchesLiteral(bytes, at: end + 1, redactedBytes)
    }

    // MARK: - Linear [UInt8] Redaction Passes

    /// Pass 1: Line-level HTTP sensitive headers (`Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, `Api-Key`, `X-Api-Key`).
    private static func redactLineHeaders(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            var p = i
            while p < n && isHorizontalSpace(bytes[p]) { p += 1 }

            if p < n && isSensitiveKeyStart(bytes[p]) {
                var keyEnd = p
                let keyLimit = min(n, p + 25)
                while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
                if classifyKey(bytes, p, keyEnd).contains(.lineHeader) {
                    var q = keyEnd
                    while q < n && isHorizontalSpace(bytes[q]) { q += 1 }
                    if q < n && bytes[q] == 0x3A {
                        q += 1
                        while q < n && isHorizontalSpace(bytes[q]) { q += 1 }
                        let valStart = q
                        while q < n && bytes[q] != 0x0A && bytes[q] != 0x0D { q += 1 }
                        let valEnd = q
                        if valEnd > valStart {
                            if !(valEnd - valStart == 10 && matchesLiteral(bytes, at: valStart, redactedBytes)) {
                                if out == nil {
                                    var buf: [UInt8] = []
                                    buf.reserveCapacity(n)
                                    out = buf
                                }
                                out!.append(contentsOf: bytes[copiedUpTo..<valStart])
                                out!.append(contentsOf: redactedBytes)
                                copiedUpTo = valEnd
                            }
                        }
                        i = valEnd
                        if i < n && bytes[i] == 0x0D { i += 1 }
                        if i < n && bytes[i] == 0x0A { i += 1 }
                        continue
                    }
                    p = q
                } else {
                    p = keyEnd
                }
            }

            while p < n && bytes[p] != 0x0A && bytes[p] != 0x0D { p += 1 }
            if p < n && bytes[p] == 0x0D { p += 1 }
            if p < n && bytes[p] == 0x0A { p += 1 }
            i = p
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 2: Inline Bearer tokens (plain whitespace, `+`, `%20`, `%09`; URL-encoded multiline boundaries).
    private static func redactBearerTokens(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 6 < n {
            let b = bytes[i]
            if (b == 0x42 || b == 0x62)
                && matchesASCIICaseInsensitive(bytes, at: i, bearerLowerBytes)
                && (i == 0
                    || !isASCIIWord(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                let afterBearer = i + 6
                let sepEnd = consumeURLEncodedWhitespace(bytes, from: afterBearer)
                if sepEnd > afterBearer {
                    let valEnd = scanUnquotedValue(bytes, from: sepEnd, .bearer)
                    if valEnd > sepEnd {
                        let isCanonicalRedacted =
                            sepEnd == afterBearer + 1
                            && bytes[afterBearer] == 0x20
                            && valEnd - sepEnd == 10
                            && matchesLiteral(bytes, at: sepEnd, redactedBytes)
                        if !isCanonicalRedacted {
                            if out == nil {
                                var buf: [UInt8] = []
                                buf.reserveCapacity(n)
                                out = buf
                            }
                            out!.append(contentsOf: bytes[copiedUpTo..<afterBearer])
                            out!.append(contentsOf: spaceRedactedBytes)
                            copiedUpTo = valEnd
                        }
                        i = valEnd
                        continue
                    }
                    i = sepEnd
                    continue
                }
                i = afterBearer
                continue
            }
            i += 1
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 3a: Compact JWS (3-part, incl. `alg:none` / `e30`) and JWE (5-part) starting with `eyJ`.
    private static func redactJWTEyJ(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 5 < n {
            if bytes[i] == 0x65 && bytes[i + 1] == 0x79 && bytes[i + 2] == 0x4A
                && (i == 0
                    || !isKeyChar(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                var s1End = i + 3
                while s1End < n && isKeyChar(bytes[s1End]) { s1End += 1 }
                guard s1End - i >= 6, s1End < n, bytes[s1End] == 0x2E else {
                    i = s1End
                    continue
                }

                let s2Start = s1End + 1
                var s2End = s2Start
                while s2End < n && isKeyChar(bytes[s2End]) { s2End += 1 }
                guard s2End < n, bytes[s2End] == 0x2E else {
                    i = s1End
                    continue
                }

                let s3Start = s2End + 1
                var s3End = s3Start
                while s3End < n && isKeyChar(bytes[s3End]) { s3End += 1 }

                // Try 5-part JWE first
                if s3End < n && bytes[s3End] == 0x2E {
                    let s4Start = s3End + 1
                    var s4End = s4Start
                    while s4End < n && isKeyChar(bytes[s4End]) { s4End += 1 }
                    if s4End < n && bytes[s4End] == 0x2E {
                        let s5Start = s4End + 1
                        var s5End = s5Start
                        while s5End < n && isKeyChar(bytes[s5End]) { s5End += 1 }
                        if s5End > s5Start && !hasContinuingDotChain(bytes, at: s5End) {
                            if out == nil {
                                var buf: [UInt8] = []
                                buf.reserveCapacity(n)
                                out = buf
                            }
                            out!.append(contentsOf: bytes[copiedUpTo..<i])
                            out!.append(contentsOf: redactedBytes)
                            copiedUpTo = s5End
                            i = s5End
                            continue
                        }
                    }
                }

                // Try 3-part JWS (including minimal `e30` payload and empty `alg:none` signature)
                if s2End - s2Start >= 3
                    && !hasContinuingDotChain(bytes, at: s3End)
                    && !(s3End == s3Start && matchesLiteral(bytes, at: s3End, redactedBytes))
                {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<i])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = s3End
                    i = s3End
                    continue
                }

                i = s1End
                continue
            }
            i += 1
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 3b: Generic 3-part base64url compact JWT (>= 12 chars per segment).
    private static func redactJWTGeneric(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            if !isIdentDotHyphen(bytes[i]) {
                i += 1
                continue
            }
            var runStart = i
            var runEnd = i + 1
            while runEnd < n && isIdentDotHyphen(bytes[runEnd]) { runEnd += 1 }

            // Preserve preceding URL-encoded delimiter (e.g. %3D) or JSON-escaped whitespace (\n/\r/\t)
            if runStart > 0 && bytes[runStart - 1] == 0x25 && runStart + 2 <= runEnd
                && isURLEncodedDelimiter(bytes, endingAt: runStart + 2)
            {
                runStart += 2
            } else if runStart > 0 && bytes[runStart - 1] == 0x5C && runStart + 1 <= runEnd
                && isEscapedWhitespaceBoundary(bytes, endingAt: runStart + 1)
            {
                runStart += 1
            }

            if runEnd - runStart >= 38 {
                var p = runStart
                while p < runEnd && isKeyChar(bytes[p]) { p += 1 }
                if p - runStart >= 12 && p < runEnd && bytes[p] == 0x2E {
                    let s2Start = p + 1
                    p = s2Start
                    while p < runEnd && isKeyChar(bytes[p]) { p += 1 }
                    if p - s2Start >= 12 && p < runEnd && bytes[p] == 0x2E {
                        let s3Start = p + 1
                        p = s3Start
                        while p < runEnd && isKeyChar(bytes[p]) { p += 1 }
                        let matchEnd = p
                        if matchEnd - s3Start >= 12 && !hasContinuingDotChain(bytes, at: matchEnd) {
                            if out == nil {
                                var buf: [UInt8] = []
                                buf.reserveCapacity(n)
                                out = buf
                            }
                            out!.append(contentsOf: bytes[copiedUpTo..<runStart])
                            out!.append(contentsOf: redactedBytes)
                            copiedUpTo = matchEnd
                        }
                    }
                }
            }

            i = runEnd
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 4a + 4b: Outer JSON string and numeric sensitive key-value pairs.
    private static func redactJSONPairs(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            if bytes[i] != 0x22 || (countPrecedingBackslashes(bytes, before: i) & 1) != 0 {
                i += 1
                continue
            }

            let keyStart = i + 1
            var k = keyStart
            let keyLimit = min(n, keyStart + 25)
            while k < keyLimit && isKeyChar(bytes[k]) { k += 1 }

            guard k < n, bytes[k] == 0x22 else {
                i = max(i + 1, k)
                continue
            }

            let keyFlags = classifyKey(bytes, keyStart, k)
            guard keyFlags.contains(.sensitive) else {
                i = k // Keep closing '"' eligible as an opening '"' on stray-quote inputs
                continue
            }

            var p = k + 1
            while p < n && isASCIIWhitespace(bytes[p]) { p += 1 }
            guard p < n, bytes[p] == 0x3A else {
                i = p
                continue
            }
            p += 1
            while p < n && isASCIIWhitespace(bytes[p]) { p += 1 }
            let valStart = p
            guard valStart < n else { break }

            if bytes[valStart] == 0x22 {
                guard let closeQ = scanQuotedValue(bytes, from: valStart, quote: 0x22) else {
                    break // Corollary 1: zero unescaped '"' remain in (valStart+1)..<n
                }
                if !(closeQ - (valStart + 1) == 10 && matchesLiteral(bytes, at: valStart + 1, redactedBytes)) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<valStart])
                    out!.append(contentsOf: quotedRedactedBytes)
                    copiedUpTo = closeQ + 1
                }
                i = closeQ + 1
                continue
            }

            if keyFlags.contains(.numeric), let numEnd = scanJSONNumber(bytes, from: valStart) {
                if out == nil {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(n)
                    out = buf
                }
                out!.append(contentsOf: bytes[copiedUpTo..<valStart])
                out!.append(contentsOf: quotedRedactedBytes)
                copiedUpTo = numEnd
                i = numEnd
                continue
            }

            i = valStart
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 4c + 4d: Nested escaped JSON (`\"key\":\"value\"` and `\"pin\":1234`) with exact `k mod 4` parity.
    private static func redactEscapedJSONPairs(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 1 < n {
            if bytes[i] != 0x5C || bytes[i + 1] != 0x22
                || (countPrecedingBackslashes(bytes, before: i + 1) & 3) != 1
            {
                i += 1
                continue
            }

            let keyStart = i + 2
            var k = keyStart
            let keyLimit = min(n, keyStart + 25)
            while k < keyLimit && isKeyChar(bytes[k]) { k += 1 }

            guard k + 1 < n, bytes[k] == 0x5C, bytes[k + 1] == 0x22 else {
                i = max(i + 2, k)
                continue
            }

            let keyFlags = classifyKey(bytes, keyStart, k)
            guard keyFlags.contains(.sensitive) else {
                i = k // Keep closing '\"' eligible as an opening '\"' on stray-quote inputs
                continue
            }

            var p = k + 2
            while p < n && isASCIIWhitespace(bytes[p]) { p += 1 }
            guard p < n, bytes[p] == 0x3A else {
                i = p
                continue
            }
            p += 1
            while p < n && isASCIIWhitespace(bytes[p]) { p += 1 }
            let valStart = p
            guard valStart < n else { break }

            if valStart + 1 < n && bytes[valStart] == 0x5C && bytes[valStart + 1] == 0x22 {
                switch scanEscapedJSONStringValue(bytes, from: valStart) {
                case .closed(let afterClose):
                    if !(afterClose - valStart == 14
                        && matchesLiteral(bytes, at: valStart, escapedQuotedRedactedBytes))
                    {
                        if out == nil {
                            var buf: [UInt8] = []
                            buf.reserveCapacity(n)
                            out = buf
                        }
                        out!.append(contentsOf: bytes[copiedUpTo..<valStart])
                        out!.append(contentsOf: escapedQuotedRedactedBytes)
                        copiedUpTo = afterClose
                    }
                    i = afterClose
                case .unclosed(let skipTo):
                    i = skipTo // Corollary 2: strict O(N)
                }
                continue
            }

            if keyFlags.contains(.numeric), let numEnd = scanJSONNumber(bytes, from: valStart) {
                if out == nil {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(n)
                    out = buf
                }
                out!.append(contentsOf: bytes[copiedUpTo..<valStart])
                out!.append(contentsOf: escapedQuotedRedactedBytes)
                copiedUpTo = numEnd
                i = numEnd
                continue
            }

            i = valStart
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    private struct KeyValueMatch {
        let replaceStart: Int
        let replaceEnd: Int
        let isQuoted: Bool
    }

    /// Helper for Q1 (`"..."`), Q2 (`'...'`), Q3 (`\"...\"`), Q4 (`\\\"...\\\"`), and U (unquoted)
    /// value redaction shared by Pass 5 (`keyEquals`) and Pass 6d (`inlineKeyColon`).
    private static func scanKeyValueSpan(
        _ bytes: [UInt8],
        valStart: Int,
        config: UnquotedConfig,
        quoteState: QuoteTracker,
        noDoubleQuoteFrom: inout Int,
        noSingleQuoteFrom: inout Int,
        noEscapedQuoteRangeEnd: inout Int,
        noLevel2QuoteRangeEnd: inout Int
    ) -> KeyValueMatch? {
        let n = bytes.count
        guard valStart < n else { return nil }
        let first = bytes[valStart]

        // Q1: "..."
        if first == 0x22 {
            if quoteState.inDoubleQuote && isClosingQuoteFollow(bytes, after: valStart + 1, kind: .doubleQuote) {
                return nil
            }
            if valStart + 1 < noDoubleQuoteFrom {
                if let closeQ = scanQuotedValue(bytes, from: valStart, quote: 0x22) {
                    return KeyValueMatch(replaceStart: valStart, replaceEnd: closeQ + 1, isQuoted: true)
                }
                noDoubleQuoteFrom = min(noDoubleQuoteFrom, valStart + 1)
            }
            let bodyStart = valStart + 1
            let bodyEnd = scanUnquotedValue(bytes, from: bodyStart, config)
            return bodyEnd > bodyStart
                ? KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                : nil
        }

        // Q2: '...'
        if first == 0x27 {
            if quoteState.inSingleQuote && isClosingQuoteFollow(bytes, after: valStart + 1, kind: .singleQuote) {
                return nil
            }
            if valStart + 1 < noSingleQuoteFrom {
                if let closeQ = scanQuotedValue(bytes, from: valStart, quote: 0x27) {
                    return KeyValueMatch(replaceStart: valStart, replaceEnd: closeQ + 1, isQuoted: true)
                }
                noSingleQuoteFrom = min(noSingleQuoteFrom, valStart + 1)
            }
            let bodyStart = valStart + 1
            let bodyEnd = scanUnquotedValue(bytes, from: bodyStart, config)
            return bodyEnd > bodyStart
                ? KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                : nil
        }

        // Q3: \"...\" (escaped-quoted value inside an outer JSON string)
        if first == 0x5C && valStart + 1 < n && bytes[valStart + 1] == 0x22 {
            if quoteState.inEscapedDoubleQuote && isClosingQuoteFollow(bytes, after: valStart + 2, kind: .escapedDoubleQuote) {
                return nil
            }
            if valStart >= noEscapedQuoteRangeEnd {
                switch scanEscapedJSONStringValue(bytes, from: valStart) {
                case .closed(let afterClose):
                    return KeyValueMatch(replaceStart: valStart, replaceEnd: afterClose, isQuoted: true)
                case .unclosed(let skipTo):
                    noEscapedQuoteRangeEnd = max(noEscapedQuoteRangeEnd, skipTo)
                }
            }
            let bodyStart = valStart + 2
            let bodyEnd = scanUnquotedValue(bytes, from: bodyStart, config)
            return bodyEnd > bodyStart
                ? KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                : nil
        }

        // Q4: \\\"...\\\" (Level-2 triple-escaped quoted value inside nested JSON)
        if first == 0x5C && valStart + 3 < n
            && bytes[valStart + 1] == 0x5C
            && bytes[valStart + 2] == 0x5C
            && bytes[valStart + 3] == 0x22
        {
            if quoteState.inLevel2EscapedDoubleQuote && isClosingQuoteFollow(bytes, after: valStart + 4, kind: .level2EscapedQuote) {
                return nil
            }
            if valStart >= noLevel2QuoteRangeEnd {
                switch scanLevel2EscapedQuotedValue(bytes, from: valStart) {
                case .closed(let afterClose):
                    return KeyValueMatch(replaceStart: valStart, replaceEnd: afterClose, isQuoted: true)
                case .unclosed(let skipTo):
                    noLevel2QuoteRangeEnd = max(noLevel2QuoteRangeEnd, skipTo)
                }
            }
            let bodyStart = valStart + 4
            let bodyEnd = scanUnquotedValue(bytes, from: bodyStart, config)
            return bodyEnd > bodyStart
                ? KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                : nil
        }

        // U: Unquoted value
        let valEnd = scanUnquotedValue(bytes, from: valStart, config)
        return valEnd > valStart
            ? KeyValueMatch(replaceStart: valStart, replaceEnd: valEnd, isQuoted: false)
            : nil
    }

    /// Pass 5: Query string, form-body, log `key=value`, and URL-encoded `key%3Dvalue` pairs.
    private static func redactKeyEquals(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var noDoubleQuoteFrom = n
        var noSingleQuoteFrom = n
        var noEscapedQuoteRangeEnd = -1
        var noLevel2QuoteRangeEnd = -1
        var quoteTracker = QuoteTracker()
        var i = 0

        while i < n {
            if !isSensitiveKeyStart(bytes[i])
                || !(i == 0
                    || !isIdentDotHyphen(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 25)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            guard classifyKey(bytes, i, keyEnd).contains(.sensitive) else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }

            let valStart: Int
            var p = keyEnd
            while p < n && isHorizontalSpace(bytes[p]) { p += 1 }
            if p < n && bytes[p] == 0x3D {
                p += 1
                while p < n && isHorizontalSpace(bytes[p]) { p += 1 }
                valStart = p
            } else if p == keyEnd && matchesPercentHex(bytes, at: keyEnd, 0x33, 0x64) {
                valStart = consumeURLEncodedWhitespace(bytes, from: keyEnd + 3)
            } else {
                i = keyEnd
                continue
            }

            quoteTracker.advance(to: valStart, in: bytes)

            if let match = scanKeyValueSpan(
                bytes,
                valStart: valStart,
                config: .keyEquals,
                quoteState: quoteTracker,
                noDoubleQuoteFrom: &noDoubleQuoteFrom,
                noSingleQuoteFrom: &noSingleQuoteFrom,
                noEscapedQuoteRangeEnd: &noEscapedQuoteRangeEnd,
                noLevel2QuoteRangeEnd: &noLevel2QuoteRangeEnd
            ) {
                if match.isQuoted
                    || !(match.replaceEnd - match.replaceStart == 10
                        && matchesLiteral(bytes, at: match.replaceStart, redactedBytes))
                {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<match.replaceStart])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = match.replaceEnd
                }
                quoteTracker.cursor = match.replaceEnd
                i = match.replaceEnd
            } else {
                i = valStart < n ? valStart + 1 : n
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 6a1: URL-encoded `Cookie%3A` / `Set-Cookie%3A` headers (redacts all `%3B`/`%20`/`%09` pairs).
    private static func redactURLEncodedCookies(_ bytes: inout [UInt8]) -> Bool {
        guard bytes.contains(0x25) else { return false }
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            if !isSensitiveKeyStart(bytes[i])
                || !(i == 0
                    || !isIdentDotHyphen(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 12)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            guard classifyKey(bytes, i, keyEnd).contains(.cookieHeader),
                  matchesPercentHex(bytes, at: keyEnd, 0x33, 0x61)
            else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }

            let prefixEnd = consumeURLEncodedWhitespace(bytes, from: keyEnd + 3)
            let valEnd = scanUnquotedValue(bytes, from: prefixEnd, .urlEncodedCookie)
            if valEnd > prefixEnd {
                if !(valEnd - prefixEnd == 10 && matchesLiteral(bytes, at: prefixEnd, redactedBytes)) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<prefixEnd])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = valEnd
                }
                i = valEnd
            } else {
                i = prefixEnd
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 6a2: URL-encoded auth headers (`Authorization%3A`, `Proxy-Authorization%3A`, `Api-Key%3A`, `X-Api-Key%3A`).
    private static func redactURLEncodedHeaders(_ bytes: inout [UInt8]) -> Bool {
        guard bytes.contains(0x25) else { return false }
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            if !isSensitiveKeyStart(bytes[i])
                || !(i == 0
                    || !isIdentDotHyphen(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 21)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            guard classifyKey(bytes, i, keyEnd).contains(.authHeader),
                  matchesPercentHex(bytes, at: keyEnd, 0x33, 0x61)
            else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }

            let prefixEnd = consumeURLEncodedWhitespace(bytes, from: keyEnd + 3)
            let valEnd: Int
            if let bodyStart = consumeOptionalAuthScheme(bytes, from: prefixEnd, urlEncoded: true) {
                let candEnd = scanUnquotedValue(bytes, from: bodyStart, .urlEncodedHeader)
                valEnd = candEnd > bodyStart ? candEnd : scanUnquotedValue(bytes, from: prefixEnd, .urlEncodedHeader)
            } else {
                valEnd = scanUnquotedValue(bytes, from: prefixEnd, .urlEncodedHeader)
            }

            if valEnd > prefixEnd {
                if !(valEnd - prefixEnd == 10 && matchesLiteral(bytes, at: prefixEnd, redactedBytes)) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<prefixEnd])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = valEnd
                }
                i = valEnd
            } else {
                i = prefixEnd
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 6a3: URL-encoded sensitive `key%3Avalue` and `%22key%22%3A%22value%22` pairs
    /// (defense-in-depth for `%0D%0Apassword%3Ahunter2` and URL-encoded JSON payloads).
    private static func redactURLEncodedKeyColon(_ bytes: inout [UInt8]) -> Bool {
        guard bytes.contains(0x25) else { return false }
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var noPercentDoubleQuoteRangeEnd = -1
        var noPercentSingleQuoteRangeEnd = -1
        var i = 0

        while i < n {
            if !isSensitiveKeyStart(bytes[i])
                || !(i == 0
                    || !isIdentDotHyphen(bytes[i - 1])
                    || isURLEncodedDelimiter(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 25)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            guard classifyKey(bytes, i, keyEnd).contains(.sensitive) else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }

            let colonIdx: Int
            let keyWasPercentQuoted: Bool
            if matchesPercentHex(bytes, at: keyEnd, 0x33, 0x61) {
                colonIdx = keyEnd
                keyWasPercentQuoted = false
            } else if i >= 3
                && ((matchesPercentHex(bytes, at: i - 3, 0x32, 0x32) && matchesPercentHex(bytes, at: keyEnd, 0x32, 0x32))
                    || (matchesPercentHex(bytes, at: i - 3, 0x32, 0x37) && matchesPercentHex(bytes, at: keyEnd, 0x32, 0x37)))
            {
                let afterKeyQuote = consumeURLEncodedWhitespace(bytes, from: keyEnd + 3)
                guard matchesPercentHex(bytes, at: afterKeyQuote, 0x33, 0x61) else {
                    i = keyEnd
                    continue
                }
                colonIdx = afterKeyQuote
                keyWasPercentQuoted = true
            } else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }

            let prefixEnd = consumeURLEncodedWhitespace(bytes, from: colonIdx + 3)
            if matchesPercentHex(bytes, at: prefixEnd, 0x32, 0x32)
                || matchesPercentHex(bytes, at: prefixEnd, 0x32, 0x37)
            {
                let qH2 = asciiLower(bytes[prefixEnd + 2]) // 0x32 ('2') or 0x37 ('7')
                let isDouble = (qH2 == 0x32)
                let bodyStart = prefixEnd + 3
                if !keyWasPercentQuoted && (bodyStart >= n || isPercentStructuralTerminator(bytes, at: bodyStart)) {
                    i = bodyStart
                    continue
                }
                var closeIdx: Int? = nil
                let rangeEnd = isDouble ? noPercentDoubleQuoteRangeEnd : noPercentSingleQuoteRangeEnd
                if bodyStart >= rangeEnd {
                    var q = bodyStart
                    while q < n {
                        let b = bytes[q]
                        if b == 0x0A || b == 0x0D { break }
                        if b == 0x25 && q + 2 < n {
                            let h1 = asciiLower(bytes[q + 1])
                            let h2 = asciiLower(bytes[q + 2])
                            if h1 == 0x32 && h2 == qH2 {
                                closeIdx = q
                                break
                            }
                            if h1 == 0x30 && (h2 == 0x61 || h2 == 0x64) { // %0a / %0d
                                break
                            }
                            if h1 == 0x35 && h2 == 0x63 { // %5C ('\')
                                var k = 1
                                var p = q + 3
                                while p + 2 < n && matchesPercentHex(bytes, at: p, 0x35, 0x63) {
                                    k += 1
                                    p += 3
                                }
                                if p + 2 < n && matchesPercentHex(bytes, at: p, 0x32, qH2) {
                                    if (k & 1) == 1 {
                                        q = p + 3
                                        continue
                                    } else {
                                        closeIdx = p
                                        break
                                    }
                                }
                                q = p
                                continue
                            }
                            q += 3
                            continue
                        }
                        q += 1
                    }
                    if closeIdx == nil {
                        if isDouble {
                            noPercentDoubleQuoteRangeEnd = max(noPercentDoubleQuoteRangeEnd, q)
                        } else {
                            noPercentSingleQuoteRangeEnd = max(noPercentSingleQuoteRangeEnd, q)
                        }
                    }
                }
                if let close = closeIdx {
                    if close > bodyStart
                        && !(close - bodyStart == 10 && matchesLiteral(bytes, at: bodyStart, redactedBytes))
                    {
                        if out == nil {
                            var buf: [UInt8] = []
                            buf.reserveCapacity(n)
                            out = buf
                        }
                        out!.append(contentsOf: bytes[copiedUpTo..<bodyStart])
                        out!.append(contentsOf: redactedBytes)
                        copiedUpTo = close
                    }
                    i = close + 3
                    continue
                }
                let valEnd = scanUnquotedValue(bytes, from: bodyStart, .urlEncodedKeyColon)
                if valEnd > bodyStart {
                    if !(valEnd - bodyStart == 10 && matchesLiteral(bytes, at: bodyStart, redactedBytes)) {
                        if out == nil {
                            var buf: [UInt8] = []
                            buf.reserveCapacity(n)
                            out = buf
                        }
                        out!.append(contentsOf: bytes[copiedUpTo..<bodyStart])
                        out!.append(contentsOf: redactedBytes)
                        copiedUpTo = valEnd
                    }
                    i = valEnd
                } else {
                    i = bodyStart
                }
                continue
            }

            let valEnd = scanUnquotedValue(bytes, from: prefixEnd, .urlEncodedKeyColon)
            if valEnd > prefixEnd {
                if !(valEnd - prefixEnd == 10 && matchesLiteral(bytes, at: prefixEnd, redactedBytes)) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<prefixEnd])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = valEnd
                }
                i = valEnd
            } else {
                i = prefixEnd
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 6b: Inline `Cookie:` / `Set-Cookie:` (allows `"`/`'` before key; preserves JSON keys).
    private static func redactInlineCookies(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i < n {
            let b0 = bytes[i]
            if (b0 != 0x63 && b0 != 0x43 && b0 != 0x73 && b0 != 0x53) // 'c'/'C'/'s'/'S'
                || (i > 0 && isIdentDotHyphen(bytes[i - 1]) && !isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 12)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            var p = keyEnd
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            guard p < n, bytes[p] == 0x3A,
                  classifyKey(bytes, i, keyEnd).contains(.cookieHeader)
            else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }
            p += 1
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            let prefixEnd = p

            let valEnd = scanUnquotedValue(bytes, from: prefixEnd, .inlineCookie)
            if valEnd > prefixEnd {
                if !(valEnd - prefixEnd == 10 && matchesLiteral(bytes, at: prefixEnd, redactedBytes)) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<prefixEnd])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = valEnd
                }
                i = valEnd
            } else {
                i = prefixEnd
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Scans an unquoted inline auth value (with optional `Basic|Bearer|Digest|Token` scheme) starting at `start`.
    @inline(__always)
    private static func scanInlineAuthUnquoted(_ bytes: [UInt8], from start: Int) -> Int {
        if let bodyStart = consumeOptionalAuthScheme(bytes, from: start, urlEncoded: false) {
            let candEnd = scanUnquotedValue(bytes, from: bodyStart, .inlineAuth)
            return candEnd > bodyStart ? candEnd : scanUnquotedValue(bytes, from: start, .inlineAuth)
        }
        return scanUnquotedValue(bytes, from: start, .inlineAuth)
    }

    /// Pass 6c: Inline `Authorization:` / `Proxy-Authorization:` / `Api-Key:` / `X-Api-Key:`.
    private static func redactInlineAuthHeaders(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var noDoubleQuoteFrom = n
        var noSingleQuoteFrom = n
        var noEscapedQuoteRangeEnd = -1
        var noLevel2QuoteRangeEnd = -1
        var quoteTracker = QuoteTracker()
        var i = 0

        while i < n {
            let b0 = bytes[i]
            if (b0 != 0x61 && b0 != 0x41 && b0 != 0x70 && b0 != 0x50 && b0 != 0x78 && b0 != 0x58) // 'a'/'p'/'x'
                || (i > 0 && isIdentDotHyphen(bytes[i - 1]) && !isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 21)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            var p = keyEnd
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            guard p < n, bytes[p] == 0x3A,
                  classifyKey(bytes, i, keyEnd).contains(.authHeader)
            else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }
            p += 1
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            let prefixEnd = p
            guard prefixEnd < n else { break }

            quoteTracker.advance(to: prefixEnd, in: bytes)
            let first = bytes[prefixEnd]
            var match: KeyValueMatch? = nil

            if first == 0x22 {
                if !(quoteTracker.inDoubleQuote && isClosingQuoteFollow(bytes, after: prefixEnd + 1, kind: .doubleQuote)) {
                    if prefixEnd + 1 < noDoubleQuoteFrom {
                        if let closeQ = scanQuotedValue(bytes, from: prefixEnd, quote: 0x22) {
                            match = KeyValueMatch(replaceStart: prefixEnd, replaceEnd: closeQ + 1, isQuoted: true)
                        } else {
                            noDoubleQuoteFrom = min(noDoubleQuoteFrom, prefixEnd + 1)
                        }
                    }
                    if match == nil {
                        let bodyStart = prefixEnd + 1
                        let bodyEnd = scanInlineAuthUnquoted(bytes, from: bodyStart)
                        if bodyEnd > bodyStart {
                            match = KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                        }
                    }
                }
            } else if first == 0x27 {
                if !(quoteTracker.inSingleQuote && isClosingQuoteFollow(bytes, after: prefixEnd + 1, kind: .singleQuote)) {
                    if prefixEnd + 1 < noSingleQuoteFrom {
                        if let closeQ = scanQuotedValue(bytes, from: prefixEnd, quote: 0x27) {
                            match = KeyValueMatch(replaceStart: prefixEnd, replaceEnd: closeQ + 1, isQuoted: true)
                        } else {
                            noSingleQuoteFrom = min(noSingleQuoteFrom, prefixEnd + 1)
                        }
                    }
                    if match == nil {
                        let bodyStart = prefixEnd + 1
                        let bodyEnd = scanInlineAuthUnquoted(bytes, from: bodyStart)
                        if bodyEnd > bodyStart {
                            match = KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                        }
                    }
                }
            } else if first == 0x5C && prefixEnd + 1 < n && bytes[prefixEnd + 1] == 0x22 {
                if !(quoteTracker.inEscapedDoubleQuote && isClosingQuoteFollow(bytes, after: prefixEnd + 2, kind: .escapedDoubleQuote)) {
                    if prefixEnd >= noEscapedQuoteRangeEnd {
                        switch scanEscapedJSONStringValue(bytes, from: prefixEnd) {
                        case .closed(let afterClose):
                            match = KeyValueMatch(replaceStart: prefixEnd, replaceEnd: afterClose, isQuoted: true)
                        case .unclosed(let skipTo):
                            noEscapedQuoteRangeEnd = max(noEscapedQuoteRangeEnd, skipTo)
                        }
                    }
                    if match == nil {
                        let bodyStart = prefixEnd + 2
                        let bodyEnd = scanInlineAuthUnquoted(bytes, from: bodyStart)
                        if bodyEnd > bodyStart {
                            match = KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                        }
                    }
                }
            } else if first == 0x5C && prefixEnd + 3 < n
                && bytes[prefixEnd + 1] == 0x5C
                && bytes[prefixEnd + 2] == 0x5C
                && bytes[prefixEnd + 3] == 0x22
            {
                if !(quoteTracker.inLevel2EscapedDoubleQuote && isClosingQuoteFollow(bytes, after: prefixEnd + 4, kind: .level2EscapedQuote)) {
                    if prefixEnd >= noLevel2QuoteRangeEnd {
                        switch scanLevel2EscapedQuotedValue(bytes, from: prefixEnd) {
                        case .closed(let afterClose):
                            match = KeyValueMatch(replaceStart: prefixEnd, replaceEnd: afterClose, isQuoted: true)
                        case .unclosed(let skipTo):
                            noLevel2QuoteRangeEnd = max(noLevel2QuoteRangeEnd, skipTo)
                        }
                    }
                    if match == nil {
                        let bodyStart = prefixEnd + 4
                        let bodyEnd = scanInlineAuthUnquoted(bytes, from: bodyStart)
                        if bodyEnd > bodyStart {
                            match = KeyValueMatch(replaceStart: bodyStart, replaceEnd: bodyEnd, isQuoted: false)
                        }
                    }
                }
            } else {
                let valEnd = scanInlineAuthUnquoted(bytes, from: prefixEnd)
                if valEnd > prefixEnd {
                    match = KeyValueMatch(replaceStart: prefixEnd, replaceEnd: valEnd, isQuoted: false)
                }
            }

            if let match {
                if match.isQuoted
                    || !(match.replaceEnd - match.replaceStart == 10
                        && matchesLiteral(bytes, at: match.replaceStart, redactedBytes))
                {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<match.replaceStart])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = match.replaceEnd
                }
                quoteTracker.cursor = match.replaceEnd
                i = match.replaceEnd
            } else {
                i = prefixEnd + 1
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 6d: Inline sensitive `key: value` pairs (allows `"`/`'` before key; guards empty JSON values).
    private static func redactInlineKeyColon(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var noDoubleQuoteFrom = n
        var noSingleQuoteFrom = n
        var noEscapedQuoteRangeEnd = -1
        var noLevel2QuoteRangeEnd = -1
        var quoteTracker = QuoteTracker()
        var i = 0

        while i < n {
            if !isSensitiveKeyStart(bytes[i])
                || (i > 0 && isIdentDotHyphen(bytes[i - 1]) && !isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var keyEnd = i + 1
            let keyLimit = min(n, i + 25)
            while keyEnd < keyLimit && isKeyChar(bytes[keyEnd]) { keyEnd += 1 }
            var p = keyEnd
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            guard p < n, bytes[p] == 0x3A,
                  classifyKey(bytes, i, keyEnd).contains(.sensitive)
            else {
                i = isEscapedWhitespaceBoundary(bytes, endingAt: i + 1) ? (i + 1) : keyEnd
                continue
            }
            p += 1
            while p < n && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
            let valStart = p

            quoteTracker.advance(to: valStart, in: bytes)

            if let match = scanKeyValueSpan(
                bytes,
                valStart: valStart,
                config: .inlineKeyColon,
                quoteState: quoteTracker,
                noDoubleQuoteFrom: &noDoubleQuoteFrom,
                noSingleQuoteFrom: &noSingleQuoteFrom,
                noEscapedQuoteRangeEnd: &noEscapedQuoteRangeEnd,
                noLevel2QuoteRangeEnd: &noLevel2QuoteRangeEnd
            ) {
                if match.isQuoted
                    || !(match.replaceEnd - match.replaceStart == 10
                        && matchesLiteral(bytes, at: match.replaceStart, redactedBytes))
                {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<match.replaceStart])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = match.replaceEnd
                }
                quoteTracker.cursor = match.replaceEnd
                i = match.replaceEnd
            } else {
                i = valStart < n ? valStart + 1 : n
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 7: `@`-anchored bidirectional disjoint email scanner (O(1) stack, <= 3N time, UTF-8 safe).
    private static func redactEmails(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var floor = 0
        var i = 0

        while i < n {
            if bytes[i] != 0x40 { // '@'
                i += 1
                continue
            }
            let at = i

            var localStart = at
            while localStart > floor && isEmailLocal(bytes[localStart - 1]) {
                if (localStart >= floor + 3 && isURLEncodedDelimiter(bytes, endingAt: localStart))
                    || (localStart >= floor + 2 && isEscapedWhitespaceBoundary(bytes, endingAt: localStart))
                {
                    break
                }
                localStart -= 1
            }

            guard localStart < at else {
                i = at + 1
                continue
            }

            var p = at + 1
            var labelCount = 0
            var lastLabelStart = p
            var lastLabelEnd = p

            while p < n {
                let lStart = p
                while p < n && isAlnumOrHyphen(bytes[p]) { p += 1 }
                if p == lStart { break }
                labelCount += 1
                lastLabelStart = lStart
                lastLabelEnd = p
                if p < n && bytes[p] == 0x2E && p + 1 < n && isAlnumOrHyphen(bytes[p + 1]) {
                    p += 1
                    continue
                }
                break
            }

            if labelCount >= 2 {
                var tldEnd = lastLabelStart
                while tldEnd < lastLabelEnd && isASCIILetter(bytes[tldEnd]) { tldEnd += 1 }
                if tldEnd - lastLabelStart >= 2 && (tldEnd == n || !isASCIIWord(bytes[tldEnd])) {
                    if out == nil {
                        var buf: [UInt8] = []
                        buf.reserveCapacity(n)
                        out = buf
                    }
                    out!.append(contentsOf: bytes[copiedUpTo..<localStart])
                    out!.append(contentsOf: redactedBytes)
                    copiedUpTo = tldEnd
                    floor = tldEnd
                    i = tldEnd
                    continue
                }
            }

            i = max(at + 1, p)
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 8: Free-text US SSN (`XXX-XX-XXXX`).
    private static func redactSSNs(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 11 <= n {
            if i > 0 && bytes[i - 1] == 0x25 && i + 2 <= n && isASCIIHexDigit(bytes[i]) && isASCIIHexDigit(bytes[i + 1]) {
                i += 2
                continue
            }
            if bytes[i + 3] == 0x2D
                && bytes[i + 6] == 0x2D
                && (i == 0
                    || !isAlnumOrHyphen(bytes[i - 1])
                    || isPercentEncodedByte(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
                && (i + 11 == n || !isAlnumOrHyphen(bytes[i + 11]))
                && isASCIIDigit(bytes[i])
                && isASCIIDigit(bytes[i + 1])
                && isASCIIDigit(bytes[i + 2])
                && isASCIIDigit(bytes[i + 4])
                && isASCIIDigit(bytes[i + 5])
                && isASCIIDigit(bytes[i + 7])
                && isASCIIDigit(bytes[i + 8])
                && isASCIIDigit(bytes[i + 9])
                && isASCIIDigit(bytes[i + 10])
            {
                if out == nil {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(n)
                    out = buf
                }
                out!.append(contentsOf: bytes[copiedUpTo..<i])
                out!.append(contentsOf: redactedBytes)
                copiedUpTo = i + 11
                i += 11
                continue
            }
            i += 1
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 9: Free-text 13-19 digit PANs (contiguous or single-space/hyphen separated).
    private static func redactPANs(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 13 <= n {
            if i > 0 && bytes[i - 1] == 0x25 && i + 2 <= n && isASCIIHexDigit(bytes[i]) && isASCIIHexDigit(bytes[i + 1]) {
                i += 2
                continue
            }
            if !isASCIIDigit(bytes[i])
                || !(i == 0
                    || !isAlnumOrHyphen(bytes[i - 1])
                    || isPercentEncodedByte(bytes, endingAt: i)
                    || isEscapedWhitespaceBoundary(bytes, endingAt: i))
            {
                i += 1
                continue
            }

            var p = i
            var digitCount = 0
            var bestEnd: Int? = nil

            while p < n && digitCount < 19 {
                guard isASCIIDigit(bytes[p]) else { break }
                p += 1
                digitCount += 1
                if digitCount >= 13 && (p == n || !isAlnumOrHyphen(bytes[p])) {
                    bestEnd = p
                }
                if digitCount < 19 && p < n {
                    if isASCIIDigit(bytes[p]) {
                        continue
                    }
                    if p + 1 < n && (bytes[p] == 0x20 || bytes[p] == 0x2D) && isASCIIDigit(bytes[p + 1]) {
                        p += 1
                        continue
                    }
                }
                break
            }

            if let matchEnd = bestEnd {
                if out == nil {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(n)
                    out = buf
                }
                out!.append(contentsOf: bytes[copiedUpTo..<i])
                out!.append(contentsOf: redactedBytes)
                copiedUpTo = matchEnd
                i = matchEnd
            } else if i > 0 && bytes[i - 1] == 0x25 {
                i += 1
            } else {
                var skip = i + 1
                while skip < n && isAlnumOrHyphen(bytes[skip]) { skip += 1 }
                i = skip
            }
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    /// Pass 10: Free-text US/North American formatted phone numbers (no cross-newline matching).
    private static func matchTenDigitPhoneBody(_ bytes: [UInt8], at start: Int) -> Int? {
        let n = bytes.count
        guard start < n else { return nil }
        var p = start

        if bytes[p] == 0x28 { // '('
            guard p + 5 <= n,
                  isASCIIDigit(bytes[p + 1]),
                  isASCIIDigit(bytes[p + 2]),
                  isASCIIDigit(bytes[p + 3]),
                  bytes[p + 4] == 0x29
            else {
                return nil
            }
            p += 5
            if p < n && isPhoneSep(bytes[p]) { p += 1 }
        } else {
            guard p + 4 <= n,
                  isASCIIDigit(bytes[p]),
                  isASCIIDigit(bytes[p + 1]),
                  isASCIIDigit(bytes[p + 2]),
                  isPhoneSep(bytes[p + 3])
            else {
                return nil
            }
            p += 4
        }

        guard p + 8 <= n,
              isASCIIDigit(bytes[p]),
              isASCIIDigit(bytes[p + 1]),
              isASCIIDigit(bytes[p + 2]),
              isPhoneSep(bytes[p + 3]),
              isASCIIDigit(bytes[p + 4]),
              isASCIIDigit(bytes[p + 5]),
              isASCIIDigit(bytes[p + 6]),
              isASCIIDigit(bytes[p + 7])
        else {
            return nil
        }

        let end = p + 8
        if end < n {
            let next = bytes[end]
            if isKeyChar(next) || (next == 0x2E && end + 1 < n && isASCIIDigit(bytes[end + 1])) {
                return nil
            }
        }
        return end
    }

    private static func matchPhoneAt(_ bytes: [UInt8], at start: Int) -> Int? {
        let n = bytes.count
        let first = bytes[start]
        guard first == 0x2B || first == 0x28 || isASCIIDigit(first) else { return nil }
        guard start == 0
            || !isIdentDotHyphen(bytes[start - 1])
            || isPercentEncodedByte(bytes, endingAt: start)
            || isEscapedWhitespaceBoundary(bytes, endingAt: start)
        else {
            return nil
        }

        if first == 0x2B { // '+'
            guard start + 1 < n && bytes[start + 1] == 0x31 else { return nil }
            var p = start + 2
            if p < n && isPhoneSep(bytes[p]) { p += 1 }
            return matchTenDigitPhoneBody(bytes, at: p)
        }

        if first == 0x31 { // '1'
            var p = start + 1
            if p < n && isPhoneSep(bytes[p]) { p += 1 }
            if let end = matchTenDigitPhoneBody(bytes, at: p) {
                return end
            }
            return matchTenDigitPhoneBody(bytes, at: start)
        }

        return matchTenDigitPhoneBody(bytes, at: start)
    }

    private static func redactPhones(_ bytes: inout [UInt8]) -> Bool {
        let n = bytes.count
        var out: [UInt8]? = nil
        var copiedUpTo = 0
        var i = 0

        while i + 12 <= n {
            if i > 0 && bytes[i - 1] == 0x25 && i + 2 <= n && isASCIIHexDigit(bytes[i]) && isASCIIHexDigit(bytes[i + 1]) {
                i += 2
                continue
            }
            if let end = matchPhoneAt(bytes, at: i) {
                if out == nil {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(n)
                    out = buf
                }
                out!.append(contentsOf: bytes[copiedUpTo..<i])
                out!.append(contentsOf: redactedBytes)
                copiedUpTo = end
                i = end
                continue
            }
            i += 1
        }

        if var finalOut = out {
            finalOut.append(contentsOf: bytes[copiedUpTo..<n])
            bytes = finalOut
            return true
        }
        return false
    }

    private static let exactSensitiveKeys: Set<String> = [
        "accesstoken",
        "refreshtoken",
        "idtoken",
        "authorization",
        "proxyauthorization",
        "codeverifier",
        "code",
        "authorizationcode",
        "authcode",
        "clientsecret",
        "secret",
        "token",
        "pendingrevocationtoken",
        "password",
        "passwd",
        "passcode",
        "pwd",
        "pin",
        "pan",
        "cvv",
        "cvc",
        "cvv2",
        "securitycode",
        "ssn",
        "socialsecuritynumber",
        "cookie",
        "setcookie",
        "email",
        "emailaddress",
        "phone",
        "phonenumber",
        "cardnumber",
        "creditcard",
        "apikey",
        "xapikey",
    ]

    private static let sensitiveKeySuffixes: [String] = [
        "token",
        "secret",
        "password",
        "passwd",
        "passcode",
        "cookie",
        "authorization",
        "email",
        "phone",
        "cardnumber",
        "codeverifier",
        "apikey",
    ]

    /// Returns `true` if the structured metadata or metric key represents credentials or PII.
    public static func isSensitiveKey(_ key: String) -> Bool {
        let compact = key.lowercased().filter { char in
            char != "_" && char != "-" && !char.isWhitespace
        }
        if exactSensitiveKeys.contains(compact) {
            return true
        }
        return sensitiveKeySuffixes.contains { compact.hasSuffix($0) }
    }

    /// Redacts credentials, tokens, headers, and PII patterns from arbitrary log or telemetry text.
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var bytes = Array(text.utf8)
        let flags = scanByteFlags(bytes)
        var modified = false

        if flags.hasColon {
            if redactLineHeaders(&bytes) { modified = true }
        }
        if flags.hasBearerLetter {
            if redactBearerTokens(&bytes) { modified = true }
        }
        if flags.hasDot {
            if flags.hasLowerE {
                if redactJWTEyJ(&bytes) { modified = true }
            }
            if redactJWTGeneric(&bytes) { modified = true }
        }
        if flags.hasQuote && flags.hasColon {
            if redactJSONPairs(&bytes) { modified = true }
            if flags.hasBackslash {
                if redactEscapedJSONPairs(&bytes) { modified = true }
            }
        }
        if flags.hasEquals || flags.hasPercent {
            if redactKeyEquals(&bytes) { modified = true }
        }
        if flags.hasPercent {
            if redactURLEncodedCookies(&bytes) { modified = true }
            if redactURLEncodedHeaders(&bytes) { modified = true }
            if redactURLEncodedKeyColon(&bytes) { modified = true }
        }
        if flags.hasColon {
            if redactInlineCookies(&bytes) { modified = true }
            if redactInlineAuthHeaders(&bytes) { modified = true }
            if redactInlineKeyColon(&bytes) { modified = true }
        }
        if flags.hasAt {
            if redactEmails(&bytes) { modified = true }
        }
        if flags.hasDash && flags.hasDigit {
            if redactSSNs(&bytes) { modified = true }
        }
        if flags.hasDigit {
            if redactPANs(&bytes) { modified = true }
            if redactPhones(&bytes) { modified = true }
        }

        return modified ? String(decoding: bytes, as: UTF8.self) : text
    }

    /// Redacts a string metadata dictionary by both sensitive key name and sensitive value patterns.
    public static func redactMetadata(_ metadata: [String: String]) -> [String: String] {
        guard !metadata.isEmpty else { return [:] }
        var sanitized: [String: String] = Dictionary(minimumCapacity: metadata.count)
        for (key, value) in metadata {
            if isSensitiveKey(key) {
                sanitized[key] = redactedMarker
            } else {
                sanitized[key] = redact(value)
            }
        }
        return sanitized
    }

    /// Redacts `KioskMetricValue` attributes by both sensitive key name (including numeric values)
    /// and sensitive value patterns inside string attributes.
    public static func redactMetricAttributes(
        _ attributes: [String: KioskMetricValue]
    ) -> [String: KioskMetricValue] {
        guard !attributes.isEmpty else { return [:] }
        var sanitized: [String: KioskMetricValue] = Dictionary(minimumCapacity: attributes.count)
        for (key, value) in attributes {
            if isSensitiveKey(key) {
                sanitized[key] = .string(redactedMarker)
            } else if case .string(let rawString) = value {
                sanitized[key] = .string(redact(rawString))
            } else {
                sanitized[key] = value
            }
        }
        return sanitized
    }
}

/// PII- and credential-redacting operational logger safe for Swift 6 strict concurrency.
public struct KioskLogger: Sendable {
    public let category: String
    public let minimumLevel: KioskLogLevel
    private let clock: (any MonotonicClock)?
    private let sink: KioskLogSink

    /// Silent log sink for tests or quiet subsystems.
    public static let noopSink: KioskLogSink = { _ in }

    /// Platform default log sink (`os.Logger` on Apple platforms; stderr on Linux).
    public static let defaultSink: KioskLogSink = { entry in
        let formattedMetadata: String
        if entry.metadata.isEmpty {
            formattedMetadata = ""
        } else {
            let pairs = entry.metadata.keys.sorted().map { "\($0)=\(entry.metadata[$0] ?? "")" }
            formattedMetadata = " {\(pairs.joined(separator: ", "))}"
        }
        let timestampPrefix = entry.monotonicMs.map { "[\($0)ms] " } ?? ""
        let line = "\(timestampPrefix)[\(entry.level.label)] [\(entry.category)] \(entry.message)\(formattedMetadata)"

        #if canImport(os)
        if #available(iOS 14.0, macOS 11.0, tvOS 14.0, watchOS 7.0, *) {
            let osLogger = os.Logger(subsystem: "com.internal.kioskhost", category: entry.category)
            switch entry.level {
            case .debug:
                osLogger.debug("\(line, privacy: .public)")
            case .info:
                osLogger.info("\(line, privacy: .public)")
            case .warning:
                osLogger.warning("\(line, privacy: .public)")
            case .error:
                osLogger.error("\(line, privacy: .public)")
            case .fault:
                osLogger.fault("\(line, privacy: .public)")
            }
            return
        }
        #endif

        if let data = "\(line)\n".data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }

    public init(
        category: String = "KioskHost",
        minimumLevel: KioskLogLevel = .info,
        clock: (any MonotonicClock)? = nil,
        sink: @escaping KioskLogSink = KioskLogger.defaultSink
    ) {
        self.category = category
        self.minimumLevel = minimumLevel
        self.clock = clock
        self.sink = sink
    }

    public func scoped(category: String) -> KioskLogger {
        KioskLogger(
            category: category,
            minimumLevel: minimumLevel,
            clock: clock,
            sink: sink
        )
    }

    public func log(
        _ level: KioskLogLevel,
        _ message: String,
        metadata: [String: String] = [:]
    ) {
        guard level >= minimumLevel else { return }
        let entry = KioskLogEntry(
            level: level,
            category: category,
            message: KioskRedactor.redact(message),
            metadata: KioskRedactor.redactMetadata(metadata),
            monotonicMs: clock?.nowMonotonicMs
        )
        sink(entry)
    }

    public func debug(_ message: String, metadata: [String: String] = [:]) {
        log(.debug, message, metadata: metadata)
    }

    public func info(_ message: String, metadata: [String: String] = [:]) {
        log(.info, message, metadata: metadata)
    }

    public func warning(_ message: String, metadata: [String: String] = [:]) {
        log(.warning, message, metadata: metadata)
    }

    public func error(_ message: String, metadata: [String: String] = [:]) {
        log(.error, message, metadata: metadata)
    }

    public func fault(_ message: String, metadata: [String: String] = [:]) {
        log(.fault, message, metadata: metadata)
    }
}

/// Telemetry dispatcher that enforces PII and credential scrubbing before invoking `onHostMetric`.
public struct KioskMetricDispatcher: KioskTelemetrySink, Sendable {
    private let onHostMetric: KioskHostMetricHandler?
    private let logger: KioskLogger?

    public init(
        onHostMetric: KioskHostMetricHandler?,
        logger: KioskLogger? = nil
    ) {
        self.onHostMetric = onHostMetric
        self.logger = logger
    }

    public init(
        config: KioskHostConfig,
        logger: KioskLogger? = nil
    ) {
        self.onHostMetric = config.onHostMetric
        self.logger = logger
    }

    public func emit(name: String, attributes: [String: KioskMetricValue]) {
        let safeName = KioskRedactor.redact(name)
        let safeAttributes = KioskRedactor.redactMetricAttributes(attributes)
        onHostMetric?(safeName, safeAttributes)
        if let logger {
            var metadata: [String: String] = Dictionary(minimumCapacity: safeAttributes.count)
            for (key, value) in safeAttributes {
                switch value {
                case .string(let s): metadata[key] = s
                case .int(let i): metadata[key] = String(i)
                case .double(let d): metadata[key] = String(d)
                case .bool(let b): metadata[key] = String(b)
                }
            }
            logger.debug("metric \(safeName)", metadata: metadata)
        }
    }
}

/// Adapts a `KioskHostMetricHandler` closure into a `KioskTelemetrySink`, unconditionally
/// scrubbing sensitive keys and secret patterns via `KioskMetricDispatcher` / `KioskRedactor`.
public struct ClosureTelemetrySink: KioskTelemetrySink, Sendable {
    private let dispatcher: KioskMetricDispatcher

    public init(handler: KioskHostMetricHandler?) {
        self.dispatcher = KioskMetricDispatcher(onHostMetric: handler)
    }

    public init(_ handler: @escaping KioskHostMetricHandler) {
        self.dispatcher = KioskMetricDispatcher(onHostMetric: handler)
    }

    public func emit(name: String, attributes: [String: KioskMetricValue]) {
        dispatcher.emit(name: name, attributes: attributes)
    }
}

/// Allocation-free no-op telemetry sink when no handler is configured.
public struct NoOpTelemetrySink: KioskTelemetrySink, Sendable {
    public init() {}
    public func emit(name: String, attributes: [String: KioskMetricValue]) {}
}
