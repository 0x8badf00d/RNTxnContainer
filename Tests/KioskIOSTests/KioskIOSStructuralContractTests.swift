import Foundation
import XCTest

/// Verifies structural, security, and dual-build invariants across all 14 native iOS adapter files
/// in `Sources/KioskIOS/` so regressions are caught on Linux CI as well as macOS/Xcode.
final class KioskIOSStructuralContractTests: XCTestCase {
    private static let expectedImplementationFiles: [String] = [
        "KeychainTokenStore.swift",
        "KioskWKWebViewAuthController.swift",
        "KioskURLSessionTransport.swift",
        "KioskNetworkingSessionProvider.swift",
        "KioskURLProtocol.swift",
        "KioskAirshipAdapter.swift",
        "KioskTextInputSanitizer.swift",
        "KioskOSSanitizer.swift",
        "KioskWindow.swift",
        "KioskLoginViewController.swift",
        "KioskLaneClosedViewController.swift",
        "UserDefaultsCrashRecordStore.swift",
        "KioskFilesystemSandboxInspector.swift",
        "KioskShellAssembly.swift",
    ]

    private var kioskIOSDirectory: URL {
        // Resolve repository root from this test file's path: Tests/KioskIOSTests/<file>.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent("KioskIOS", isDirectory: true)
    }

    private func readSource(_ fileName: String) throws -> String {
        let url = kioskIOSDirectory.appendingPathComponent(fileName)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testAll14ExpectedImplementationFilesExist() {
        let fileManager = FileManager.default
        for fileName in Self.expectedImplementationFiles {
            let path = kioskIOSDirectory.appendingPathComponent(fileName).path
            XCTAssertTrue(
                fileManager.fileExists(atPath: path),
                "Missing expected KioskIOS implementation file: \(fileName)"
            )
        }
    }

    func testAllNonAnchorFilesContainIOSUIKitPlatformGuard() throws {
        for fileName in Self.expectedImplementationFiles {
            let source = try readSource(fileName)
            XCTAssertTrue(
                source.contains("#if os(iOS) && canImport(UIKit)"),
                "\(fileName) must contain `#if os(iOS) && canImport(UIKit)`"
            )
        }
    }

    func testAllSiblingKioskImportsHaveImmediateCanImportGuard() throws {
        let importRegex = try NSRegularExpression(pattern: #"^\s*import\s+(Kiosk\w+)\b"#)

        for fileName in Self.expectedImplementationFiles {
            let source = try readSource(fileName)
            let lines = source.components(separatedBy: .newlines)

            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                guard let match = importRegex.firstMatch(in: line, range: range),
                      let modRange = Range(match.range(at: 1), in: line) else {
                    continue
                }
                let moduleName = String(line[modRange])
                XCTAssertGreaterThan(
                    index,
                    0,
                    "\(fileName): `import \(moduleName)` cannot be on line 1 without `#if canImport(\(moduleName))`"
                )
                let previousLine = lines[index - 1].trimmingCharacters(in: .whitespaces)
                XCTAssertEqual(
                    previousLine,
                    "#if canImport(\(moduleName))",
                    "\(fileName): line \(index + 1) `import \(moduleName)` must be immediately preceded by `#if canImport(\(moduleName))`"
                )
            }
        }
    }

    func testZeroForbiddenAPIsAcrossAllKioskIOSSources() throws {
        let globalForbiddenPatterns: [(String, String)] = [
            ("URLProtocol.registerClass", #"URLProtocol\s*\.\s*registerClass\s*\("#),
            ("URLSession.shared", #"URLSession\s*\.\s*shared\b"#),
            ("URLCache.shared", #"URLCache\s*\.\s*shared\b|\bsharedURLCache\b"#),
            ("HTTPCookieStorage.shared", #"HTTPCookieStorage\s*\.\s*shared\b|\bsharedHTTPCookieStorage\b"#),
            ("ASWebAuthenticationSession", #"\bASWebAuthenticationSession\b"#),
            ("SFSafariViewController", #"\bSFSafariViewController\b"#),
            ("WKWebsiteDataStore.default()", #"WKWebsiteDataStore\s*\.\s*default\s*\(\s*\)"#),
            ("kSecAttrAccessibleAlways", #"\bkSecAttrAccessibleAlways(?:ThisDeviceOnly)?\b"#),
            ("kSecAttrAccessibleAfterFirstUnlock (non-ThisDeviceOnly)", #"\bkSecAttrAccessibleAfterFirstUnlock\b(?!ThisDeviceOnly)"#),
            ("kSecAttrAccessibleWhenUnlocked (non-ThisDeviceOnly)", #"\bkSecAttrAccessibleWhenUnlocked\b(?!ThisDeviceOnly)"#),
            ("kSecAttrSynchronizable true", #"kSecAttrSynchronizable[^,\n]*:\s*(?:true|kCFBooleanTrue)\b"#),
            ("isChannelCaptureEnabled = true", #"isChannelCaptureEnabled\s*=\s*true"#),
            ("DispatchQueue.main.sync", #"DispatchQueue\s*\.\s*main\s*\.\s*sync\b"#),
            ("waitForCompletion", #"\bwaitForCompletion\b"#),
            ("RCTBridge(", #"\bRCTBridge\s*\("#),
            ("httpShouldSetCookies = true", #"httpShouldSetCookies\s*=\s*(?:true|YES)\b"#),
            ("httpCookieAcceptPolicy = .always", #"httpCookieAcceptPolicy\s*=\s*(?:\.always|NSHTTPCookieAcceptPolicyAlways)\b"#),
            ("business-flow native ViewController", #"class\s+\w*(?:Checkout|Cart|Attract|Payment|Receipt|Catalog)\w*ViewController\b"#),
            ("enabled text-input learning", #"(?:autocorrectionType|spellCheckingType|smartQuotesType|smartDashesType|smartInsertDeleteType|inlinePredictionType)\s*=\s*\.yes\b"#),
            ("enabled Writing Tools", #"writingToolsBehavior\s*=\s*(?:\.complete|\.default)\b"#),
            ("LockedBox with non-Sendable NSObjectProtocol", #"LockedBox<[^>]*\bNSObjectProtocol\b"#),
            ("URLProtocol @unchecked Sendable warning", #"class\s+KioskURLProtocol\s*:\s*URLProtocol\s*,\s*@unchecked\s+Sendable"#),
        ]

        let userDefaultsStandardRegex = try NSRegularExpression(
            pattern: #"UserDefaults\s*\.\s*standard\b|\bstandardUserDefaults\b"#
        )

        for fileName in Self.expectedImplementationFiles {
            let source = try readSource(fileName)
            let range = NSRange(source.startIndex..., in: source)

            for (label, pattern) in globalForbiddenPatterns {
                let regex = try NSRegularExpression(pattern: pattern)
                let match = regex.firstMatch(in: source, range: range)
                XCTAssertNil(
                    match,
                    "Forbidden pattern `\(label)` found in \(fileName)"
                )
            }

            if fileName != "UserDefaultsCrashRecordStore.swift" {
                let udMatch = userDefaultsStandardRegex.firstMatch(in: source, range: range)
                XCTAssertNil(
                    udMatch,
                    "Forbidden `UserDefaults.standard` reference found outside UserDefaultsCrashRecordStore.swift in \(fileName)"
                )
            }
        }
    }

    func testRequiredSecurityAndArchitectureInvariantsPresent() throws {
        let keychain = try readSource("KeychainTokenStore.swift")
        XCTAssertTrue(keychain.contains("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"))
        XCTAssertTrue(keychain.contains("kSecAttrSynchronizable"))
        XCTAssertTrue(keychain.contains("kCFBooleanFalse"))
        XCTAssertTrue(keychain.contains("SecItemAdd"))
        XCTAssertTrue(keychain.contains("SecItemCopyMatching"))
        XCTAssertTrue(keychain.contains("SecItemDelete"))

        let webView = try readSource("KioskWKWebViewAuthController.swift")
        XCTAssertTrue(webView.contains("WKWebsiteDataStore.nonPersistent()"))
        XCTAssertTrue(webView.contains("WKNavigationDelegate"))
        XCTAssertTrue(webView.contains("WKUIDelegate"))
        XCTAssertTrue(webView.contains("removeFromSuperview()"))
        XCTAssertTrue(webView.contains("webViewWebContentProcessDidTerminate("))
        XCTAssertTrue(webView.contains("isBeingPresented"))

        let airship = try readSource("KioskAirshipAdapter.swift")
        XCTAssertTrue(airship.contains("isChannelCaptureEnabled = false"))
        XCTAssertTrue(airship.contains("content-available"))
        XCTAssertTrue(airship.contains("AirshipBridge"))

        let textSanitizer = try readSource("KioskTextInputSanitizer.swift")
        XCTAssertTrue(textSanitizer.contains("autocorrectionType = .no"))
        XCTAssertTrue(textSanitizer.contains("spellCheckingType = .no"))
        XCTAssertTrue(textSanitizer.contains("smartQuotesType = .no"))
        XCTAssertTrue(textSanitizer.contains("smartDashesType = .no"))
        XCTAssertTrue(textSanitizer.contains("smartInsertDeleteType = .no"))
        XCTAssertTrue(textSanitizer.contains("textContentType = nil"))
        XCTAssertTrue(textSanitizer.contains("leadingBarButtonGroups = []"))
        XCTAssertTrue(textSanitizer.contains("trailingBarButtonGroups = []"))
        XCTAssertTrue(textSanitizer.contains("inlinePredictionType = .no"))
        XCTAssertTrue(textSanitizer.contains("writingToolsBehavior = .none"))

        let osSanitizer = try readSource("KioskOSSanitizer.swift")
        XCTAssertTrue(osSanitizer.contains("UIPasteboard.general.items = []"))
        XCTAssertTrue(osSanitizer.contains("AVSpeechSynthesizer"))
        XCTAssertTrue(osSanitizer.contains("stopSpeaking(at: .immediate)"))
        XCTAssertTrue(osSanitizer.contains("UIAccessibility.isVoiceOverRunning"))
        XCTAssertTrue(osSanitizer.contains("UIAccessibility.voiceOverStatusDidChangeNotification"))
        XCTAssertTrue(osSanitizer.contains("willResignActiveNotification"))
        XCTAssertTrue(osSanitizer.contains("didBecomeActiveNotification"))

        let window = try readSource("KioskWindow.swift")
        XCTAssertTrue(window.contains("override func sendEvent(_ event: UIEvent)"))
        XCTAssertTrue(window.contains("UITextField.textDidChangeNotification"))
        XCTAssertTrue(window.contains("UIAccessibility.elementFocusedNotification"))

        let sessionProvider = try readSource("KioskNetworkingSessionProvider.swift")
        XCTAssertTrue(sessionProvider.contains("URLSessionConfiguration.ephemeral"))
        XCTAssertTrue(sessionProvider.contains("httpShouldSetCookies = false"))
        XCTAssertTrue(sessionProvider.contains("httpCookieAcceptPolicy = .never"))
        XCTAssertTrue(sessionProvider.contains("httpCookieStorage = nil"))
        XCTAssertTrue(sessionProvider.contains("urlCache = nil"))
        XCTAssertTrue(sessionProvider.contains("protocolClasses"))

        let transport = try readSource("KioskURLSessionTransport.swift")
        XCTAssertTrue(transport.contains("KioskURLProtocol.markHandled("))

        let urlProtocol = try readSource("KioskURLProtocol.swift")
        XCTAssertTrue(urlProtocol.contains("DomainAllowlistPolicy"))
        XCTAssertTrue(urlProtocol.contains("CustomerNetworkPolicyEngine"))
        XCTAssertTrue(urlProtocol.contains("ReplayableBodyClassifier"))
        XCTAssertTrue(urlProtocol.contains("response.finalURL"))
        XCTAssertTrue(urlProtocol.contains("\"cache-control\""))

        let assembly = try readSource("KioskShellAssembly.swift")
        XCTAssertTrue(assembly.contains("verifyShiftImmediately()"))
        XCTAssertTrue(assembly.contains("KioskAuthError.notClockedIn"))
    }
}
