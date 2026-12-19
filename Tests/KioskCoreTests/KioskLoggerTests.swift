import Foundation
import XCTest
import KioskCore

final class KioskLoggerTests: XCTestCase {
    private struct DeterministicClock: MonotonicClock {
        let nowMonotonicMs: Int64
        let bootSessionId: String = "test-boot-id"
        func sleep(milliseconds: Int64) async throws {}
    }

    func testRedactsBearerTokensPlainCaseInsensitiveAndURLEncoded() {
        let input = "auth=Bearer secretTok123&next=bearer\tabc_XYZ-99&enc=Bearer%20tokEncoded1&plus=Bearer+tokPlus2&keep=ok"
        let redacted = KioskRedactor.redact(input)

        XCTAssertFalse(redacted.contains("secretTok123"))
        XCTAssertFalse(redacted.contains("abc_XYZ-99"))
        XCTAssertFalse(redacted.contains("tokEncoded1"))
        XCTAssertFalse(redacted.contains("tokPlus2"))
        XCTAssertTrue(redacted.contains("keep=ok"))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
    }

    func testRedactsCompactJWTsStandardAndGenericWithoutFalsePositives() {
        let signedJWT = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhc3NvYy0xMjM0In0.sigValue_123456"
        let unsignedJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJhc3NvYy0xMjM0In0."
        let genericJWT = "abcdefghijkl.mnopqrstuvwx.yz0123456789"
        let message = "tokens=\(signedJWT) \(unsignedJWT) \(genericJWT) event=kiosk.session.ended host=api.internal.example ver=1.2.3"

        let redacted = KioskRedactor.redact(message)
        XCTAssertFalse(redacted.contains("eyJhbGci"))
        XCTAssertFalse(redacted.contains("sigValue_123456"))
        XCTAssertFalse(redacted.contains("abcdefghijkl"))
        XCTAssertTrue(redacted.contains("kiosk.session.ended"))
        XCTAssertTrue(redacted.contains("api.internal.example"))
        XCTAssertTrue(redacted.contains("ver=1.2.3"))
    }

    func testRedactsJSONSensitiveKeysStringsAndNumbers() {
        let json = """
        {"access_token":"at-111","refreshToken":"rt-222","id_token":"it-333","code_verifier":"cv-444","client_secret":"cs-555","pin":1234,"cvv":987,"code":"auth-999","status_code":401,"storeId":"store-01"}
        """
        let redacted = KioskRedactor.redact(json)

        for secret in ["at-111", "rt-222", "it-333", "cv-444", "cs-555", "1234", "987", "auth-999"] {
            XCTAssertFalse(redacted.contains(secret), "Secret '\(secret)' leaked in \(redacted)")
        }
        XCTAssertTrue(redacted.contains("\"status_code\":401"))
        XCTAssertTrue(redacted.contains("\"storeId\":\"store-01\""))
    }

    func testRedactsQueryStringsAndFormBodies() {
        let callback = "com.company.kiosk://oauth/callback?code=AUTH_CODE_SECRET&state=csrf-ok"
        let redactedCallback = KioskRedactor.redact(callback)
        XCTAssertFalse(redactedCallback.contains("AUTH_CODE_SECRET"))
        XCTAssertTrue(redactedCallback.contains("code=[REDACTED]"))
        XCTAssertTrue(redactedCallback.contains("state=csrf-ok"))

        let formBody = "grant_type=refresh_token&refresh_token=RT_SECRET_99&code_verifier=VERIF_88&client_secret=CS_77&status_code=401"
        let redactedForm = KioskRedactor.redact(formBody)
        XCTAssertTrue(redactedForm.contains("grant_type=refresh_token"))
        XCTAssertTrue(redactedForm.contains("status_code=401"))
        XCTAssertFalse(redactedForm.contains("RT_SECRET_99"))
        XCTAssertFalse(redactedForm.contains("VERIF_88"))
        XCTAssertFalse(redactedForm.contains("CS_77"))
    }

    func testRedactsHTTPHeadersAndInlineKeyValuePairs() {
        let headers = """
        Authorization: Bearer tok-header-1
        Proxy-Authorization: Basic dXNlcjpwYXNz
        Cookie: sid=cookie-val; theme=dark
        Set-Cookie: sid=new-cookie; HttpOnly; Path=/
        X-Kiosk-Associate-State: ACTIVE
        """
        let redactedHeaders = KioskRedactor.redact(headers)
        XCTAssertFalse(redactedHeaders.contains("tok-header-1"))
        XCTAssertFalse(redactedHeaders.contains("dXNlcjpwYXNz"))
        XCTAssertFalse(redactedHeaders.contains("cookie-val"))
        XCTAssertFalse(redactedHeaders.contains("new-cookie"))
        XCTAssertTrue(redactedHeaders.contains("X-Kiosk-Associate-State: ACTIVE"))

        let inline = "Failed request Authorization: Basic dXNlcjpzZWNyZXQ, password=hunter2, pin: 4321, cvv=888"
        let redactedInline = KioskRedactor.redact(inline)
        XCTAssertFalse(redactedInline.contains("dXNlcjpzZWNyZXQ"))
        XCTAssertFalse(redactedInline.contains("hunter2"))
        XCTAssertFalse(redactedInline.contains("4321"))
        XCTAssertFalse(redactedInline.contains("888"))
    }

    func testRedactsFreeTextEmailsSSNsPANsAndPhonesWhilePreservingBenignText() {
        let text = """
        customer=jane.doe+pos@example.com ssn=123-45-6789 \
        pan1=4111111111111 pan2=378282246310005 pan3=4111 1111 1111 1111 pan4=4111-1111-1111-1111 pan5=4111111111111111111 \
        phone1=(555) 123-4567 phone2=+1-555-987-6543 \
        uuid=a5ef54b9-8f74-48e1-a2ef-4d4214e5637e date=2026-11-26 poll=300000 status_code=401 pkg=@internal/kiosk-host
        """
        let redacted = KioskRedactor.redact(text)

        for secret in [
            "jane.doe+pos@example.com",
            "123-45-6789",
            "4111111111111",
            "378282246310005",
            "4111 1111 1111 1111",
            "4111-1111-1111-1111",
            "4111111111111111111",
            "(555) 123-4567",
            "+1-555-987-6543",
        ] {
            XCTAssertFalse(redacted.contains(secret), "PII '\(secret)' leaked in \(redacted)")
        }

        XCTAssertTrue(redacted.contains("a5ef54b9-8f74-48e1-a2ef-4d4214e5637e"))
        XCTAssertTrue(redacted.contains("2026-11-26"))
        XCTAssertTrue(redacted.contains("300000"))
        XCTAssertTrue(redacted.contains("status_code=401"))
        XCTAssertTrue(redacted.contains("@internal/kiosk-host"))
    }

    func testLoggerCapturesRedactedEntriesFiltersLevelsStampsMonotonicMsAndScopesCategory() {
        let captured = LockedBox<[KioskLogEntry]>([])
        let logger = KioskLogger(
            category: "Auth",
            minimumLevel: .info,
            clock: DeterministicClock(nowMonotonicMs: 77_777),
            sink: { entry in
                captured.withLock { $0.append(entry) }
            }
        )

        logger.debug("should be filtered out")
        logger.info(
            "Exchanged code=SECRET_CODE for Bearer tok-abc",
            metadata: [
                "refresh_token": "raw-refresh-token",
                "user_email": "associate@example.com",
                "detail": "contact jane@example.com",
                "status_code": "200",
            ]
        )
        let scoped = logger.scoped(category: "Timeclock")
        scoped.warning("Poll failed")

        let entries = captured.read()
        XCTAssertEqual(entries.count, 2)

        let first = entries[0]
        XCTAssertEqual(first.level, .info)
        XCTAssertEqual(first.category, "Auth")
        XCTAssertEqual(first.monotonicMs, 77_777)
        XCTAssertFalse(first.message.contains("SECRET_CODE"))
        XCTAssertFalse(first.message.contains("tok-abc"))
        XCTAssertEqual(first.metadata["refresh_token"], "[REDACTED]")
        XCTAssertEqual(first.metadata["user_email"], "[REDACTED]")
        XCTAssertEqual(first.metadata["detail"], "contact [REDACTED]")
        XCTAssertEqual(first.metadata["status_code"], "200")

        let second = entries[1]
        XCTAssertEqual(second.level, .warning)
        XCTAssertEqual(second.category, "Timeclock")
        XCTAssertEqual(second.monotonicMs, 77_777)
    }

    func testKioskMetricDispatcherForwardsAndSanitizesSensitiveKeysAndStringValues() {
        struct EmittedMetric: Sendable, Equatable {
            let name: String
            let attributes: [String: KioskMetricValue]
        }

        let captured = LockedBox<[EmittedMetric]>([])
        let dispatcher = KioskMetricDispatcher(onHostMetric: { name, attributes in
            captured.withLock { $0.append(EmittedMetric(name: name, attributes: attributes)) }
        })

        dispatcher.emit(
            metric: .authTokenRefresh,
            attributes: [
                "accessToken": .string("raw-access-123"),
                "pin": .int(1234),
                "note": .string("Bearer tok-999 email=shopper@example.com ssn=123-45-6789"),
                "status_code": .int(200),
                "latency_ms": .double(42.5),
                "success": .bool(true),
                "store_id": .string("store-01"),
            ]
        )

        let metrics = captured.read()
        XCTAssertEqual(metrics.count, 1)
        let emitted = metrics[0]
        XCTAssertEqual(emitted.name, KioskMetricName.authTokenRefresh.rawValue)
        XCTAssertEqual(emitted.attributes["accessToken"], .string("[REDACTED]"))
        XCTAssertEqual(emitted.attributes["pin"], .string("[REDACTED]"))
        if case .string(let note) = emitted.attributes["note"] {
            XCTAssertFalse(note.contains("tok-999"))
            XCTAssertFalse(note.contains("shopper@example.com"))
            XCTAssertFalse(note.contains("123-45-6789"))
        } else {
            XCTFail("Expected sanitized string for 'note'")
        }
        XCTAssertEqual(emitted.attributes["status_code"], .int(200))
        XCTAssertEqual(emitted.attributes["latency_ms"], .double(42.5))
        XCTAssertEqual(emitted.attributes["success"], .bool(true))
        XCTAssertEqual(emitted.attributes["store_id"], .string("store-01"))
    }

    func testClosureTelemetrySinkRedactsAndHandlesNilAndNoOpSink() {
        let captured = LockedBox<[(String, [String: KioskMetricValue])]>([])

        let closureSink = ClosureTelemetrySink(handler: { name, attrs in
            captured.withLock { $0.append((name, attrs)) }
        })
        closureSink.emit(
            name: KioskMetricName.sessionEnded.rawValue,
            attributes: [
                "refresh_token": .string("super-secret-rt"),
                "reason": .string("COMPLETED for user@example.com"),
                "recovery_ms": .int(180),
            ]
        )

        let nilSink = ClosureTelemetrySink(handler: nil)
        nilSink.emit(name: "kiosk.session.activated")

        let noopSink = NoOpTelemetrySink()
        noopSink.emit(metric: .sessionActivated)

        let events = captured.read()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].0, "kiosk.session.ended")
        XCTAssertEqual(events[0].1["refresh_token"], .string("[REDACTED]"))
        XCTAssertEqual(events[0].1["reason"], .string("COMPLETED for [REDACTED]"))
        XCTAssertEqual(events[0].1["recovery_ms"], .int(180))
    }

    func testIsSensitiveKeyClassificationAndDispatcherConfigInit() {
        for sensitive in [
            "access_token", "accessToken", "refresh_token", "id_token", "authorization",
            "code", "code_verifier", "client_secret", "pin", "pan", "cvv", "ssn",
            "cookie", "set-cookie", "x-auth-token", "user_email", "customerPhone", "api_key",
        ] {
            XCTAssertTrue(KioskRedactor.isSensitiveKey(sensitive), "Expected sensitive key: \(sensitive)")
        }

        for benign in [
            "status_code", "error_code", "token_endpoint", "recovery_ms",
            "reason", "sessionId", "storeId", "kiosk_id",
        ] {
            XCTAssertFalse(KioskRedactor.isSensitiveKey(benign), "Expected non-sensitive key: \(benign)")
        }

        let metricBox = LockedBox<[(String, [String: KioskMetricValue])]>([])
        let logBox = LockedBox<[KioskLogEntry]>([])
        let config = KioskHostConfig(
            pfed: KioskHostConfig.PFedConfig(
                issuerUrl: URL(string: "https://sso.example.com")!,
                authorizationEndpoint: URL(string: "https://sso.example.com/auth")!,
                tokenEndpoint: URL(string: "https://sso.example.com/token")!,
                revocationEndpoint: URL(string: "https://sso.example.com/revoke")!,
                clientId: "cid",
                redirectUri: URL(string: "kiosk://cb")!,
                scopes: ["openid"]
            ),
            timeclock: KioskHostConfig.TimeclockConfig(
                statusEndpointUrl: URL(string: "https://ta.example.com/status")!
            ),
            network: KioskHostConfig.NetworkConfig(
                allowedInternalDomains: ["api.example.com"]
            ),
            device: KioskDeviceConfig(storeId: "s1", kioskId: "k1", terminalId: "t1", environment: .prod),
            onHostMetric: { name, attrs in
                metricBox.withLock { $0.append((name, attrs)) }
            }
        )
        let logger = KioskLogger(category: "Metrics", minimumLevel: .debug, sink: { entry in
            logBox.withLock { $0.append(entry) }
        })
        let dispatcher = KioskMetricDispatcher(config: config, logger: logger)
        dispatcher.emit(
            metric: .networkHostBlocked,
            attributes: [
                "host": .string("evil.example.com"),
                "client_secret": .string("secret-xyz"),
            ]
        )

        XCTAssertEqual(metricBox.read().count, 1)
        XCTAssertEqual(metricBox.read()[0].1["client_secret"], .string("[REDACTED]"))
        XCTAssertEqual(logBox.read().count, 1)
        XCTAssertEqual(logBox.read()[0].metadata["client_secret"], "[REDACTED]")

        let silentLogger = KioskLogger(minimumLevel: .debug, sink: KioskLogger.noopSink)
        silentLogger.error("error msg")
        silentLogger.fault("fault msg")
    }

    // MARK: - Iteration 2 Regression Tests

    func testRedactorLinearTimeReDoSResistanceOn100KBAdversarialInputs() {
        let clock = SystemMonotonicClock()
        let adversarialPayloads: [(name: String, input: String)] = [
            ("100KB a.", String(repeating: "a.", count: 50_000)),
            ("100KB 1-", String(repeating: "1-", count: 50_000)),
            ("100KB a. + @example", String(repeating: "a.", count: 50_000) + "@example"),
            ("100KB user@ + a.", "user@" + String(repeating: "a.", count: 50_000)),
            ("100KB 123- + a", String(repeating: "123-", count: 25_000) + "a"),
            ("100KB user@ + 11.", "user@" + String(repeating: "11.", count: 50_000)),
            ("100KB a@", String(repeating: "a@", count: 50_000)),
            ("100KB aaaaaaaaaaaa.", String(repeating: "aaaaaaaaaaaa.", count: 8_000) + "a"),
        ]

        for payload in adversarialPayloads {
            let startMs = clock.nowMonotonicMs
            let output = KioskRedactor.redact(payload.input)
            let elapsedMs = clock.nowMonotonicMs - startMs
            XCTAssertLessThan(
                elapsedMs,
                500,
                "ReDoS regression on '\(payload.name)': took \(elapsedMs) ms (must be < 500 ms)"
            )
            XCTAssertFalse(output.isEmpty)
        }

        // Verify genuine multi-label emails and sentence-final emails still redact cleanly
        XCTAssertEqual(KioskRedactor.redact("Contact user@sub.domain.co.uk"), "Contact [REDACTED]")
        XCTAssertEqual(KioskRedactor.redact("Contact john.doe+pos@retail.example.com."), "Contact [REDACTED].")
    }

    func testRedactsSentenceFinalJWTAlgNoneMinimalE30FivePartJWEAndPhones() {
        // Signed 3-part JWT followed by sentence period '.'
        let signedSentence =
            "JWT verification failed for eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhc3NvYy05OTk5IiwiZW1haWwiOiJzZWNyZXRAZXhhbXBsZS5jb20ifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c."
        XCTAssertEqual(KioskRedactor.redact(signedSentence), "JWT verification failed for [REDACTED].")

        // alg:none JWT followed by sentence period '.' ('..')
        let algNoneSentence =
            "Unsigned token rejected: eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0.eyJzdWIiOiJ1c2VyLTc3NyJ9.."
        XCTAssertEqual(KioskRedactor.redact(algNoneSentence), "Unsigned token rejected: [REDACTED].")

        // Minimal alg:none JWT with '{}' payload ('e30', 3 chars)
        XCTAssertEqual(KioskRedactor.redact("unsigned=eyJhbGciOiJub25lIn0.e30."), "unsigned=[REDACTED]")
        XCTAssertEqual(KioskRedactor.redact("unsigned=eyJhbGciOiJub25lIn0.e30.."), "unsigned=[REDACTED].")

        // 5-part compact JWE (standard RSA-OAEP and alg:dir with empty encrypted key, with & without trailing '.')
        let rsaJWE =
            "Encrypted payload eyJhbGciOiJSU0EtT0FFUCIsImVuYyI6IkEyNTZHQ00ifQ.OKOawDo13gRp2ojaHV7L.48V1_ALb6US04U3b.5eym8TW_c8SuK0ltJ3rp.XFBoMYUZodetZdvTiFvSkQ"
        XCTAssertEqual(KioskRedactor.redact(rsaJWE), "Encrypted payload [REDACTED]")
        XCTAssertEqual(KioskRedactor.redact(rsaJWE + "."), "Encrypted payload [REDACTED].")

        let dirJWE =
            "Direct JWE eyJhbGciOiJkaXIiLCJlbmMiOiJBMjU2R0NNIn0..48V1_ALb6US04U3b.5eym8TW_c8SuK0ltJ3rp.XFBoMYUZodetZdvTiFvSkQ."
        XCTAssertEqual(KioskRedactor.redact(dirJWE), "Direct JWE [REDACTED].")

        // Generic 3-part JWT followed by sentence period '.'
        XCTAssertEqual(
            KioskRedactor.redact("Seen abcdefghijkl.mnopqrstuvwx.yz0123456789."),
            "Seen [REDACTED]."
        )

        // Phone numbers followed by sentence period '.'
        XCTAssertEqual(KioskRedactor.redact("Call customer at 555-123-4567."), "Call customer at [REDACTED].")
        XCTAssertEqual(KioskRedactor.redact("Call customer at (555) 123-4567."), "Call customer at [REDACTED].")
        XCTAssertEqual(
            KioskRedactor.redact("Call customer at 555-123-4567. Thank you."),
            "Call customer at [REDACTED]. Thank you."
        )
        // Dotted multi-part versions are NOT redacted
        XCTAssertEqual(KioskRedactor.redact("ver=123.456.7890.1"), "ver=123.456.7890.1")
    }

    func testRedactsInlineMultiPairCookiesHyphenatedKeysAndURLEncodedDelimiters() {
        // Inline multi-pair Cookie & Set-Cookie
        XCTAssertEqual(
            KioskRedactor.redact("Request failed with Cookie: session=SECRET_C1; other=SECRET_C2"),
            "Request failed with Cookie: [REDACTED]"
        )
        XCTAssertEqual(
            KioskRedactor.redact("Response had Set-Cookie: sid=SECRET_SC1; csrf=SECRET_SC2; HttpOnly"),
            "Response had Set-Cookie: [REDACTED]"
        )
        XCTAssertEqual(
            KioskRedactor.redact("Headers {Cookie: session=S1; other=S2, X-Kiosk-Associate-State: ACTIVE}"),
            "Headers {Cookie: [REDACTED], X-Kiosk-Associate-State: ACTIVE}"
        )

        // Hyphenated and underscored sensitive JSON keys
        let hyphenJSON = """
        {"Proxy-Authorization":"Basic dXNlcjpwYXNz","X-Api-Key":"sk_live_999","x_api_key":"sk_under_1","xApiKey":"sk_camel_2","api-key":"sk_plain_3","access-token":"AT_HYPHEN","refresh-token":"RT_HYPHEN","id-token":"IT_HYPHEN","client-secret":"CS_HYPHEN","code-verifier":"CV_HYPHEN","card-number":"4111222233334444","pending-revocation-token":"PRT_HYPHEN","auth-code":"AC_HYPHEN","authorization-code":"AZC_HYPHEN","security-code":987,"social-security-number":"123-45-6789","status_code":401}
        """
        let redactedJSON = KioskRedactor.redact(hyphenJSON)
        for secret in [
            "dXNlcjpwYXNz", "sk_live_999", "sk_under_1", "sk_camel_2", "sk_plain_3",
            "AT_HYPHEN", "RT_HYPHEN", "IT_HYPHEN", "CS_HYPHEN", "CV_HYPHEN",
            "4111222233334444", "PRT_HYPHEN", "AC_HYPHEN", "AZC_HYPHEN", "987", "123-45-6789",
        ] {
            XCTAssertFalse(redactedJSON.contains(secret), "Secret '\(secret)' leaked in \(redactedJSON)")
        }
        XCTAssertTrue(redactedJSON.contains("\"status_code\":401"))

        // Line-start & inline X-Api-Key and Proxy-Authorization headers
        XCTAssertEqual(KioskRedactor.redact("X-Api-Key: sk_live_SECRET_APIKEY_1"), "X-Api-Key: [REDACTED]")
        XCTAssertEqual(
            KioskRedactor.redact("Sent X-Api-Key: sk_live_SECRET_APIKEY_2 to upstream"),
            "Sent X-Api-Key: [REDACTED] to upstream"
        )
        XCTAssertEqual(
            KioskRedactor.redact("Sent Proxy-Authorization: Basic dXNlcjpwYXNz upstream"),
            "Sent Proxy-Authorization: [REDACTED] upstream"
        )

        // URL-encoded secret delimiters (%3A, %3D, %26, %20)
        let urlEncBearer = KioskRedactor.redact("Authorization%3ABearer%20SECRET_URLENC_TOK")
        XCTAssertFalse(urlEncBearer.contains("SECRET_URLENC_TOK"))
        XCTAssertTrue(urlEncBearer.contains("[REDACTED]"))
        XCTAssertFalse(urlEncBearer.contains("[REDACTED]]"))

        let urlEncBearerWithNext = KioskRedactor.redact("Authorization%3ABearer%20SECRET_URLENC_TOK%26state%3Dabc123")
        XCTAssertFalse(urlEncBearerWithNext.contains("SECRET_URLENC_TOK"))
        XCTAssertTrue(urlEncBearerWithNext.contains("%26state%3Dabc123"))

        let urlEncCallback = KioskRedactor.redact(
            "redirect=myapp-kiosk%3A%2F%2Fcb%3Fcode%3DAUTH_CODE_ENC_999%26state%3Dabc123"
        )
        XCTAssertEqual(
            urlEncCallback,
            "redirect=myapp-kiosk%3A%2F%2Fcb%3Fcode%3D[REDACTED]%26state%3Dabc123"
        )

        let urlEncApiKey = KioskRedactor.redact("X-Api-Key%3Ask_live_URLENC_999%26ok%3D1")
        XCTAssertFalse(urlEncApiKey.contains("sk_live_URLENC_999"))
        XCTAssertTrue(urlEncApiKey.contains("%26ok%3D1"))

        XCTAssertEqual(KioskRedactor.redact("status_code%3D401"), "status_code%3D401")
    }

    func testRedactorZeroMarkerCorruptionStrictIdempotencyAndMetricToLoggerDoublePass() {
        // Exact single-pass marker integrity (zero '[REDACTED]]' or '[REDACTED]]]')
        XCTAssertEqual(KioskRedactor.redact("Authorization: Bearer SECRET_LINE"), "Authorization: [REDACTED]")
        XCTAssertEqual(KioskRedactor.redact("Failed Authorization: Bearer SECRET_IDEM"), "Failed Authorization: [REDACTED]")
        XCTAssertEqual(KioskRedactor.redact("Cookie: session=a; other=b"), "Cookie: [REDACTED]")
        XCTAssertEqual(
            KioskRedactor.redact("token=eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456789"),
            "token=[REDACTED]"
        )

        // Strict idempotency: redact(redact(x)) == redact(x) across all redaction categories
        let corpus: [String] = [
            "Authorization: Bearer SECRET_LINE",
            "Proxy-Authorization: Basic dXNlcjpwYXNz",
            "X-Api-Key: sk_live_12345",
            "Failed Authorization: Bearer SECRET_IDEM",
            "Sent X-Api-Key: sk_live_98765 to upstream",
            "Cookie: session=a; other=b",
            "Request failed with Cookie: session=SECRET_C1; other=SECRET_C2",
            "Response had Set-Cookie: sid=SECRET_SC1; csrf=SECRET_SC2; HttpOnly",
            "Bearer SECRET_A",
            "Authorization%3ABearer%20SECRET_URLENC_TOK",
            "Authorization%3ABearer%20SECRET_URLENC_TOK%26state%3Dok",
            "code=SECRET_B",
            "code=\"SECRET_B\"",
            "redirect=myapp-kiosk%3A%2F%2Fcb%3Fcode%3DAUTH_CODE_ENC_999%26state%3Dabc123",
            "token: SECRET_C",
            "token=eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456789",
            "{\"access-token\":\"AT\",\"Proxy-Authorization\":\"Basic xyz\",\"pin\":1234,\"status_code\":401}",
            "JWT verification failed for eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456789.",
            "Unsigned token rejected: eyJhbGciOiJub25lIn0.e30..",
            "Call customer at (555) 123-4567.",
            "Contact jane.doe@example.com.",
            "ssn=123-45-6789 pan=4111-1111-1111-1111",
            "(Authorization: Bearer SECRET_PAREN)",
        ]

        for sample in corpus {
            let once = KioskRedactor.redact(sample)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            XCTAssertFalse(once.contains("[REDACTED]]"), "Corrupted marker on single pass for '\(sample)': '\(once)'")
            XCTAssertEqual(twice, once, "Non-idempotent redaction on pass 2 for '\(sample)': '\(once)' vs '\(twice)'")
            XCTAssertEqual(thrice, once, "Non-idempotent redaction on pass 3 for '\(sample)'")
        }

        // KioskMetricDispatcher forwarding into KioskLogger (real production double-pass)
        let metricCaptured = LockedBox<[String: KioskMetricValue]>([:])
        let logCaptured = LockedBox<[KioskLogEntry]>([])
        let logger = KioskLogger(category: "Metrics", minimumLevel: .debug, sink: { entry in
            logCaptured.withLock { $0.append(entry) }
        })
        let dispatcher = KioskMetricDispatcher(
            onHostMetric: { _, attrs in
                metricCaptured.write(attrs)
            },
            logger: logger
        )
        dispatcher.emit(
            metric: .authTokenRefresh,
            attributes: [
                "detail": .string(
                    "JWT=eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456789 email=shopper@example.com Bearer SECRET_TOK"
                ),
            ]
        )

        let expectedClean = "JWT=[REDACTED] email=[REDACTED] Bearer [REDACTED]"
        XCTAssertEqual(metricCaptured.read()["detail"], .string(expectedClean))
        let loggedDetail = logCaptured.read().first?.metadata["detail"]
        XCTAssertEqual(loggedDetail, expectedClean)
        XCTAssertFalse(loggedDetail?.contains("[REDACTED]]") ?? true)
    }

    func testAll20CanonicalMetricsAndBenignOperationalStringsPassThroughUntouched() {
        XCTAssertEqual(KioskMetricName.allCases.count, 20)
        for metric in KioskMetricName.allCases {
            XCTAssertEqual(
                KioskRedactor.redact(metric.rawValue),
                metric.rawValue,
                "Metric name '\(metric.rawValue)' was modified by KioskRedactor"
            )
        }

        let benignStrings = [
            "status_code=401",
            "{\"status_code\": 401}",
            "grant_type=refresh_token",
            "X-Kiosk-Associate-State: ACTIVE",
            "X-Kiosk-Associate-State: DRAINING",
            "a5ef54b9-8f74-48e1-a2ef-4d4214e5637e",
            "2026-11-26T21:30:00Z",
            "@internal/kiosk-host",
            "api.internal.example",
            "storeId=store-0102&kioskId=kiosk-07",
            "error_code=503",
        ]
        for benign in benignStrings {
            XCTAssertEqual(
                KioskRedactor.redact(benign),
                benign,
                "Benign string '\(benign)' was altered by KioskRedactor"
            )
        }
    }

    // MARK: - Iteration 3 Regression Tests

    func testRedactorResistsICUStackOverflowAcrossAllValueRegexesAt500KBAndInlineCookieScaling() {
        let pad500K = String(repeating: "x", count: 500_000)
        let tail = "SECRET_TAIL"

        let cases: [(name: String, input: String, expected: String)] = [
            (
                "lineHeader Cookie 500KB",
                "Cookie: \(pad500K)\(tail)",
                "Cookie: [REDACTED]"
            ),
            (
                "inlineCookieHeader single 500KB",
                "prefix Cookie: \(pad500K)\(tail)",
                "prefix Cookie: [REDACTED]"
            ),
            (
                "inlineCookieHeader multi-pair 500KB",
                "prefix Cookie: " + String(repeating: "a=1; ", count: 100_000) + "b=\(tail)",
                "prefix Cookie: [REDACTED]"
            ),
            (
                "bearerRegex 500KB",
                "Bearer \(pad500K)\(tail)",
                "Bearer [REDACTED]"
            ),
            (
                "keyEqualsRegex unquoted 500KB",
                "access_token=\(pad500K)\(tail)",
                "access_token=[REDACTED]"
            ),
            (
                "keyEqualsRegex quoted 500KB",
                "access_token=\"\(pad500K)\(tail)\"",
                "access_token=[REDACTED]"
            ),
            (
                "urlEncodedHeaderRegex 500KB",
                "Authorization%3ABasic%20\(pad500K)\(tail)",
                "Authorization%3A[REDACTED]"
            ),
            (
                "urlEncodedCookieRegex 500KB",
                "prefix Cookie%3Asession%3D\(pad500K)\(tail)%26ok%3D1",
                "prefix Cookie%3A[REDACTED]%26ok%3D1"
            ),
            (
                "inlineAuthHeaderRegex 500KB",
                "Failed Authorization: Basic \(pad500K)\(tail)",
                "Failed Authorization: [REDACTED]"
            ),
            (
                "inlineKeyColonRegex unquoted 500KB",
                "Failed access_token: \(pad500K)\(tail)",
                "Failed access_token: [REDACTED]"
            ),
            (
                "inlineKeyColonRegex quoted 500KB",
                "Failed access_token: \"\(pad500K)\(tail)\"",
                "Failed access_token: [REDACTED]"
            ),
            (
                "jsonStringRegex 500KB",
                #"{"access_token":""# + pad500K + tail + #""}"#,
                #"{"access_token":"[REDACTED]"}"#
            ),
            (
                "escapedJsonStringRegex 500KB",
                #"{"raw":"{\"access_token\":\""# + pad500K + tail + #"\"}"}"#,
                #"{"raw":"{\"access_token\":\"[REDACTED]\"}"}"#
            ),
        ]

        let clock = SystemMonotonicClock()
        for testCase in cases {
            let startMs = clock.nowMonotonicMs
            let redacted = KioskRedactor.redact(testCase.input)
            let elapsedMs = clock.nowMonotonicMs - startMs
            XCTAssertFalse(
                redacted.contains(tail),
                "ICU stack overflow leak in '\(testCase.name)' (output len=\(redacted.count))"
            )
            XCTAssertEqual(redacted, testCase.expected, "Unexpected output for '\(testCase.name)'")
            XCTAssertEqual(KioskRedactor.redact(redacted), redacted, "Non-idempotent for '\(testCase.name)'")
            XCTAssertLessThan(elapsedMs, 1_500, "Slow redaction on 500KB '\(testCase.name)': \(elapsedMs) ms")
        }

        // Exact inline multi-pair Cookie torture test (260 KB -> 25-byte exact output, linear scaling)
        let cookie10K = "prefix " + String(repeating: "Cookie: a=1; ", count: 10_000)
        let cookie20K = "prefix " + String(repeating: "Cookie: a=1; ", count: 20_000)

        let t10Start = clock.nowMonotonicMs
        let out10K = KioskRedactor.redact(cookie10K)
        let elapsed10K = clock.nowMonotonicMs - t10Start

        let t20Start = clock.nowMonotonicMs
        let out20K = KioskRedactor.redact(cookie20K)
        let elapsed20K = clock.nowMonotonicMs - t20Start

        XCTAssertEqual(out10K, "prefix Cookie: [REDACTED]")
        XCTAssertEqual(out20K, "prefix Cookie: [REDACTED]")
        XCTAssertLessThan(elapsed10K, 500, "10K inline cookies too slow: \(elapsed10K) ms")
        XCTAssertLessThan(elapsed20K, 500, "20K inline cookies too slow: \(elapsed20K) ms")
    }

    func testRedactsAllURLEncodedBypassesRepeatedSpacesPct3DAndEncodedCookies() {
        let expectations: [(input: String, expected: String, forbidden: [String])] = [
            (
                "Bearer%20%20SECRET_TOK",
                "Bearer [REDACTED]",
                ["SECRET_TOK"]
            ),
            (
                "Bearer++SECRET_TOK",
                "Bearer [REDACTED]",
                ["SECRET_TOK"]
            ),
            (
                "Authorization%3ABearer%20%20SECRET_TOK",
                "Authorization%3A[REDACTED]",
                ["SECRET_TOK"]
            ),
            (
                "Authorization%3A%20%20Bearer%20%20SECRET_TOK",
                "Authorization%3A%20%20[REDACTED]",
                ["SECRET_TOK"]
            ),
            (
                "Authorization%3ABasic%20%20dXNlcjpwYXNz",
                "Authorization%3A[REDACTED]",
                ["dXNlcjpwYXNz"]
            ),
            (
                "Authorization%3A%20%20Basic%20%20dXNlcjpwYXNz%26ok%3D1",
                "Authorization%3A%20%20[REDACTED]%26ok%3D1",
                ["dXNlcjpwYXNz"]
            ),
            (
                "body%3Drefresh_token%3DSECRET_RT%26client_id%3Dpos",
                "body%3Drefresh_token%3D[REDACTED]%26client_id%3Dpos",
                ["SECRET_RT"]
            ),
            (
                "body%3DAuthorization%3ABasic%20%20dXNlcjpwYXNz%26ok%3D1",
                "body%3DAuthorization%3A[REDACTED]%26ok%3D1",
                ["dXNlcjpwYXNz"]
            ),
            (
                "Cookie%3Asession%3DSECRET_C1%3B%20other%3DSECRET_C2",
                "Cookie%3A[REDACTED]",
                ["SECRET_C1", "SECRET_C2"]
            ),
            (
                "Set-Cookie%3Asid%3DSECRET_SC1%26ok%3D1",
                "Set-Cookie%3A[REDACTED]%26ok%3D1",
                ["SECRET_SC1"]
            ),
            (
                "Cookie%3A%20token%3DSECRET_1%3B%20other%3DSECRET_2%26ok%3D1",
                "Cookie%3A%20[REDACTED]%26ok%3D1",
                ["SECRET_1", "SECRET_2"]
            ),
            (
                "body%3DSet-Cookie%3Asid%3DSECRET_SC1%3B%20Path%3D%2F%0D%0AX-Ok%3A1",
                "body%3DSet-Cookie%3A[REDACTED]%0D%0AX-Ok%3A1",
                ["SECRET_SC1"]
            ),
        ]

        for item in expectations {
            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            for secret in item.forbidden {
                XCTAssertFalse(once.contains(secret), "Secret '\(secret)' leaked in '\(once)'")
            }
            XCTAssertFalse(once.contains("[REDACTED]]"), "Marker corruption in '\(once)'")
            XCTAssertEqual(once, item.expected, "Unexpected redaction for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")
        }

        // Benign URL-encoded parameters stay untouched
        XCTAssertEqual(
            KioskRedactor.redact("grant_type%3Drefresh_token%26client_id%3Dpos"),
            "grant_type%3Drefresh_token%26client_id%3Dpos"
        )
        XCTAssertEqual(KioskRedactor.redact("status_code%3D401"), "status_code%3D401")
    }

    func testRedactsEscapedNestedJSONStringsEscapedQuotesNumbersAndPreservesValidJSON() throws {
        let escapedCorpus: [(input: String, expected: String, forbidden: [String])] = [
            (
                #"{"raw":"{\"access_token\":\"SECRET_AT\",\"refresh_token\":\"SECRET_RT\"}"}"#,
                #"{"raw":"{\"access_token\":\"[REDACTED]\",\"refresh_token\":\"[REDACTED]\"}"}"#,
                ["SECRET_AT", "SECRET_RT"]
            ),
            (
                #"{"payload":"{\"access_token\":\"SECRET_ESCAPED_JSON_1\",\"X-Api-Key\":\"sk_live_ESC_2\",\"status_code\":401}"}"#,
                #"{"payload":"{\"access_token\":\"[REDACTED]\",\"X-Api-Key\":\"[REDACTED]\",\"status_code\":401}"}"#,
                ["SECRET_ESCAPED_JSON_1", "sk_live_ESC_2"]
            ),
            (
                #"{"raw":"{\"access_token\":\"abc\\\"def\",\"ok\":\"1\"}"}"#,
                #"{"raw":"{\"access_token\":\"[REDACTED]\",\"ok\":\"1\"}"}"#,
                ["abc", "def"]
            ),
            (
                #"{"raw":"{\"pin\":1234,\"cvv\":987,\"status_code\":401}"}"#,
                #"{"raw":"{\"pin\":\"[REDACTED]\",\"cvv\":\"[REDACTED]\",\"status_code\":401}"}"#,
                ["1234", "987"]
            ),
            (
                #"{"raw":"{\"Authorization\":\"Bearer SECRET_BEARER\",\"msg\":\"Bearer SECRET_MSG\",\"storeId\":\"store-01\"}"}"#,
                #"{"raw":"{\"Authorization\":\"[REDACTED]\",\"msg\":\"Bearer [REDACTED]\",\"storeId\":\"store-01\"}"}"#,
                ["SECRET_BEARER", "SECRET_MSG"]
            ),
        ]

        for item in escapedCorpus {
            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            for secret in item.forbidden {
                XCTAssertFalse(once.contains(secret), "Secret '\(secret)' leaked in '\(once)'")
            }
            XCTAssertFalse(once.contains("[REDACTED]]"), "Marker corruption in '\(once)'")
            XCTAssertEqual(once, item.expected, "Unexpected escaped JSON redaction for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")
        }

        // Genuine JSONSerialization double-encoded round-trip (including inner quote, trailing backslash, and numeric pin)
        let innerObj: [String: Any] = [
            "access_token": #"secret"with\quote"#,
            "refresh_token": #"ends_with_slash\"#,
            "pin": 4321,
            "status_code": 401,
            "storeId": "store-01",
        ]
        let innerData = try JSONSerialization.data(withJSONObject: innerObj, options: [.sortedKeys])
        let innerString = try XCTUnwrap(String(data: innerData, encoding: .utf8))
        let outerObj: [String: Any] = ["raw": innerString]
        let outerData = try JSONSerialization.data(withJSONObject: outerObj, options: [.sortedKeys])
        let outerJSON = try XCTUnwrap(String(data: outerData, encoding: .utf8))

        let redactedOuterJSON = KioskRedactor.redact(outerJSON)
        XCTAssertFalse(redactedOuterJSON.contains("secret"))
        XCTAssertFalse(redactedOuterJSON.contains("ends_with_slash"))
        XCTAssertFalse(redactedOuterJSON.contains("4321"))
        XCTAssertEqual(KioskRedactor.redact(redactedOuterJSON), redactedOuterJSON)

        // Verify BOTH outer JSON and inner nested JSON remain valid parseable JSON after redaction
        let parsedOuter = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(redactedOuterJSON.utf8)) as? [String: Any]
        )
        let parsedInnerString = try XCTUnwrap(parsedOuter["raw"] as? String)
        let parsedInner = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(parsedInnerString.utf8)) as? [String: Any]
        )
        XCTAssertEqual(parsedInner["access_token"] as? String, "[REDACTED]")
        XCTAssertEqual(parsedInner["refresh_token"] as? String, "[REDACTED]")
        XCTAssertEqual(parsedInner["pin"] as? String, "[REDACTED]")
        XCTAssertEqual(parsedInner["status_code"] as? Int, 401)
        XCTAssertEqual(parsedInner["storeId"] as? String, "store-01")
    }

    // MARK: - Iteration 4 Regression Tests

    func testRedactsDEFECT8QuotedAndJSONStartInlineHeadersAndKeyColonPreservingValidJSON() throws {
        struct Defect8Case {
            let input: String
            let expected: String
            let forbidden: [String]
            let validateOuterJSON: Bool
            let validateInnerJSONKey: String?
        }

        let cases: [Defect8Case] = [
            Defect8Case(
                input: #"{"msg":"Authorization: Basic dXNlcjpwYXNz"}"#,
                expected: #"{"msg":"Authorization: [REDACTED]"}"#,
                forbidden: ["dXNlcjpwYXNz"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"Proxy-Authorization: Basic dXNlcjpwYXNz"}"#,
                expected: #"{"msg":"Proxy-Authorization: [REDACTED]"}"#,
                forbidden: ["dXNlcjpwYXNz"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"Cookie: session=SECRET_C1; other=SECRET_C2"}"#,
                expected: #"{"msg":"Cookie: [REDACTED]"}"#,
                forbidden: ["SECRET_C1", "SECRET_C2"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"Set-Cookie: sid=SECRET_SC1; HttpOnly; Path=/"}"#,
                expected: #"{"msg":"Set-Cookie: [REDACTED]"}"#,
                forbidden: ["SECRET_SC1"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"X-Api-Key: sk_live_SECRET_999"}"#,
                expected: #"{"msg":"X-Api-Key: [REDACTED]"}"#,
                forbidden: ["sk_live_SECRET_999"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"access_token: SECRET_AT_123"}"#,
                expected: #"{"msg":"access_token: [REDACTED]"}"#,
                forbidden: ["SECRET_AT_123"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"password: hunter2"}"#,
                expected: #"{"msg":"password: [REDACTED]"}"#,
                forbidden: ["hunter2"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"pin: 4321"}"#,
                expected: #"{"msg":"pin: [REDACTED]"}"#,
                forbidden: ["4321"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"raw":"{\"msg\":\"Authorization: Basic dXNlcjpwYXNz\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Authorization: [REDACTED]\"}"}"#,
                forbidden: ["dXNlcjpwYXNz"],
                validateOuterJSON: true,
                validateInnerJSONKey: "raw"
            ),
            Defect8Case(
                input: #"{"raw":"{\"msg\":\"Cookie: session=SECRET_C1; other=SECRET_C2\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Cookie: [REDACTED]\"}"}"#,
                forbidden: ["SECRET_C1", "SECRET_C2"],
                validateOuterJSON: true,
                validateInnerJSONKey: "raw"
            ),
            Defect8Case(
                input: #"{"raw":"{\"msg\":\"X-Api-Key: sk_live_SECRET_999\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"X-Api-Key: [REDACTED]\"}"}"#,
                forbidden: ["sk_live_SECRET_999"],
                validateOuterJSON: true,
                validateInnerJSONKey: "raw"
            ),
            Defect8Case(
                input: #"{"raw":"{\"msg\":\"access_token: SECRET_AT_123\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"access_token: [REDACTED]\"}"}"#,
                forbidden: ["SECRET_AT_123"],
                validateOuterJSON: true,
                validateInnerJSONKey: "raw"
            ),
            Defect8Case(
                input: "header='Cookie: session=SECRET_SQ1; b=SECRET_SQ2'",
                expected: "header='Cookie: [REDACTED]'",
                forbidden: ["SECRET_SQ1", "SECRET_SQ2"],
                validateOuterJSON: false,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: "header='Authorization: Basic dXNlcjpwYXNz'",
                expected: "header='Authorization: [REDACTED]'",
                forbidden: ["dXNlcjpwYXNz"],
                validateOuterJSON: false,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"header="X-Api-Key: sk_live_DQ_1""#,
                expected: #"header="X-Api-Key: [REDACTED]""#,
                forbidden: ["sk_live_DQ_1"],
                validateOuterJSON: false,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"X-Kiosk-Associate-State: ACTIVE","error_code":503,"status_code":401}"#,
                expected: #"{"msg":"X-Kiosk-Associate-State: ACTIVE","error_code":503,"status_code":401}"#,
                forbidden: [],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"Authorization: Bearer SECRET_BEARER_Q"}"#,
                expected: #"{"msg":"Authorization: [REDACTED]"}"#,
                forbidden: ["SECRET_BEARER_Q"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"Cookie: token=SECRET_1; sid=SECRET_2"}"#,
                expected: #"{"msg":"Cookie: [REDACTED]"}"#,
                forbidden: ["SECRET_1", "SECRET_2"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            // Q3 escaped-quoted values inside outer JSON
            Defect8Case(
                input: #"{"msg":"access_token=\"SECRET_IN_ESC\""}"#,
                expected: #"{"msg":"access_token=[REDACTED]"}"#,
                forbidden: ["SECRET_IN_ESC"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"password: \"hunter 2 with spaces\""}"#,
                expected: #"{"msg":"password: [REDACTED]"}"#,
                forbidden: ["hunter 2 with spaces"],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            // Empty-value enclosing-quote guards (must never corrupt JSON!)
            Defect8Case(
                input: #"{"msg":"password: ","other":"ok"}"#,
                expected: #"{"msg":"password: ","other":"ok"}"#,
                forbidden: [],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"msg":"password=","other":"ok"}"#,
                expected: #"{"msg":"password=","other":"ok"}"#,
                forbidden: [],
                validateOuterJSON: true,
                validateInnerJSONKey: nil
            ),
            Defect8Case(
                input: #"{"raw":"{\"msg\":\"password: \",\"other\":\"ok\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"password: \",\"other\":\"ok\"}"}"#,
                forbidden: [],
                validateOuterJSON: true,
                validateInnerJSONKey: "raw"
            ),
            Defect8Case(
                input: "header='password: ', other='ok'",
                expected: "header='password: ', other='ok'",
                forbidden: [],
                validateOuterJSON: false,
                validateInnerJSONKey: nil
            ),
        ]

        for item in cases {
            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            for secret in item.forbidden {
                XCTAssertFalse(once.contains(secret), "DEFECT-8 leak '\(secret)' in '\(once)'")
            }
            XCTAssertFalse(once.contains("[REDACTED]]"), "Marker corruption in '\(once)'")
            XCTAssertEqual(once, item.expected, "Unexpected DEFECT-8 output for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")

            if item.validateOuterJSON {
                let outer = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(once.utf8)) as? [String: Any],
                    "Invalid outer JSON after redaction: \(once)"
                )
                if let innerKey = item.validateInnerJSONKey {
                    let innerStr = try XCTUnwrap(outer[innerKey] as? String)
                    _ = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: Data(innerStr.utf8)) as? [String: Any],
                        "Invalid inner JSON after redaction: \(innerStr)"
                    )
                }
            }
        }
    }

    func testRedactsDEFECT9URLEncodedMultilineCRLFAndTabBypasses() {
        let cases: [(input: String, expected: String, forbidden: [String])] = [
            (
                "X-Ok%3A1%0D%0AAuthorization%3ABasic%20dXNlcjpwYXNz",
                "X-Ok%3A1%0D%0AAuthorization%3A[REDACTED]",
                ["dXNlcjpwYXNz"]
            ),
            (
                "X-Ok%3A1%0D%0ACookie%3Asession%3DSECRET_C1%3B%20other%3DSECRET_C2",
                "X-Ok%3A1%0D%0ACookie%3A[REDACTED]",
                ["SECRET_C1", "SECRET_C2"]
            ),
            (
                "X-Ok%3A1%0D%0ASet-Cookie%3Asid%3DSECRET_SC1",
                "X-Ok%3A1%0D%0ASet-Cookie%3A[REDACTED]",
                ["SECRET_SC1"]
            ),
            (
                "X-Ok%3A1%0D%0AX-Api-Key%3Ask_live_12345",
                "X-Ok%3A1%0D%0AX-Api-Key%3A[REDACTED]",
                ["sk_live_12345"]
            ),
            (
                "line1%0Aaccess_token%3DSECRET_AT%26ok%3D1",
                "line1%0Aaccess_token%3D[REDACTED]%26ok%3D1",
                ["SECRET_AT"]
            ),
            (
                "line1%0ABearer%20SECRET_TOK",
                "line1%0ABearer [REDACTED]",
                ["SECRET_TOK"]
            ),
            (
                "line1%0DBearer%20SECRET_CR_BEARER",
                "line1%0DBearer [REDACTED]",
                ["SECRET_CR_BEARER"]
            ),
            (
                "Bearer%09SECRET_TAB",
                "Bearer [REDACTED]",
                ["SECRET_TAB"]
            ),
            (
                "x%3a1%0d%0aAuthorization%3a%09Bearer%09SECRET_LC%0d%0aCookie%3asid%3dSECRET_LC2%0d%0aX-Safe%3aok",
                "x%3a1%0d%0aAuthorization%3a%09[REDACTED]%0d%0aCookie%3a[REDACTED]%0d%0aX-Safe%3aok",
                ["SECRET_LC", "SECRET_LC2"]
            ),
            (
                "Host%3Aapi.example.com%0D%0AAuthorization%3ABasic%20SECRET_1%0D%0ACookie%3Aa%3DSECRET_2%0D%0AX-Api-Key%3ASECRET_3%0D%0AX-Kiosk-Associate-State%3AACTIVE",
                "Host%3Aapi.example.com%0D%0AAuthorization%3A[REDACTED]%0D%0ACookie%3A[REDACTED]%0D%0AX-Api-Key%3A[REDACTED]%0D%0AX-Kiosk-Associate-State%3AACTIVE",
                ["SECRET_1", "SECRET_2", "SECRET_3"]
            ),
            (
                "a%09refresh_token%3DSECRET_TAB_RT%26ok%3D1",
                "a%09refresh_token%3D[REDACTED]%26ok%3D1",
                ["SECRET_TAB_RT"]
            ),
            (
                "line1%0AeyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456%0D%0Aok=1",
                "line1%0A[REDACTED]%0D%0Aok=1",
                ["eyJhbGciOiJSUzI1NiJ9", "sig123456"]
            ),
            (
                "t%3Dabcdefghijkl.mnopqrstuvwx.yz0123456789%26ok%3D1",
                "t%3D[REDACTED]%26ok%3D1",
                ["abcdefghijkl", "yz0123456789"]
            ),
            (
                "X-Ok%3A1%0D%0Apassword%3Ahunter2%0D%0AX-End%3A1",
                "X-Ok%3A1%0D%0Apassword%3A[REDACTED]%0D%0AX-End%3A1",
                ["hunter2"]
            ),
        ]

        for item in cases {
            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            for secret in item.forbidden {
                XCTAssertFalse(once.contains(secret), "DEFECT-9 leak '\(secret)' in '\(once)'")
            }
            XCTAssertFalse(once.contains("[REDACTED]]"), "Marker corruption in '\(once)'")
            XCTAssertEqual(once, item.expected, "Unexpected DEFECT-9 output for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")
        }
    }

    func testRedactorDEFECT10ZeroStackOverflowAndLinearTimeOnTriggerDenseAnd1MBNonValuePayloads() {
        let tail = "SECRET_TAIL"
        let clock = SystemMonotonicClock()

        let vectors: [(name: String, input: String, expected: String)] = [
            // 10+ Trigger-dense value vectors (500 KB - 1.05 MB)
            (
                "inlineKeyColon [x 500KB",
                "Failed access_token: " + String(repeating: "[x", count: 250_000) + tail,
                "Failed access_token: [REDACTED]"
            ),
            (
                "inlineCookieHeader [x 500KB",
                "prefix Cookie: " + String(repeating: "[x", count: 250_000) + tail,
                "prefix Cookie: [REDACTED]"
            ),
            (
                "inlineAuthHeader [x 500KB",
                "Failed Authorization: Basic " + String(repeating: "[x", count: 250_000) + tail,
                "Failed Authorization: [REDACTED]"
            ),
            (
                "keyEquals %2B 600KB",
                "access_token=" + String(repeating: "%2B", count: 200_000) + tail + "&ok=1",
                "access_token=[REDACTED]&ok=1"
            ),
            (
                "urlEncodedCookie %2F 600KB",
                "prefix Cookie%3Asession%3D" + String(repeating: "%2F", count: 200_000) + tail + "%26ok%3D1",
                "prefix Cookie%3A[REDACTED]%26ok%3D1"
            ),
            (
                "urlEncodedHeader %2F 600KB",
                "Authorization%3ABasic%20" + String(repeating: "%2F", count: 200_000) + tail + "%26ok%3D1",
                "Authorization%3A[REDACTED]%26ok%3D1"
            ),
            (
                "bearer body %2F 750KB",
                "Bearer " + String(repeating: "%2F", count: 250_000) + tail,
                "Bearer [REDACTED]"
            ),
            (
                "bearer sep %20 1.05MB",
                "Bearer" + String(repeating: "%20", count: 350_000) + tail,
                "Bearer [REDACTED]"
            ),
            (
                "bearer sep %09 1.05MB",
                "Bearer" + String(repeating: "%09", count: 350_000) + tail,
                "Bearer [REDACTED]"
            ),
            (
                "escapedJsonString \\\\n 750KB",
                #"{"raw":"{\"access_token\":\""# + String(repeating: #"\\n"#, count: 250_000) + tail + #"\"}"}"#,
                #"{"raw":"{\"access_token\":\"[REDACTED]\"}"}"#
            ),
            (
                "jsonString \\n 1MB",
                #"{"access_token":""# + String(repeating: #"\n"#, count: 500_000) + tail + #""}"#,
                #"{"access_token":"[REDACTED]"}"#
            ),
            // 6 Non-value 500KB - 1MB stress vectors
            (
                "lineHeader spaces 600KB",
                String(repeating: " ", count: 200_000) + "Authorization" + String(repeating: " ", count: 200_000) + ":" + String(repeating: " ", count: 200_000) + tail,
                String(repeating: " ", count: 200_000) + "Authorization" + String(repeating: " ", count: 200_000) + ":" + String(repeating: " ", count: 200_000) + "[REDACTED]"
            ),
            (
                "jwtEyJ 3-part 1MB",
                "eyJ" + String(repeating: "a", count: 500_000) + "." + String(repeating: "b", count: 500_000) + "." + tail,
                "[REDACTED]"
            ),
            (
                "jwtEyJ 5-part JWE 1MB",
                "eyJ" + String(repeating: "a", count: 250_000) + "." + String(repeating: "b", count: 250_000) + "." + String(repeating: "c", count: 250_000) + "." + String(repeating: "d", count: 250_000) + "." + tail,
                "[REDACTED]"
            ),
            (
                "jwtGeneric 1MB",
                String(repeating: "a", count: 350_000) + "." + String(repeating: "b", count: 350_000) + "." + String(repeating: "c", count: 300_000) + tail,
                "[REDACTED]"
            ),
            (
                "email 1MB local",
                String(repeating: "a.", count: 500_000) + tail + "@example.com",
                "[REDACTED]"
            ),
            (
                "email 1MB dotted domain",
                tail + "@" + String(repeating: "a.", count: 500_000) + "com",
                "[REDACTED]"
            ),
            (
                "email 600KB TLD",
                tail + "@a." + String(repeating: "a", count: 600_000),
                "[REDACTED]"
            ),
            (
                "jsonNumber 1MB digits",
                #"{"pin":"# + String(repeating: "9", count: 1_000_000) + "1234}",
                #"{"pin":"[REDACTED]"}"#
            ),
            (
                "escapedJsonNumber 1MB digits",
                #"{"raw":"{\"pin\":"# + String(repeating: "9", count: 1_000_000) + #"1234}"}"#,
                #"{"raw":"{\"pin\":\"[REDACTED]\"}"}"#
            ),
        ]

        for vector in vectors {
            let startMs = clock.nowMonotonicMs
            let output = KioskRedactor.redact(vector.input)
            let elapsedMs = clock.nowMonotonicMs - startMs
            XCTAssertFalse(output.contains(tail), "DEFECT-10 leak in '\(vector.name)' (len=\(output.count))")
            XCTAssertEqual(output, vector.expected, "Unexpected DEFECT-10 output for '\(vector.name)'")
            XCTAssertEqual(KioskRedactor.redact(output), output, "Non-idempotent for '\(vector.name)'")
            XCTAssertLessThan(elapsedMs, 1_500, "Slow DEFECT-10 redaction on '\(vector.name)': \(elapsedMs) ms")
        }

        // 1 MB digit-dense noise + phone/SSN/PAN
        let digitNoiseStart = clock.nowMonotonicMs
        let digitNoise = String(repeating: "1-", count: 500_000) + " (555) 123-4567 123-45-6789 4111-1111-1111-1111"
        let redactedDigits = KioskRedactor.redact(digitNoise)
        let digitElapsedMs = clock.nowMonotonicMs - digitNoiseStart
        XCTAssertFalse(redactedDigits.contains("(555) 123-4567"))
        XCTAssertFalse(redactedDigits.contains("123-45-6789"))
        XCTAssertFalse(redactedDigits.contains("4111-1111-1111-1111"))
        XCTAssertTrue(redactedDigits.hasSuffix(" [REDACTED] [REDACTED] [REDACTED]"))
        XCTAssertLessThan(digitElapsedMs, 1_500, "Slow 1MB digit-dense scan: \(digitElapsedMs) ms")

        // Linear scaling sanity check on 250KB vs 1MB trigger-dense payload
        let p250K = "Failed access_token: " + String(repeating: "[x", count: 125_000) + tail
        let p1M = "Failed access_token: " + String(repeating: "[x", count: 500_000) + tail
        let t250Start = clock.nowMonotonicMs
        _ = KioskRedactor.redact(p250K)
        let t250 = clock.nowMonotonicMs - t250Start
        let t1MStart = clock.nowMonotonicMs
        let out1M = KioskRedactor.redact(p1M)
        let t1M = clock.nowMonotonicMs - t1MStart
        XCTAssertEqual(out1M, "Failed access_token: [REDACTED]")
        XCTAssertLessThan(t1M, 1_500)
        XCTAssertLessThanOrEqual(t1M, max(t250 * 8, 250), "Non-linear scaling: 250KB=\(t250)ms, 1MB=\(t1M)ms")
    }

    func testRedactsDEFECT11BackslashParityPreservingOuterAndInnerValidJSON() throws {
        struct Defect11Case {
            let input: String
            let expected: String
            let forbidden: [String]
            let innerKey: String?
            let expectedValue: String
        }

        let cases: [Defect11Case] = [
            Defect11Case(
                input: #"{"msg":"Bearer SECRET_BS\\"}"#,
                expected: #"{"msg":"Bearer [REDACTED]"}"#,
                forbidden: ["SECRET_BS"],
                innerKey: nil,
                expectedValue: "Bearer [REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Authorization: Bearer SECRET_BS\\"}"#,
                expected: #"{"msg":"Authorization: [REDACTED]"}"#,
                forbidden: ["SECRET_BS"],
                innerKey: nil,
                expectedValue: "Authorization: [REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"access_token=SECRET_BS\\"}"#,
                expected: #"{"msg":"access_token=[REDACTED]"}"#,
                forbidden: ["SECRET_BS"],
                innerKey: nil,
                expectedValue: "access_token=[REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Authorization%3ABasic%20SECRET_BS\\"}"#,
                expected: #"{"msg":"Authorization%3A[REDACTED]"}"#,
                forbidden: ["SECRET_BS"],
                innerKey: nil,
                expectedValue: "Authorization%3A[REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Cookie%3Asid%3DSECRET_BS\\"}"#,
                expected: #"{"msg":"Cookie%3A[REDACTED]"}"#,
                forbidden: ["SECRET_BS"],
                innerKey: nil,
                expectedValue: "Cookie%3A[REDACTED]"
            ),
            Defect11Case(
                input: #"{"raw":"{\"msg\":\"Authorization: Bearer SECRET_Q\\\"NEXT\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Authorization: [REDACTED]\"}"}"#,
                forbidden: ["SECRET_Q", "NEXT"],
                innerKey: "raw",
                expectedValue: "Authorization: [REDACTED]"
            ),
            Defect11Case(
                input: #"{"raw":"{\"msg\":\"Bearer SECRET_Q\\\"NEXT\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Bearer [REDACTED]\"}"}"#,
                forbidden: ["SECRET_Q", "NEXT"],
                innerKey: "raw",
                expectedValue: "Bearer [REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Bearer SECRET_BS4\\\\"}"#,
                expected: #"{"msg":"Bearer [REDACTED]"}"#,
                forbidden: ["SECRET_BS4"],
                innerKey: nil,
                expectedValue: "Bearer [REDACTED]"
            ),
            Defect11Case(
                input: #"{"raw":"{\"msg\":\"Bearer SECRET_BS5\\\\\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Bearer [REDACTED]\"}"}"#,
                forbidden: ["SECRET_BS5"],
                innerKey: "raw",
                expectedValue: "Bearer [REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Bearer SECRET_BS6\\\\\\"}"#,
                expected: #"{"msg":"Bearer [REDACTED]"}"#,
                forbidden: ["SECRET_BS6"],
                innerKey: nil,
                expectedValue: "Bearer [REDACTED]"
            ),
            Defect11Case(
                input: #"{"raw":"{\"msg\":\"Cookie: s=A\\\"B; t=C\\\\\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Cookie: [REDACTED]\"}"}"#,
                forbidden: ["s=A", "t=C"],
                innerKey: "raw",
                expectedValue: "Cookie: [REDACTED]"
            ),
            Defect11Case(
                input: #"{"raw":"{\"access_token\":\"a\\\\\\\"b\\\\\\\\\"}"}"#,
                expected: #"{"raw":"{\"access_token\":\"[REDACTED]\"}"}"#,
                forbidden: ["a\\\\\\\"b"],
                innerKey: "raw",
                expectedValue: "[REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"Cookie: session=SECRET_C1\\"}"#,
                expected: #"{"msg":"Cookie: [REDACTED]"}"#,
                forbidden: ["SECRET_C1"],
                innerKey: nil,
                expectedValue: "Cookie: [REDACTED]"
            ),
            Defect11Case(
                input: #"{"msg":"password: SECRET_P\\"}"#,
                expected: #"{"msg":"password: [REDACTED]"}"#,
                forbidden: ["SECRET_P"],
                innerKey: nil,
                expectedValue: "password: [REDACTED]"
            ),
        ]

        for item in cases {
            // Pre-verify input is valid JSON
            _ = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(item.input.utf8)) as? [String: Any],
                "Test input itself must be valid JSON: \(item.input)"
            )

            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            for secret in item.forbidden {
                XCTAssertFalse(once.contains(secret), "DEFECT-11 leak '\(secret)' in '\(once)'")
            }
            XCTAssertFalse(once.contains("[REDACTED]]"), "Marker corruption in '\(once)'")
            XCTAssertEqual(once, item.expected, "Unexpected DEFECT-11 output for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")

            let outer = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(once.utf8)) as? [String: Any],
                "Invalid outer JSON after DEFECT-11 redaction: \(once)"
            )
            if let innerKey = item.innerKey {
                let innerStr = try XCTUnwrap(outer[innerKey] as? String)
                let inner = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(innerStr.utf8)) as? [String: Any],
                    "Invalid inner JSON after DEFECT-11 redaction: \(innerStr)"
                )
                let actual = (inner["msg"] as? String) ?? (inner["access_token"] as? String)
                XCTAssertEqual(actual, item.expectedValue)
            } else {
                XCTAssertEqual(outer["msg"] as? String, item.expectedValue)
            }
        }

        // Non-quote backslashes (Windows paths & single-quoted trailing backslashes)
        XCTAssertEqual(KioskRedactor.redact(#"password=C:\foo\new\tab next=ok"#), "password=[REDACTED] next=ok")
        XCTAssertEqual(KioskRedactor.redact(#"token=abc\ def"#), "token=[REDACTED] def")
        XCTAssertEqual(KioskRedactor.redact(#"header='Cookie: a=1\\'"#), "header='Cookie: [REDACTED]'")
    }

    func testIteration4ExpandedIdempotencyBenignCorpusUTF8AndMetricLoggerDoublePass() throws {
        // 1. Expanded benign corpus (must survive 100% byte-for-byte intact)
        for metric in KioskMetricName.allCases {
            XCTAssertEqual(KioskRedactor.redact(metric.rawValue), metric.rawValue)
        }
        let benignCorpus: [String] = [
            "192.168.100.200",
            "10.0.0.1",
            "10.123.456.7890",
            "127.0.0.1:8080",
            "a5ef54b9-8f74-48e1-a2ef-4d4214e5637e",
            "2026-11-26T21:30:00.123Z",
            "ver=1.2.3",
            "ver=123.456.7890.1",
            "app=12.34.5678",
            "storeId=store-0102&kioskId=kiosk-07&terminalId=term-555-123-4567",
            "https://api.internal.example/v1/orders/1234567890",
            "@internal/kiosk-host",
            "123\n456\n7890",
            "user@example.123",
            "user@example.c",
            "user@example.com_foo",
            "user@example.com1",
            "4111-1111-1111-1111-foo",
            "41111111111111111111",
            "411111111111",
        ]
        for benign in benignCorpus {
            XCTAssertEqual(KioskRedactor.redact(benign), benign, "Benign string altered: '\(benign)'")
        }

        // 2. UTF-8 multi-byte boundary safety
        let utf8Cases: [(input: String, expected: String)] = [
            ("café user@example.com — done", "café [REDACTED] — done"),
            ("用户user@example.com结束", "用户[REDACTED]结束"),
            ("☎555-123-4567。", "☎[REDACTED]。"),
            ("💳4111-1111-1111-1111!", "💳[REDACTED]!"),
            ("🔑eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456。", "🔑[REDACTED]。"),
            (#"Café {"password":"pässwörd🔒"} résumé"#, #"Café {"password":"[REDACTED]"} résumé"#),
            (#"{"password":"abc\édef"}"#, #"{"password":"[REDACTED]"}"#),
        ]
        for item in utf8Cases {
            let once = KioskRedactor.redact(item.input)
            XCTAssertEqual(once, item.expected, "UTF-8 boundary error for '\(item.input)'")
            XCTAssertFalse(once.contains("\u{FFFD}"), "UTF-8 replacement character detected in '\(once)'")
            XCTAssertEqual(KioskRedactor.redact(once), once)
        }

        // 3. Balanced brackets & spoofed [REDACTED] prefixes
        let bracketCases: [(input: String, expected: String)] = [
            ("headers=[Cookie: a=1]", "headers=[Cookie: [REDACTED]]"),
            ("headers=[Cookie: a=1; b=2]", "headers=[Cookie: [REDACTED]]"),
            ("arr=[Bearer tok]", "arr=[Bearer [REDACTED]]"),
            ("[Authorization: Bearer tok]", "[Authorization: [REDACTED]]"),
            (#"{"a":["Bearer tok"]}"#, #"{"a":["Bearer [REDACTED]"]}"#),
            (#"{"a":["Authorization: Basic dXNlcjpwYXNz"]}"#, #"{"a":["Authorization: [REDACTED]"]}"#),
            ("token=[REDACTED]LEAK", "token=[REDACTED]"),
            ("Bearer [REDACTED]LEAK", "Bearer [REDACTED]"),
            ("Cookie: [REDACTED]; b=SECRET_2", "Cookie: [REDACTED]"),
        ]
        for item in bracketCases {
            let once = KioskRedactor.redact(item.input)
            let twice = KioskRedactor.redact(once)
            let thrice = KioskRedactor.redact(twice)
            XCTAssertEqual(once, item.expected, "Bracket/spoof mismatch for '\(item.input)'")
            XCTAssertEqual(twice, once, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(thrice, once, "Non-idempotent pass 3 for '\(item.input)'")
        }

        // 4. Unclosed-quote linear scaling & stray-quote secret redaction
        XCTAssertEqual(
            KioskRedactor.redact(#"token="oops password=hunter2"#),
            #"token="[REDACTED] password=[REDACTED]"#
        )
        let clock = SystemMonotonicClock()
        let unclosedPayloads = [
            String(repeating: #"{"access_token":"\"#, count: 25_000),
            String(repeating: #"token=""#, count: 25_000),
            String(repeating: "1 ", count: 25_000) + "a",
        ]
        #if targetEnvironment(simulator) && DEBUG
        let maxUnclosedElapsedMs: Int64 = 5_000
        #else
        let maxUnclosedElapsedMs: Int64 = 500
        #endif
        for payload in unclosedPayloads {
            let startMs = clock.nowMonotonicMs
            _ = KioskRedactor.redact(payload)
            let elapsedMs = clock.nowMonotonicMs - startMs
            XCTAssertLessThan(elapsedMs, maxUnclosedElapsedMs, "Unclosed-quote / noise ReDoS: \(elapsedMs) ms")
        }

        // 5. KioskMetricDispatcher -> KioskLogger double-pass with DEFECT-8, DEFECT-9, DEFECT-11
        let metricCaptured = LockedBox<[String: KioskMetricValue]>([:])
        let logCaptured = LockedBox<[KioskLogEntry]>([])
        let logger = KioskLogger(category: "Metrics", minimumLevel: .debug, sink: { entry in
            logCaptured.withLock { $0.append(entry) }
        })
        let dispatcher = KioskMetricDispatcher(
            onHostMetric: { _, attrs in metricCaptured.write(attrs) },
            logger: logger
        )
        dispatcher.emit(
            metric: .authTokenRefresh,
            attributes: [
                "d8": .string(#"{"msg":"Cookie: sid=S1; b=S2"}"#),
                "d9": .string("X-Ok%3A1%0D%0AAuthorization%3ABasic%20SECRET_D9"),
                "d11": .string(#"{"msg":"Bearer SECRET_BS\\"}"#),
            ]
        )

        let expectedD8 = #"{"msg":"Cookie: [REDACTED]"}"#
        let expectedD9 = "X-Ok%3A1%0D%0AAuthorization%3A[REDACTED]"
        let expectedD11 = #"{"msg":"Bearer [REDACTED]"}"#

        let metrics = metricCaptured.read()
        XCTAssertEqual(metrics["d8"], .string(expectedD8))
        XCTAssertEqual(metrics["d9"], .string(expectedD9))
        XCTAssertEqual(metrics["d11"], .string(expectedD11))

        let loggedMeta = try XCTUnwrap(logCaptured.read().first?.metadata)
        XCTAssertEqual(loggedMeta["d8"], expectedD8)
        XCTAssertEqual(loggedMeta["d9"], expectedD9)
        XCTAssertEqual(loggedMeta["d11"], expectedD11)
        for (_, val) in loggedMeta {
            XCTAssertFalse(val.contains("[REDACTED]]"), "Double-pass marker corruption: \(val)")
        }
        _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expectedD8.utf8)) as? [String: Any])
        _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expectedD11.utf8)) as? [String: Any])
    }

    // MARK: - Iteration 5 Regression Tests (DEFECT-12 through DEFECT-20)

    func testIteration5DEFECT12Level1AndLevel2EmbeddedEscapedQuotesAllSurfaces() throws {
        struct QuoteCase {
            let input: String
            let expected: String
            let forbidden: [String]
            let innerKey: String?
            let expectedMsg: String
        }

        let cases: [QuoteCase] = [
            // Level-1 JSON with k=1 (\") across all 6 unquoted-value surfaces
            QuoteCase(
                input: #"{"msg":"Bearer SEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Bearer [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Bearer [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Authorization: Basic SEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Authorization: [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Authorization: [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Cookie: sid=SEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Cookie: [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Cookie: [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"token=SEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"token=[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "token=[REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Authorization%3A%20Basic%20SEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Authorization%3A%20[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Authorization%3A%20[REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Cookie%3A%20sid%3DSEC_EQ_HEAD\"SEC_EQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Cookie%3A%20[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_EQ_HEAD", "SEC_EQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Cookie%3A%20[REDACTED]"
            ),
            // Level-1 JSON with k=5 (\\\\\") across all 6 unquoted-value surfaces
            QuoteCase(
                input: #"{"msg":"Bearer SEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Bearer [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Bearer [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Authorization: Basic SEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Authorization: [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Authorization: [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Cookie: sid=SEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Cookie: [REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Cookie: [REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"token=SEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"token=[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "token=[REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Authorization%3A%20Basic%20SEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Authorization%3A%20[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Authorization%3A%20[REDACTED]"
            ),
            QuoteCase(
                input: #"{"msg":"Cookie%3A%20sid%3DSEC_2BSQ_HEAD\\\\\"SEC_2BSQ_TAIL","ok":"1"}"#,
                expected: #"{"msg":"Cookie%3A%20[REDACTED]","ok":"1"}"#,
                forbidden: ["SEC_2BSQ_HEAD", "SEC_2BSQ_TAIL"],
                innerKey: nil,
                expectedMsg: "Cookie%3A%20[REDACTED]"
            ),
            // Level-2 JSON with k=1,3,5,7,9
            QuoteCase(
                input: #"{"raw":"{\"msg\":\"Authorization: Bearer SECRET_Q\\\"NEXT\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Authorization: [REDACTED]\"}"}"#,
                forbidden: ["SECRET_Q", "NEXT"],
                innerKey: "raw",
                expectedMsg: "Authorization: [REDACTED]"
            ),
            QuoteCase(
                input: #"{"raw":"{\"msg\":\"Bearer SECRET_BS5\\\\\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Bearer [REDACTED]\"}"}"#,
                forbidden: ["SECRET_BS5"],
                innerKey: "raw",
                expectedMsg: "Bearer [REDACTED]"
            ),
            QuoteCase(
                input: #"{"raw":"{\"msg\":\"Bearer SECRET_BS7\\\\\\\"NEXT\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Bearer [REDACTED]\"}"}"#,
                forbidden: ["SECRET_BS7", "NEXT"],
                innerKey: "raw",
                expectedMsg: "Bearer [REDACTED]"
            ),
            QuoteCase(
                input: #"{"raw":"{\"msg\":\"Bearer SECRET_BS9\\\\\\\\\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"Bearer [REDACTED]\"}"}"#,
                forbidden: ["SECRET_BS9"],
                innerKey: "raw",
                expectedMsg: "Bearer [REDACTED]"
            ),
        ]

        for item in cases {
            _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(item.input.utf8)) as? [String: Any])
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-12 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "Unexpected DEFECT-12 output for '\(item.input)'")
            XCTAssertEqual(r2, r1, "Non-idempotent pass 2 for '\(item.input)'")
            XCTAssertEqual(r3, r1, "Non-idempotent pass 3 for '\(item.input)'")

            let outer = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any],
                "Invalid outer JSON: \(r1)"
            )
            if let innerKey = item.innerKey {
                let innerStr = try XCTUnwrap(outer[innerKey] as? String)
                let inner = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(innerStr.utf8)) as? [String: Any],
                    "Invalid inner JSON: \(innerStr)"
                )
                XCTAssertEqual(inner["msg"] as? String, item.expectedMsg)
            } else {
                XCTAssertEqual(outer["msg"] as? String, item.expectedMsg)
                XCTAssertEqual(outer["ok"] as? String, "1")
            }
        }
    }

    func testIteration5DEFECT13PrettyPrintedEmptyValuesPreserveJSONAndIdempotency() throws {
        let jsonCases: [(input: String, innerKey: String?)] = [
            ("[{\"msg\": \"err password: \"\n}, {\"a\": \"b\"}]", nil),
            ("[{\"msg\": \"err password=\"\n}, {\"a\": \"b\"}]", nil),
            (#"{"msg": "err password: " , "other": "ok"}"#, nil),
            (#"{"raw":"[{\"msg\": \"err password: \"\n}, {\"a\": \"b\"}]"}"#, "raw"),
        ]

        for item in jsonCases {
            _ = try JSONSerialization.jsonObject(with: Data(item.input.utf8))
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.input, "Pretty-printed empty value corrupted: '\(r1)'")
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
            let parsed = try JSONSerialization.jsonObject(with: Data(r1.utf8))
            if let innerKey = item.innerKey {
                let dict = try XCTUnwrap(parsed as? [String: Any])
                let innerStr = try XCTUnwrap(dict[innerKey] as? String)
                _ = try JSONSerialization.jsonObject(with: Data(innerStr.utf8))
            }
        }

        // Single-quoted empty value in structured log
        let sqInput = "msg='err password: ' next='ok'"
        let sq1 = KioskRedactor.redact(sqInput)
        let sq2 = KioskRedactor.redact(sq1)
        let sq3 = KioskRedactor.redact(sq2)
        XCTAssertEqual(sq1, sqInput)
        XCTAssertEqual(sq2, sq1)
        XCTAssertEqual(sq3, sq1)
    }

    func testIteration5DEFECT14To20URLEncodingPANDelimitersL2AuthUnclosedQuotesAdjacentPairsAndIdempotency() throws {
        // DEFECT-14: URL-encoded key%3D%20SECRET and key%3D%09SECRET
        let defect14Cases: [(String, String, [String])] = [
            ("q=1%26password%3D%20SEC_SP_EQ%26ok%3D1", "q=1%26password%3D%20[REDACTED]%26ok%3D1", ["SEC_SP_EQ"]),
            ("q=1%26token%3D%09SEC_TAB_EQ%26ok%3D1", "q=1%26token%3D%09[REDACTED]%26ok%3D1", ["SEC_TAB_EQ"]),
            ("q=1%26password%3D+SEC_PLUS_EQ%26ok%3D1", "q=1%26password%3D+[REDACTED]%26ok%3D1", ["SEC_PLUS_EQ"]),
            ("q=1%26password%3D%20%26ok%3D1", "q=1%26password%3D%20%26ok%3D1", []),
        ]
        for (input, expected, forbidden) in defect14Cases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for s in forbidden { XCTAssertFalse(r1.contains(s)) }
            XCTAssertEqual(r1, expected)
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }

        // DEFECT-15: PAN/SSN/Phone must never absorb %20/%26/%09 URL-encoded delimiter digits
        let defect15Cases: [(String, String)] = [
            ("order%2012345678901%26ok%3D1", "order%2012345678901%26ok%3D1"),
            ("a=1%2612345678901%26ok%3D1", "a=1%2612345678901%26ok%3D1"),
            ("q%204111111111111111%26ok%3D1", "q%20[REDACTED]%26ok%3D1"),
            ("q%264111111111111111%26ok%3D1", "q%26[REDACTED]%26ok%3D1"),
            ("q%094111111111111111%26ok%3D1", "q%09[REDACTED]%26ok%3D1"),
            ("q%201-23-4567", "q%201-23-4567"),
            ("q%20123-45-6789", "q%20[REDACTED]"),
            ("q%201-234-5678", "q%201-234-5678"),
            ("q%20555-123-4567", "q%20[REDACTED]"),
        ]
        for (input, expected) in defect15Cases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, expected, "DEFECT-15 mismatch for '\(input)'")
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }

        // DEFECT-16: Level-2 & Level-1 escaped-quoted Authorization headers
        let l2AuthInput = #"{"raw":"{\"msg\":\"Authorization: \\\"Basic SECRET_L2_AUTH\\\"\"}"}"#
        let l2AuthExpected = #"{"raw":"{\"msg\":\"Authorization: [REDACTED]\"}"}"#
        let l2Auth1 = KioskRedactor.redact(l2AuthInput)
        XCTAssertFalse(l2Auth1.contains("SECRET_L2_AUTH"))
        XCTAssertEqual(l2Auth1, l2AuthExpected)
        XCTAssertEqual(KioskRedactor.redact(l2Auth1), l2Auth1)
        XCTAssertEqual(KioskRedactor.redact(KioskRedactor.redact(l2Auth1)), l2Auth1)
        let l2Outer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(l2Auth1.utf8)) as? [String: Any])
        let l2InnerStr = try XCTUnwrap(l2Outer["raw"] as? String)
        let l2Inner = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(l2InnerStr.utf8)) as? [String: Any])
        XCTAssertEqual(l2Inner["msg"] as? String, "Authorization: [REDACTED]")

        let l1AuthInput = #"{"msg":"Authorization: \"Basic SECRET_L1_AUTH\""}"#
        let l1Auth1 = KioskRedactor.redact(l1AuthInput)
        XCTAssertEqual(l1Auth1, #"{"msg":"Authorization: [REDACTED]"}"#)
        XCTAssertEqual(KioskRedactor.redact(l1Auth1), l1Auth1)
        _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(l1Auth1.utf8)) as? [String: Any])

        // Empty Authorization in JSON must not corrupt JSON
        let emptyAuth1 = KioskRedactor.redact(#"{"msg":"Authorization: ","other":"ok"}"#)
        XCTAssertEqual(emptyAuth1, #"{"msg":"Authorization: ","other":"ok"}"#)
        let emptyAuthL2 = KioskRedactor.redact(#"{"raw":"{\"msg\":\"Authorization: \",\"other\":\"ok\"}"}"#)
        XCTAssertEqual(emptyAuthL2, #"{"raw":"{\"msg\":\"Authorization: \",\"other\":\"ok\"}"}"#)

        // DEFECT-17: Unclosed quoted values in key= / key:
        let defect17Cases: [(String, String, [String])] = [
            (#"password="UNCLOSED_SECRET_1"#, #"password="[REDACTED]"#, ["UNCLOSED_SECRET_1"]),
            ("token: 'UNCLOSED_SECRET_2", "token: '[REDACTED]", ["UNCLOSED_SECRET_2"]),
            (#"token="oops password=hunter2"#, #"token="[REDACTED] password=[REDACTED]"#, ["oops", "hunter2"]),
            ("token='oops password=hunter2", "token='[REDACTED] password=[REDACTED]", ["oops", "hunter2"]),
            (#"token=\"oops password=hunter2"#, #"token=\"[REDACTED] password=[REDACTED]"#, ["oops", "hunter2"]),
            (#"token: "oops password: hunter2"#, #"token: "[REDACTED] password: [REDACTED]"#, ["oops", "hunter2"]),
        ]
        for (input, expected, forbidden) in defect17Cases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for s in forbidden { XCTAssertFalse(r1.contains(s), "DEFECT-17 leak '\(s)' in '\(r1)'") }
            XCTAssertEqual(r1, expected)
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }

        // DEFECT-18: urlEncodedCookie stops at literal '&'
        let d18Input = "hdr=Cookie%3A%20sid%3DSEC_CK_AMP&ok=1"
        let d18_1 = KioskRedactor.redact(d18Input)
        XCTAssertEqual(d18_1, "hdr=Cookie%3A%20[REDACTED]&ok=1")
        XCTAssertEqual(KioskRedactor.redact(d18_1), d18_1)
        XCTAssertEqual(KioskRedactor.redact(KioskRedactor.redact(d18_1)), d18_1)

        // DEFECT-19: Adjacent quoted key-value pairs (all 6 reproducers)
        let defect19Cases: [(String, String)] = [
            (#"msg="hi"password="SUPER_SECRET""#, #"msg="hi"password=[REDACTED]"#),
            ("msg='hi'password='SUPER_SECRET'", "msg='hi'password=[REDACTED]"),
            (#"msg=\"hi\"password=\"SUPER_SECRET\""#, #"msg=\"hi\"password=[REDACTED]"#),
            (#"msg="hi"password: "SUPER_SECRET""#, #"msg="hi"password: [REDACTED]"#),
            ("msg='hi'password: 'SUPER_SECRET'", "msg='hi'password: [REDACTED]"),
            (#"msg=\"hi\"password: \"SUPER_SECRET\""#, #"msg=\"hi\"password: [REDACTED]"#),
        ]
        for (input, expected) in defect19Cases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains("SUPER_SECRET"), "DEFECT-19 leak in '\(r1)'")
            XCTAssertEqual(r1, expected)
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }

        // DEFECT-20: Multi-pass idempotency on adjacent pairs, repeated token=", and 6+ dot-separated eyJ chains
        let defect20Inputs: [(String, String?)] = [
            (#"token="abc"password=hunter2"#, "token=[REDACTED]password=[REDACTED]"),
            (String(repeating: #"token=""#, count: 6), "token=[REDACTED]token=[REDACTED]token=[REDACTED]"),
            (String(repeating: #"token=""#, count: 5), #"token=[REDACTED]token=[REDACTED]token=""#),
            ("token=[REDACTED]LEAK", "token=[REDACTED]"),
            ("eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.a", "eyJaaa.eyJaaa.[REDACTED]"),
        ]
        for (input, expected) in defect20Inputs {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            if let expected {
                XCTAssertEqual(r1, expected, "DEFECT-20 mismatch for '\(input)'")
            }
            XCTAssertEqual(r2, r1, "DEFECT-20 pass-2 idempotency failed for '\(input)': '\(r1)' vs '\(r2)'")
            XCTAssertEqual(r3, r1, "DEFECT-20 pass-3 idempotency failed for '\(input)': '\(r1)' vs '\(r3)'")
        }
    }

    // MARK: - Iteration 6 Regression Tests (DEFECT-21 through DEFECT-26)

    func testIteration6DEFECT21Level2EscapedQuotedKeyValueSpans() throws {
        let cases: [(input: String, expected: String, expectedInnerMsg: String, forbidden: [String])] = [
            (
                input: #"{"raw":"{\"msg\":\"password=\\\"SECRET ONE TWO\\\"\",\"ok\":\"1\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"password=[REDACTED]\",\"ok\":\"1\"}"}"#,
                expectedInnerMsg: "password=[REDACTED]",
                forbidden: ["SECRET", "ONE", "TWO"]
            ),
            (
                input: #"{"raw":"{\"msg\":\"password: \\\"SECRET ONE TWO\\\"\",\"ok\":\"1\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"password: [REDACTED]\",\"ok\":\"1\"}"}"#,
                expectedInnerMsg: "password: [REDACTED]",
                forbidden: ["SECRET", "ONE", "TWO"]
            ),
            (
                input: #"{"raw":"{\"msg\":\"token=\\\"ALPHA\\\\\\\"BETA GAMMA\\\"\",\"ok\":\"1\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"token=[REDACTED]\",\"ok\":\"1\"}"}"#,
                expectedInnerMsg: "token=[REDACTED]",
                forbidden: ["ALPHA", "BETA", "GAMMA"]
            ),
            (
                input: #"{"raw":"{\"msg\":\"a=\\\"err password: \\\"\",\"ok\":\"1\"}"}"#,
                expected: #"{"raw":"{\"msg\":\"a=\\\"err password: \\\"\",\"ok\":\"1\"}"}"#,
                expectedInnerMsg: #"a="err password: ""#,
                forbidden: []
            ),
        ]

        for item in cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for s in item.forbidden {
                XCTAssertFalse(r1.contains(s), "DEFECT-21 leak '\(s)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-21 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-21 pass-2 idempotency failed")
            XCTAssertEqual(r3, r1, "DEFECT-21 pass-3 idempotency failed")

            let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any])
            let rawStr = try XCTUnwrap(outer["raw"] as? String)
            let inner = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawStr.utf8)) as? [String: Any])
            XCTAssertEqual(inner["msg"] as? String, item.expectedInnerMsg)
            XCTAssertEqual(inner["ok"] as? String, "1")
        }
    }

    func testIteration6DEFECT22And23ExactQuoteTrackerAdjacentPairsAndSpecialPayloads() throws {
        // DEFECT-22: Adjacent quoted pairs where prior value ends with whitespace or opener-context punctuation
        let defect22Cases: [(input: String, expected: String)] = [
            (#"msg="hi "password="SUPER_SECRET""#, #"msg="hi "password=[REDACTED]"#),
            (#"msg=" "password="SUPER_SECRET""#, #"msg=" "password=[REDACTED]"#),
            (#"msg="hi:"password="SUPER_SECRET""#, #"msg="hi:"password=[REDACTED]"#),
            (#"msg="a="password="SUPER_SECRET""#, #"msg="a="password=[REDACTED]"#),
            (#"msg="a,"password="SUPER_SECRET""#, #"msg="a,"password=[REDACTED]"#),
            (#"msg="a["password="SUPER_SECRET""#, #"msg="a["password=[REDACTED]"#),
            (#"msg="a{"password="SUPER_SECRET""#, #"msg="a{"password=[REDACTED]"#),
            (#"msg="a("password="SUPER_SECRET""#, #"msg="a("password=[REDACTED]"#),
            ("msg='hi 'password='SUPER_SECRET'", "msg='hi 'password=[REDACTED]"),
            (#"msg="hi "password: "SUPER_SECRET""#, #"msg="hi "password: [REDACTED]"#),
            ("msg='hi 'password: 'SUPER_SECRET'", "msg='hi 'password: [REDACTED]"),
            (#"msg="hi "X-Api-Key: "SUPER_SECRET""#, #"msg="hi "X-Api-Key: [REDACTED]"#),
            ("msg='hi 'X-Api-Key: 'SUPER_SECRET'", "msg='hi 'X-Api-Key: [REDACTED]"),
            (#"msg="hi "Authorization: "Basic SUPER_SECRET""#, #"msg="hi "Authorization: [REDACTED]"#),
            ("msg='hi 'Authorization: 'Basic SUPER_SECRET'", "msg='hi 'Authorization: [REDACTED]"),
            (#"msg="hi "Authorization: "SUPER_SECRET""#, #"msg="hi "Authorization: [REDACTED]"#),
            ("msg='hi 'Authorization: 'SUPER_SECRET'", "msg='hi 'Authorization: [REDACTED]"),
            (#"msg=\"hi \"password=\"SUPER SECRET\""#, #"msg=\"hi \"password=[REDACTED]"#),
            ("don't log password='SUPER_SECRET'", "don't log password=[REDACTED]"),
            ("users' token='SUPER_SECRET'", "users' token=[REDACTED]"),
            ("token=\"a\nb\" password=\"SUPER_SECRET\"", "token=[REDACTED] password=[REDACTED]"),
        ]
        for item in defect22Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains("SUPER_SECRET"), "DEFECT-22 leak in '\(r1)'")
            XCTAssertFalse(r1.contains("SUPER SECRET"), "DEFECT-22 leak in '\(r1)'")
            XCTAssertEqual(r1, item.expected, "DEFECT-22 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-22 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-22 pass-3 idempotency failed for '\(item.input)'")
        }

        // DEFECT-23: Quoted secrets starting with ',', '}', ']', ')', or whitespace + ident=/ident:
        let defect23SecretCases: [(input: String, expected: String, forbidden: String)] = [
            (#"token=",SUPER_SECRET""#, "token=[REDACTED]", "SUPER_SECRET"),
            (#"token="}SUPER_SECRET""#, "token=[REDACTED]", "SUPER_SECRET"),
            (#"token="]SUPER_SECRET""#, "token=[REDACTED]", "SUPER_SECRET"),
            (#"token=" ,SUPER_SECRET""#, "token=[REDACTED]", "SUPER_SECRET"),
            ("token=',SUPER_SECRET'", "token=[REDACTED]", "SUPER_SECRET"),
            ("token=')SUPER_SECRET'", "token=[REDACTED]", "SUPER_SECRET"),
            ("token=' a=SUPER_SECRET'", "token=[REDACTED]", "SUPER_SECRET"),
            ("token=' a: SUPER_SECRET'", "token=[REDACTED]", "SUPER_SECRET"),
            ("password=' foo=SECRET_SQ1'", "password=[REDACTED]", "SECRET_SQ1"),
            ("password=' a:SECRET_SQ2'", "password=[REDACTED]", "SECRET_SQ2"),
            ("err Authorization: ' user:SECRET_SQ3'", "err Authorization: [REDACTED]", "SECRET_SQ3"),
            ("header='password: \"hunter 2\"'", "header='password: [REDACTED]'", "hunter 2"),
        ]
        for item in defect23SecretCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains(item.forbidden), "DEFECT-23 leak '\(item.forbidden)' in '\(r1)'")
            XCTAssertEqual(r1, item.expected, "DEFECT-23 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-23 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-23 pass-3 idempotency failed for '\(item.input)'")
        }

        // DEFECT-23 closing single-quote and JSON empty-value preservation
        let preservedCases: [String] = [
            "msg='err password: ' done next='ok'",
            "{\"msg\": \"err password: \"\n}, {\"a\": \"b\"}",
            #"{"raw":"{\"msg\":\"err password: \"\\n}, {\"a\": \"b\"}"}"#,
        ]
        for input in preservedCases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, input, "DEFECT-23 corrupted closing quote for '\(input)'")
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }
    }

    func testIteration6DEFECT24To26AdjacentNonSensitiveFieldsPercentEscapesAndLongEyJChains() {
        // DEFECT-24: Post-[REDACTED] adjacent non-sensitive fields stay 3-pass idempotent, while spoofed suffixes collapse
        let defect24Cases: [(input: String, expected: String)] = [
            (#"token="a"foo=bar"#, "token=[REDACTED]foo=bar"),
            (#"token="a"user="alice""#, #"token=[REDACTED]user="alice""#),
            (#"token="a"Bearer SECRET_B"#, "token=[REDACTED]Bearer [REDACTED]"),
            (#"token="abc"password=hunter2"#, "token=[REDACTED]password=[REDACTED]"),
            ("token=[REDACTED]LEAK", "token=[REDACTED]"),
            ("Bearer [REDACTED]LEAK", "Bearer [REDACTED]"),
            ("Cookie: [REDACTED]; b=SECRET_2", "Cookie: [REDACTED]"),
        ]
        for item in defect24Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.expected, "DEFECT-24 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-24 pass-2 idempotency failed for '\(item.input)': '\(r1)' vs '\(r2)'")
            XCTAssertEqual(r3, r1, "DEFECT-24 pass-3 idempotency failed for '\(item.input)': '\(r1)' vs '\(r3)'")
        }

        // DEFECT-25: Generic %XX escapes do not corrupt benign 11-digit IDs, while real PANs/SSNs/phones still redact
        let defect25Preserved: [String] = [
            "order%2212345678901%22",
            "order%2812345678901%28",
            "order%2912345678901%29",
            "order%2512345678901%25",
        ]
        for benign in defect25Preserved {
            let r1 = KioskRedactor.redact(benign)
            XCTAssertEqual(r1, benign, "DEFECT-25 false positive on '\(benign)': got '\(r1)'")
            XCTAssertEqual(KioskRedactor.redact(r1), r1)
        }
        let defect25Redacted: [(input: String, expected: String)] = [
            ("order%224111111111111111%22", "order%22[REDACTED]%22"),
            ("order%28123-45-6789%29", "order%28[REDACTED]%29"),
            ("order%28555-123-4567%29", "order%28[REDACTED]%29"),
        ]
        for item in defect25Redacted {
            let r1 = KioskRedactor.redact(item.input)
            XCTAssertEqual(r1, item.expected, "DEFECT-25 redaction mismatch for '\(item.input)'")
            XCTAssertEqual(KioskRedactor.redact(r1), r1)
        }

        // DEFECT-26: 6-, 7-, 8-, and 9-segment dot-separated eyJ chains are 3-pass idempotent
        let defect26Chains: [String] = [
            "eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.a",
            "eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.a",
            "eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa",
            "eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.a",
            "eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.eyJaaa.a",
            "eyJ111.eyJ222.eyJ333.eyJ444.eyJ555.eyJ666.eyJ777.end",
        ]
        for chain in defect26Chains {
            let r1 = KioskRedactor.redact(chain)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r2, r1, "DEFECT-26 pass-2 idempotency failed for '\(chain)': '\(r1)' vs '\(r2)'")
            XCTAssertEqual(r3, r1, "DEFECT-26 pass-3 idempotency failed for '\(chain)': '\(r1)' vs '\(r3)'")
        }
    }

    // MARK: - Iteration 7 Regression Tests

    func testIteration7QuoteTrackerHardeningAndAdjacentKeyGuards() throws {
        // C1-DEFECT-27: UTF-8 & punctuation-bounded possessives must not invert single-quote parity
        let c1Defect27Cases: [(input: String, expected: String)] = [
            ("José's shift token='SUPER_SECRET'", "José's shift token=[REDACTED]"),
            ("café's login failed password='SUPER_SECRET'", "café's login failed password=[REDACTED]"),
            ("msg=(user)'s login failed password='SUPER_SECRET'", "msg=(user)'s login failed password=[REDACTED]"),
            (#"msg="user"'s error password='SUPER_SECRET'"#, #"msg="user"'s error password=[REDACTED]"#),
        ]
        for item in c1Defect27Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains("SUPER_SECRET"), "C1-DEFECT-27 leak in '\(r1)'")
            XCTAssertEqual(r1, item.expected, "C1-DEFECT-27 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "C1-DEFECT-27 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "C1-DEFECT-27 pass-3 idempotency failed for '\(item.input)'")
        }

        // C1-DEFECT-28: Base64 '=' / '==' padding after [REDACTED] must collapse, while real key=value stays idempotent
        let c1Defect28Cases: [(input: String, expected: String, forbidden: [String])] = [
            ("token=[REDACTED]dXNlcjpwYXNz=", "token=[REDACTED]", ["dXNlcjpwYXNz="]),
            ("token=[REDACTED]SECRET_B64==", "token=[REDACTED]", ["SECRET_B64=="]),
            ("token=[REDACTED]dXNlcjpwYXNz= next=ok", "token=[REDACTED] next=ok", ["dXNlcjpwYXNz="]),
            (#"token="a"foo=bar"#, "token=[REDACTED]foo=bar", []),
        ]
        for item in c1Defect28Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "C1-DEFECT-28 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "C1-DEFECT-28 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "C1-DEFECT-28 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "C1-DEFECT-28 pass-3 idempotency failed for '\(item.input)'")
        }

        // C1-DEFECT-29: JSON-escaped \n/\r resets inEscapedDoubleQuote so subsequent Q3 secrets redact cleanly
        let c1Defect29Input = #"{"log":"msg=\"unclosed\npassword=\"SECRET_L2\""}"#
        let c1Defect29R1 = KioskRedactor.redact(c1Defect29Input)
        let c1Defect29R2 = KioskRedactor.redact(c1Defect29R1)
        let c1Defect29R3 = KioskRedactor.redact(c1Defect29R2)
        XCTAssertFalse(c1Defect29R1.contains("SECRET_L2"), "C1-DEFECT-29 leak in '\(c1Defect29R1)'")
        XCTAssertEqual(c1Defect29R1, #"{"log":"msg=\"unclosed\npassword=[REDACTED]"}"#)
        XCTAssertEqual(c1Defect29R2, c1Defect29R1)
        XCTAssertEqual(c1Defect29R3, c1Defect29R1)
        _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(c1Defect29R1.utf8)) as? [String: Any])

        // C2-DEFECT-27: Advancing QuoteTracker.cursor past ALL redacted spans prevents unquoted \" / \\\" from leaking next secret
        let c2Defect27Cases: [(input: String, expected: String)] = [
            (#""token=abc\"def password=\"SUPER_SECRET\"""#, #""token=[REDACTED] password=[REDACTED]""#),
            (#""token: abc\"def password: \"SUPER_SECRET\"""#, #""token: [REDACTED] password: [REDACTED]""#),
            (#""payload=\"token=abc\\\"def password=\\\"SUPER_SECRET\\\"\"" "#.trimmingCharacters(in: .whitespaces), #""payload=\"token=[REDACTED] password=[REDACTED]\"""#),
            (#""payload=\"token: abc\\\"def password: \\\"SUPER_SECRET\\\"\"" "#.trimmingCharacters(in: .whitespaces), #""payload=\"token: [REDACTED] password: [REDACTED]\"""#),
            (#"token=abc\"def password=\"SUPER_SECRET\""#, #"token=[REDACTED] password=[REDACTED]"#),
            (#"token=abc\\\"def password=\\\"SUPER_SECRET\\\""#, #"token=[REDACTED] password=[REDACTED]"#),
        ]
        for item in c2Defect27Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains("SUPER_SECRET"), "C2-DEFECT-27 leak in '\(r1)'")
            XCTAssertEqual(r1, item.expected, "C2-DEFECT-27 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "C2-DEFECT-27 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "C2-DEFECT-27 pass-3 idempotency failed for '\(item.input)'")
        }

        // C2-DEFECT-28: Closing-quote guard redacts secrets after multi-line quotes & unpaired prose quotes while preserving true closing quotes
        let c2Defect28SecretCases: [(input: String, expected: String)] = [
            ("msg=\"line1\nline2\" password=\"SUPER_SECRET\"", "msg=\"line1\nline2\" password=[REDACTED]"),
            ("msg=\"line1\nline2\" password: \"SUPER_SECRET\"", "msg=\"line1\nline2\" password: [REDACTED]"),
            ("msg=\"line1\nline2\" X-Api-Key: \"SUPER_SECRET\"", "msg=\"line1\nline2\" X-Api-Key: [REDACTED]"),
            (#"width=5" height=3 password="SUPER_SECRET""#, #"width=5" height=3 password=[REDACTED]"#),
            ("It's '90s music password='SUPER_SECRET'", "It's '90s music password=[REDACTED]"),
        ]
        for item in c2Defect28SecretCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertFalse(r1.contains("SUPER_SECRET"), "C2-DEFECT-28 leak in '\(r1)'")
            XCTAssertEqual(r1, item.expected, "C2-DEFECT-28 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "C2-DEFECT-28 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "C2-DEFECT-28 pass-3 idempotency failed for '\(item.input)'")
        }

        let c2Defect28PreservedCases: [String] = [
            #"{"msg":"password: ","other":"ok"}"#,
            #"{"msg": "err password: " , "other": "ok"}"#,
            "[{\"msg\": \"err password: \"\n}, {\"a\": \"b\"}]",
            "msg='err password: ' done next='ok'",
        ]
        for input in c2Defect28PreservedCases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, input, "C2-DEFECT-28 corrupted closing quote for '\(input)'")
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(r3, r1)
        }

        // C2-DEFECT-29: Dotted and >32-char adjacent keys (up to 256 chars) remain 3-pass idempotent
        let longKey33 = String(repeating: "x", count: 33)
        let longKey128 = String(repeating: "y", count: 128)
        let c2Defect29Cases: [(input: String, expected: String)] = [
            (#"token="a"user.name=alice"#, "token=[REDACTED]user.name=alice"),
            (#"token="a"user.name:alice"#, "token=[REDACTED]user.name:alice"),
            (#"token="a""# + longKey33 + "=bar", "token=[REDACTED]" + longKey33 + "=bar"),
            (#"token="a""# + longKey128 + "=baz", "token=[REDACTED]" + longKey128 + "=baz"),
        ]
        for item in c2Defect29Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.expected, "C2-DEFECT-29 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "C2-DEFECT-29 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "C2-DEFECT-29 pass-3 idempotency failed for '\(item.input)'")
        }
    }

    func testIteration8EscapedWhitespaceBase64PaddingAndStructuralClosingQuotes() throws {
        // DEFECT-30: \r / \t and Level-2 \\r / \\t before sensitive keys across all 4 key/header passes
        // plus Windows-style \\token=SECRET preservation.
        let defect30Cases: [(input: String, expected: String, forbidden: [String], checkJSON: Bool)] = [
            (#"{"log":"msg=\"unclosed\rpassword=\"SECRET_L2\""}"#, #"{"log":"msg=\"unclosed\rpassword=[REDACTED]"}"#, ["SECRET_L2"], true),
            (#"{"log":"msg=ok\tpassword=\"SECRET_L2\""}"#, #"{"log":"msg=ok\tpassword=[REDACTED]"}"#, ["SECRET_L2"], true),
            (#"{"log":"ok\rpassword=SECRET_1"}"#, #"{"log":"ok\rpassword=[REDACTED]"}"#, ["SECRET_1"], true),
            (#"{"log":"ok\tCookie: sid=SECRET_1"}"#, #"{"log":"ok\tCookie: [REDACTED]"}"#, ["SECRET_1"], true),
            (#"{"log":"ok\rCookie: sid=SECRET_CK_R"}"#, #"{"log":"ok\rCookie: [REDACTED]"}"#, ["SECRET_CK_R"], true),
            (#"{"log":"ok\rAuthorization: Basic dXNlcjpwYXNz"}"#, #"{"log":"ok\rAuthorization: [REDACTED]"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"ok\tAuthorization: Basic SECRET_AU_T"}"#, #"{"log":"ok\tAuthorization: [REDACTED]"}"#, ["SECRET_AU_T"], true),
            (#"{"log":"ok\tX-Api-Key: SECRET_1"}"#, #"{"log":"ok\tX-Api-Key: [REDACTED]"}"#, ["SECRET_1"], true),
            (#"{"log":"ok\rpassword: SECRET_KC_R"}"#, #"{"log":"ok\rpassword: [REDACTED]"}"#, ["SECRET_KC_R"], true),
            (#"{"log":"ok\tpassword: SECRET_1"}"#, #"{"log":"ok\tpassword: [REDACTED]"}"#, ["SECRET_1"], true),
            (#"{"outer":"{\"log\":\"ok\\rpassword=\\\"SECRET_1\\\"\"}"}"#, #"{"outer":"{\"log\":\"ok\\rpassword=[REDACTED]\"}"}"#, ["SECRET_1"], true),
            (#"{"outer":"{\"log\":\"ok\\tpassword=\\\"SECRET_1\\\"\"}"}"#, #"{"outer":"{\"log\":\"ok\\tpassword=[REDACTED]\"}"}"#, ["SECRET_1"], true),
            (#"{"path":"C:\\token=SECRET_WIN"}"#, #"{"path":"C:\\token=[REDACTED]"}"#, ["SECRET_WIN"], true),
        ]
        for item in defect30Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-30 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-30 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-30 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-30 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-30 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-31: Spoofed [REDACTED] Base64-padding bypass before quotes / %3D / %-delimiters
        // while preserving real adjacent quoted keys.
        let defect31Cases: [(input: String, expected: String, forbidden: [String], checkJSON: Bool)] = [
            (#"{"log":"token=[REDACTED]dXNlcjpwYXNz="}"#, #"{"log":"token=[REDACTED]"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz=\""}"#, #"{"log":"msg=\"token=[REDACTED]\""}"#, ["dXNlcjpwYXNz"], true),
            (#"msg="token=[REDACTED]dXNlcjpwYXNz=""#, #"msg="token=[REDACTED]""#, ["dXNlcjpwYXNz"], false),
            (#"msg='token=[REDACTED]dXNlcjpwYXNz='"#, #"msg='token=[REDACTED]'"#, ["dXNlcjpwYXNz"], false),
            ("'token=[REDACTED]dXNlcjpwYXNz='", "'token=[REDACTED]'", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz%3D", "token=[REDACTED]", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]SECRET_B64%3D%3D", "token=[REDACTED]", ["SECRET_B64"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%26ok=1", "token=[REDACTED]%26ok=1", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz%3D%26ok=1", "token=[REDACTED]%26ok=1", ["dXNlcjpwYXNz"], false),
            (#"token="a"user="alice""#, #"token=[REDACTED]user="alice""#, [], false),
            (#"{"log":"token=\"a\"user=\"alice\""}"#, #"{"log":"token=[REDACTED]user=\"alice\""}"#, [], true),
        ]
        for item in defect31Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-31 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-31 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-31 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-31 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-31 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-32: JSON \n / \r / \t before Bearer, eyJ JWS/JWE, emails, and generic JWTs
        let defect32Cases: [(input: String, expected: String, forbidden: [String])] = [
            (#"{"log":"line1\nBearer SUPER_SECRET_TOKEN"}"#, #"{"log":"line1\nBearer [REDACTED]"}"#, ["SUPER_SECRET_TOKEN"]),
            (#"{"log":"line1\rBearer SUPER_SECRET_TOKEN"}"#, #"{"log":"line1\rBearer [REDACTED]"}"#, ["SUPER_SECRET_TOKEN"]),
            (#"{"log":"line1\tBearer SUPER_SECRET_TOKEN"}"#, #"{"log":"line1\tBearer [REDACTED]"}"#, ["SUPER_SECRET_TOKEN"]),
            (#"{"log":"line1\neyJhbGciOiJub25lIn0.e30."}"#, #"{"log":"line1\n[REDACTED]"}"#, ["eyJhbGciOiJub25lIn0"]),
            (#"{"log":"line1\neyJhbGciOiJkaXIifQ.aaa.bbb.ccc.ddd"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["eyJhbGciOiJkaXIifQ"]),
            (#"{"log":"line1\nuser@example.com"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["user@example.com"]),
            (#"{"log":"line1\ruser@example.com"}"#, #"{"log":"line1\r[REDACTED]"}"#, ["user@example.com"]),
            (#"{"log":"line1\tuser@example.com"}"#, #"{"log":"line1\t[REDACTED]"}"#, ["user@example.com"]),
            (#"{"log":"line1\nABCDEFGHIJKL.MNOPQRSTUVWX.YZ0123456789"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["ABCDEFGHIJKL"]),
        ]
        for item in defect32Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-32 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-32 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-32 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-32 pass-3 idempotency failed for '\(item.input)'")
            _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-32 invalid JSON '\(r1)'")
        }

        // DEFECT-33: Space/punctuation-prefixed quoted secrets when QuoteTracker parity is inverted
        let defect33Cases: [(input: String, expected: String, forbidden: [String], checkJSON: Bool)] = [
            ("msg=\"line1\nline2\" password=\" SUPER_SECRET\"", "msg=\"line1\nline2\" password=[REDACTED]", ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" password=\",SUPER_SECRET\"", "msg=\"line1\nline2\" password=[REDACTED]", ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" password: \" SUPER_SECRET\"", "msg=\"line1\nline2\" password: [REDACTED]", ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" X-Api-Key: \" SUPER_SECRET\"", "msg=\"line1\nline2\" X-Api-Key: [REDACTED]", ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" Authorization: \" Basic dXNlcjpwYXNz\"", "msg=\"line1\nline2\" Authorization: [REDACTED]", ["dXNlcjpwYXNz"], false),
            (#"width=5" height=3 password=" SUPER_SECRET""#, #"width=5" height=3 password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password=",SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password=";SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password="&SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password=" dXNlcjpwYXNz=""#, #"width=5" password=[REDACTED]"#, ["dXNlcjpwYXNz"], false),
            ("It's '90s password=' SUPER_SECRET'", "It's '90s password=[REDACTED]", ["SUPER_SECRET"], false),
            ("It's '90s music password=' SUPER_SECRET'", "It's '90s music password=[REDACTED]", ["SUPER_SECRET"], false),
            ("It's '90s password: ' SUPER_SECRET'", "It's '90s password: [REDACTED]", ["SUPER_SECRET"], false),
            ("msg=[user]'s error password=' SUPER_SECRET'", "msg=[user]'s error password=[REDACTED]", ["SUPER_SECRET"], false),
            (#"{"log":"width=5\" password=\",SUPER_SECRET\""}"#, #"{"log":"width=5\" password=[REDACTED]"}"#, ["SUPER_SECRET"], true),
            (#"{"log":"width=5\" password=\" ,SUPER_SECRET\""}"#, #"{"log":"width=5\" password=[REDACTED]"}"#, ["SUPER_SECRET"], true),
        ]
        for item in defect33Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-33 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-33 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-33 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-33 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-33 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-34: Q3 closing \" followed by space / \n + another field inside JSON must stay intact & 3-pass idempotent
        let defect34Cases: [String] = [
            #"{"log":"msg=\"err password=\" next=\"ok\""}"#,
            #"{"log":"msg=\"err password: \" next=\"ok\""}"#,
            #"{"log":"msg=\"err password=\"\nnext=\"ok\""}"#,
        ]
        for input in defect34Cases {
            let r1 = KioskRedactor.redact(input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, input, "DEFECT-34 corrupted adjacent field for '\(input)'")
            XCTAssertEqual(r2, r1, "DEFECT-34 pass-2 idempotency failed for '\(input)'")
            XCTAssertEqual(r3, r1, "DEFECT-34 pass-3 idempotency failed for '\(input)'")
            _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-34 invalid JSON '\(r1)'")
        }
    }

    func testIteration9EscapedBoundariesBase64PaddingStructuralQuotesAndIdempotency() throws {
        // DEFECT-35: JSON-escaped \n / \r / \t before SSNs, PANs, Phones (incl. +1), and URL-encoded Cookies/Headers/KeyColon
        let defect35Cases: [(input: String, expected: String, forbidden: [String])] = [
            (#"{"log":"line1\n123-45-6789"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["123-45-6789"]),
            (#"{"log":"line1\r123-45-6789"}"#, #"{"log":"line1\r[REDACTED]"}"#, ["123-45-6789"]),
            (#"{"log":"line1\t123-45-6789"}"#, #"{"log":"line1\t[REDACTED]"}"#, ["123-45-6789"]),
            (#"{"log":"line1\n4111111111111111"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["4111111111111111"]),
            (#"{"log":"line1\t4111-1111-1111-1111"}"#, #"{"log":"line1\t[REDACTED]"}"#, ["4111-1111-1111-1111"]),
            (#"{"log":"line1\n555-123-4567"}"#, #"{"log":"line1\n[REDACTED]"}"#, ["555-123-4567"]),
            (#"{"log":"line1\t(555) 123-4567"}"#, #"{"log":"line1\t[REDACTED]"}"#, ["555", "4567"]),
            (#"{"log":"line1\r+1-555-123-4567"}"#, #"{"log":"line1\r[REDACTED]"}"#, ["+1-555-123-4567", "+[REDACTED]"]),
            (#"{"log":"ok\nCookie%3Asid=SECRET_UC"}"#, #"{"log":"ok\nCookie%3A[REDACTED]"}"#, ["SECRET_UC"]),
            (#"{"log":"ok\rAuthorization%3ABasic%20SECRET_UA"}"#, #"{"log":"ok\rAuthorization%3A[REDACTED]"}"#, ["SECRET_UA"]),
            (#"{"log":"ok\tpassword%3ASECRET_UKC"}"#, #"{"log":"ok\tpassword%3A[REDACTED]"}"#, ["SECRET_UKC"]),
        ]
        for item in defect35Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-35 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-35 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-35 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-35 pass-3 idempotency failed for '\(item.input)'")
            _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-35 invalid JSON '\(r1)'")
        }

        // DEFECT-36: isNonBase64PaddingValueStart Q3/Q4 whitespace skip and %22/%27 trailing quotes
        let defect36Cases: [(input: String, expected: String, forbidden: [String], checkJSON: Bool)] = [
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz=\" next=ok"}"#, #"{"log":"msg=\"token=[REDACTED]\" next=ok"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz=\"\nnext=ok"}"#, #"{"log":"msg=\"token=[REDACTED]\"\nnext=ok"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz=\" next=\"ok\""}"#, #"{"log":"msg=\"token=[REDACTED]\" next=\"ok\""}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz=\"\nnext=\"ok\""}"#, #"{"log":"msg=\"token=[REDACTED]\"\nnext=\"ok\""}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"msg=\"token=[REDACTED]dXNlcjpwYXNz%3D\" next=\"ok\""}"#, #"{"log":"msg=\"token=[REDACTED]\" next=\"ok\""}"#, ["dXNlcjpwYXNz"], true),
            (#"{"outer":"{\"log\":\"msg=\\\"token=[REDACTED]dXNlcjpwYXNz=\\\" next=ok\"}"}"#, #"{"outer":"{\"log\":\"msg=\\\"token=[REDACTED]\\\" next=ok\"}"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"outer":"{\"log\":\"msg=\\\"token=[REDACTED]dXNlcjpwYXNz=\\\"\\nnext=ok\"}"}"#, #"{"outer":"{\"log\":\"msg=\\\"token=[REDACTED]\\\"\\nnext=ok\"}"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"a=\\\"token=[REDACTED]dXNlcjpwYXNz=\\\" next=\\\"ok\\\""}"#, #"{"log":"a=\\\"token=[REDACTED]\\\" next=\\\"ok\\\""}"#, ["dXNlcjpwYXNz"], true),
            ("token=[REDACTED]dXNlcjpwYXNz=%22", "token=[REDACTED]", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz%3D%22", "token=[REDACTED]", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%27%26next=ok", "token=[REDACTED]%26next=ok", ["dXNlcjpwYXNz"], false),
            // Real adjacent quoted keys must remain preserved
            (#"token="a"user="alice""#, #"token=[REDACTED]user="alice""#, [], false),
            (#"{"log":"token=\"a\"user=\"alice\""}"#, #"{"log":"token=[REDACTED]user=\"alice\""}"#, [], true),
        ]
        for item in defect36Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-36 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-36 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-36 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-36 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-36 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-37: Punctuation + space/punct/quote/bracket/backslash prefixed quoted secrets under inverted QuoteTracker parity
        let defect37Cases: [(input: String, expected: String, forbidden: [String], checkJSON: Bool)] = [
            ("msg=\"line1\nline2\" password=\", SUPER_SECRET\"", "msg=\"line1\nline2\" password=[REDACTED]", ["SUPER_SECRET"], false),
            (#"width=5" password="; SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password="),SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password="&&SUPER_SECRET""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password=";[SUPER_SECRET]""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            (#"width=5" password=",{SUPER_SECRET}""#, #"width=5" password=[REDACTED]"#, ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" password=\" , SUPER_SECRET\"", "msg=\"line1\nline2\" password=[REDACTED]", ["SUPER_SECRET"], false),
            ("msg=\"line1\nline2\" password=\",'SUPER_SECRET'\"", "msg=\"line1\nline2\" password=[REDACTED]", ["SUPER_SECRET"], false),
            (#"{"log":"width=5\" password=\", SUPER_SECRET\""}"#, #"{"log":"width=5\" password=[REDACTED]"}"#, ["SUPER_SECRET"], true),
            (#"{"log":"width=5\" password=\",\\nSUPER_SECRET\""}"#, #"{"log":"width=5\" password=[REDACTED]"}"#, ["SUPER_SECRET"], true),
            ("msg=\"line1\nline2\" Authorization: \", Basic dXNlcjpwYXNz\"", "msg=\"line1\nline2\" Authorization: [REDACTED]", ["dXNlcjpwYXNz"], false),
            ("('90s) password=', SUPER_SECRET'", "('90s) password=[REDACTED]", ["SUPER_SECRET"], false),
        ]
        for item in defect37Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-37 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-37 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-37 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-37 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-37 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-38: Standalone quoted tokens, apostrophes, and space/punct-prefixed next fields after real closing quotes
        let defect38PreservedCases: [(input: String, checkJSON: Bool)] = [
            (#"msg="err password=" foo "bar""#, false),
            (#"msg="err password: " foo "bar""#, false),
            ("msg='err password=' foo 'bar'", false),
            (#"{"log":"msg=\"err password=\" foo \"bar\""}"#, true),
            (#"{"outer":"{\"log\":\"msg=\\\"err password=\\\" foo \\\"bar\\\"\"}"}"#, true),
            ("msg='err password=' user's next='ok'", false),
            (#"msg="err password=" next=" ""#, false),
            (#"{"log":"msg=\"err password=\" next=\" \""}"#, true),
            (#"msg="err password=" next=",ok""#, false),
            (#"{"log":"msg=\"err password=\" next=\",ok\""}"#, true),
            (#"msg="err password=" next=";ok""#, false),
            (#"{"log":"msg=\"err password=\" next=\"}ok\""}"#, true),
        ]
        for item in defect38PreservedCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.input, "DEFECT-38 corrupted benign text for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-38 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-38 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-38 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-39: scanUnquotedValue must not swallow JSON-escaped \n / \r / \t + subsequent fields on Pass 2
        let defect39Cases: [(input: String, expected: String, forbidden: [String])] = [
            (#"{"log":"ok\rpassword=\"SECRET_C1\"\tCookie: a=SECRET_C2"}"#, #"{"log":"ok\rpassword=[REDACTED]\tCookie: [REDACTED]"}"#, ["SECRET_C1", "SECRET_C2"]),
            (#"{"log":"ok\rpassword=\"SECRET_C1\"\nCookie: a=SECRET_C2"}"#, #"{"log":"ok\rpassword=[REDACTED]\nCookie: [REDACTED]"}"#, ["SECRET_C1", "SECRET_C2"]),
            (#"{"log":"ok\rpassword=\"SECRET_C1\"\rCookie: a=SECRET_C2"}"#, #"{"log":"ok\rpassword=[REDACTED]\rCookie: [REDACTED]"}"#, ["SECRET_C1", "SECRET_C2"]),
            (#"{"log":"password=\"SECRET_C1\"\nnext=ok"}"#, #"{"log":"password=[REDACTED]\nnext=ok"}"#, ["SECRET_C1"]),
            (#"{"log":"password=\"SECRET_C1\"\tnext=ok"}"#, #"{"log":"password=[REDACTED]\tnext=ok"}"#, ["SECRET_C1"]),
        ]
        for item in defect39Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-39 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-39 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-39 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-39 pass-3 idempotency failed for '\(item.input)'")
            _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-39 invalid JSON '\(r1)'")
        }

        // DEFECT-40: Inverted-parity Base64-padded secret followed immediately by text or next field
        let defect40A = #"width=5" password=" dXNlcjpwYXNz="foo"#
        let defect40AR1 = KioskRedactor.redact(defect40A)
        XCTAssertFalse(defect40AR1.contains("dXNlcjpwYXNz"), "DEFECT-40 leak in '\(defect40AR1)'")
        XCTAssertEqual(defect40AR1, #"width=5" password=[REDACTED]foo"#)

        let defect40B = #"width=5" password=" dXNlcjpwYXNz=" next="ok""#
        let defect40BR1 = KioskRedactor.redact(defect40B)
        let defect40BR2 = KioskRedactor.redact(defect40BR1)
        let defect40BR3 = KioskRedactor.redact(defect40BR2)
        XCTAssertFalse(defect40BR1.contains("dXNlcjpwYXNz"), "DEFECT-40B leak in '\(defect40BR1)'")
        XCTAssertEqual(defect40BR1, #"width=5" password=[REDACTED] next="ok""#)
        XCTAssertEqual(defect40BR2, defect40BR1)
        XCTAssertEqual(defect40BR3, defect40BR1)
    }

    func testIteration10URLEncodedTerminatorsDepth1LookaheadInchFootAndSingleQuoteApostrophe() throws {
        // DEFECT-41: isNonBase64PaddingValueStart URL-encoded structural terminators (%2C/%7D/%5D/%29) & Q4 ;/&
        let defect41Cases: [(input: String, forbidden: [String], checkJSON: Bool)] = [
            ("%7B%22token%22%3A%22[REDACTED]dXNlcjpwYXNz=%22%7D", ["dXNlcjpwYXNz"], false),
            ("%7B%22token%22%3A%22[REDACTED]dXNlcjpwYXNz%3D%22%7D", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%22%2Cnext=ok", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%27%7D", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%2Cnext=ok", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%7D", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%5D", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz=%29", ["dXNlcjpwYXNz"], false),
            ("token=[REDACTED]dXNlcjpwYXNz%3D%7D", ["dXNlcjpwYXNz"], false),
            (#"{"log":"a=\\\"token=[REDACTED]dXNlcjpwYXNz=\\\";next=ok"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"a=\\\"token=[REDACTED]dXNlcjpwYXNz=\\\"&next=ok"}"#, ["dXNlcjpwYXNz"], true),
        ]
        for item in defect41Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-41 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r2, r1, "DEFECT-41 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-41 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-41 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-42: isURLEncodedDelimiter recognizes %22 and %27
        let defect42Cases: [(input: String, forbidden: [String], mustContain: [String])] = [
            ("url=https://x?q=%22password=SUPERSECRET%22", ["SUPERSECRET"], ["url=https://x?q=%22password=[REDACTED]"]),
            ("url=https://x?q=%27token=SUPERSECRET%27", ["SUPERSECRET"], ["url=https://x?q=%27token=[REDACTED]"]),
            ("msg=%22token=[REDACTED]dXNlcjpwYXNz=%22 next=ok", ["dXNlcjpwYXNz"], ["next=ok"]),
            ("msg=%27token=[REDACTED]dXNlcjpwYXNz=%27%20next=ok", ["dXNlcjpwYXNz"], ["next=ok"]),
        ]
        for item in defect42Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-42 leak '\(secret)' in '\(r1)'")
            }
            for keep in item.mustContain {
                XCTAssertTrue(r1.contains(keep), "DEFECT-42 missing '\(keep)' in '\(r1)'")
            }
            XCTAssertEqual(r2, r1, "DEFECT-42 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-42 pass-3 idempotency failed for '\(item.input)'")
        }

        // DEFECT-43 (Part A & B): Depth-1 lookahead on keySep/standalone delimiters & inch/foot mark parity
        let defect43LeakCases: [(input: String, forbidden: [String], checkJSON: Bool, checkIdempotent: Bool)] = [
            (#"width=5" password=" dXNlcjpwYXNz=" next=" ""#, ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz=" next=",ok""#, ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz=" next=";ok""#, ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz=" next="}ok""#, ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz=" foo " ""#, ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz=" foo ",bar""#, ["dXNlcjpwYXNz"], false, true),
            (#"{"log":"width=5\" password=\" dXNlcjpwYXNz=\" next=\",ok\""}"#, ["dXNlcjpwYXNz"], true, true),
            (#"{"log":"width=5\" password=\" dXNlcjpwYXNz=\" next=\" \""}"#, ["dXNlcjpwYXNz"], true, true),
            (#"{"outer":"{\"log\":\"width=5\\\" password=\\\" dXNlcjpwYXNz=\\\" next=\\\",ok\\\"\"}"}"#, ["dXNlcjpwYXNz"], true, true),
            (#"width=5" password=" my_secret:" next=",ok""#, ["my_secret"], false, true),
            (#"width=5" password=" SECRET_COLON:" next=" ""#, ["SECRET_COLON"], false, true),
            (#"width=5" password=" my_secret:"foo"#, ["my_secret"], false, false),
            ("('90s) password=' dXNlcjpwYXNz=' next=',ok'", ["dXNlcjpwYXNz"], false, true),
            (#"width=5" password=" dXNlcjpwYXNz="foo width=5" password=" dXNlcjpwYXNz="foo "#, ["dXNlcjpwYXNz"], false, false),
            (#"width=5" password=" SECRET_COMMA,"foo"#, ["SECRET_COMMA"], false, false),
            (#"width=5" password=" SECRET_LPAREN("foo"#, ["SECRET_LPAREN"], false, false),
            (#"width=5" password=" SECRET_SEMI;"foo"#, ["SECRET_SEMI"], false, false),
            // Explicit inverted-parity (unclosed quote) variants exercising depth-1 lookahead directly
            (#"msg="oops password=" dXNlcjpwYXNz=" next=" ""#, ["dXNlcjpwYXNz"], false, true),
            (#"msg="oops password=" dXNlcjpwYXNz=" next=",ok""#, ["dXNlcjpwYXNz"], false, true),
            (#"msg="oops password=" dXNlcjpwYXNz=" foo " ""#, ["dXNlcjpwYXNz"], false, true),
            (#"msg="oops password=" dXNlcjpwYXNz=" foo ",bar""#, ["dXNlcjpwYXNz"], false, true),
            (#"msg="oops password=" SECRET_COLON:" next=" ""#, ["SECRET_COLON"], false, true),
            (#"msg="oops password=" SECRET_COMMA,"foo"#, ["SECRET_COMMA"], false, false),
            (#"msg="oops password=" SECRET_LPAREN("foo"#, ["SECRET_LPAREN"], false, false),
            (#"msg="oops password=" SECRET_SEMI;"foo"#, ["SECRET_SEMI"], false, false),
            (#"{"log":"msg=\"oops password=\" dXNlcjpwYXNz=\" next=\",ok\""}"#, ["dXNlcjpwYXNz"], true, true),
        ]
        for item in defect43LeakCases {
            let r1 = KioskRedactor.redact(item.input)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-43 leak '\(secret)' in '\(r1)'")
            }
            if item.checkIdempotent {
                let r2 = KioskRedactor.redact(r1)
                let r3 = KioskRedactor.redact(r2)
                XCTAssertEqual(r2, r1, "DEFECT-43 pass-2 idempotency failed for '\(item.input)'")
                XCTAssertEqual(r3, r1, "DEFECT-43 pass-3 idempotency failed for '\(item.input)'")
            }
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-43 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-43 benign standalone space/punct-prefixed tokens after real closing quotes must be preserved
        let defect43BenignCases: [(input: String, checkJSON: Bool)] = [
            (#"msg="err password=" foo " ""#, false),
            (#"msg="err password=" foo ",bar""#, false),
            (#"msg="err password=", ",bar""#, false),
            (#"{"log":"msg=\"err password=\" foo \",bar\""}"#, true),
        ]
        for item in defect43BenignCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.input, "DEFECT-43 corrupted benign text for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-43 benign pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-43 benign pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-43 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-44: scanQuotedValue skips intra-word apostrophes, punctuation possessives, and decade contractions
        let defect44Cases: [(input: String, expected: String, forbidden: [String])] = [
            ("('90s) password=' user's SECRET'", "('90s) password=[REDACTED]", ["SECRET"]),
            ("('90s) password=' [user]'s SECRET'", "('90s) password=[REDACTED]", ["SECRET"]),
            ("('90s) password=' '90s SECRET'", "('90s) password=[REDACTED]", ["SECRET"]),
            ("width=5' password=' user's SECRET_SQ' next='ok'", "width=5' password=[REDACTED] next='ok'", ["SECRET_SQ"]),
        ]
        for item in defect44Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-44 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-44 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-44 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-44 pass-3 idempotency failed for '\(item.input)'")
        }
    }

    func testIteration11Defect46Through49Regressions() throws {
        // DEFECT-46: Depth-1 lookahead whitespace-only disambiguation under real inverted quote parity across Q1/Q2/Q3/Q4
        let defect46LeakCases: [(input: String, forbidden: [String], checkJSON: Bool)] = [
            (#"note="unclosed password=" dXNlcjpwYXNz=" " ""#, ["dXNlcjpwYXNz"], false),
            (#"note="unclosed password=" dXNlcjpwYXNz=" ",bar""#, ["dXNlcjpwYXNz"], false),
            (#"{"log":"note=\"unclosed password=\" dXNlcjpwYXNz=\" \",bar\""}"#, ["dXNlcjpwYXNz"], true),
            (#"{"log":"note=\"unclosed password=\" dXNlcjpwYXNz=\" \" \""}"#, ["dXNlcjpwYXNz"], true),
            (#"{"outer":"{\"log\":\"note=\\\"unclosed password=\\\" dXNlcjpwYXNz=\\\" \\\",bar\\\"\"}"}"#, ["dXNlcjpwYXNz"], true),
            (#"{"outer":"{\"log\":\"note=\\\"unclosed password=\\\" dXNlcjpwYXNz=\\\" \\\" \\\"\"}"}"#, ["dXNlcjpwYXNz"], true),
            ("note='unclosed password=' dXNlcjpwYXNz=' ',bar'", ["dXNlcjpwYXNz"], false),
            ("note='unclosed password=' dXNlcjpwYXNz=' ' '", ["dXNlcjpwYXNz"], false),
        ]
        for item in defect46LeakCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-46 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r2, r1, "DEFECT-46 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-46 pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-46 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-46 benign preservation: real closing quote followed by next=" " / foo " "
        let defect46BenignCases: [(input: String, checkJSON: Bool)] = [
            (#"msg="err password=" next=" ""#, false),
            (#"msg="err password=" next=" " other="ok""#, false),
            (#"msg="err password=" next=" ", "other":"ok""#, false),
            (#"msg="err password=" foo " ""#, false),
            (#"{"log":"msg=\"err password=\" next=\" \""}"#, true),
            (#"{"log":"msg=\"err password=\" next=\" \" other=\"ok\""}"#, true),
            (#"{"outer":"{\"log\":\"msg=\\\"err password=\\\" next=\\\" \\\"\"}"}"#, true),
        ]
        for item in defect46BenignCases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            XCTAssertEqual(r1, item.input, "DEFECT-46 corrupted benign text for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-46 benign pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-46 benign pass-3 idempotency failed for '\(item.input)'")
            if item.checkJSON {
                _ = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any], "DEFECT-46 invalid JSON '\(r1)'")
            }
        }

        // DEFECT-47: isSingleQuoteApostrophe punctuation-preceded decades & adjacent key=
        let defect47Cases: [(input: String, expected: String, forbidden: [String])] = [
            ("password='('90s) SECRET'", "password=[REDACTED]", ["SECRET"]),
            ("password='['90s] SECRET'", "password=[REDACTED]", ["SECRET"]),
            ("('90s) msg='err password=' foo 'bar'", "('90s) msg='err password=' foo 'bar'", []),
            ("['90s] msg='err password=' foo 'bar'", "['90s] msg='err password=' foo 'bar'", []),
            ("password='SECRET'next='ok'", "password=[REDACTED]next='ok'", ["SECRET"]),
            ("era='90s' password='SECRET'", "era='90s' password=[REDACTED]", ["SECRET"]),
        ]
        for item in defect47Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-47 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-47 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-47 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-47 pass-3 idempotency failed for '\(item.input)'")
        }

        // DEFECT-48: redactURLEncodedKeyColon even-backslash %5C%5C%22 parity, benign URL-encoded JSON & unquoted primitive terminators
        let defect48Cases: [(input: String, expected: String, forbidden: [String])] = [
            (
                "%7B%22password%22%3A%22secret%5C%5C%22%2C%22user%22%3A%22alice%22%7D",
                "%7B%22password%22%3A%22[REDACTED]%22%2C%22user%22%3A%22alice%22%7D",
                ["secret"]
            ),
            (
                "%7B%22password%22%3A%22secret%5C%5C%22%7D",
                "%7B%22password%22%3A%22[REDACTED]%22%7D",
                ["secret"]
            ),
            (
                "%7B%22password%22%3A%22secret%5C%22more%22%7D",
                "%7B%22password%22%3A%22[REDACTED]%22%7D",
                ["secret", "more"]
            ),
            (
                "%7B%22password%22%3A%22secret%5C%5C%5C%22more%22%7D",
                "%7B%22password%22%3A%22[REDACTED]%22%7D",
                ["secret", "more"]
            ),
            (
                "%7B%22msg%22%3A%22err%20password%3A%22%2C%22other%22%3A%22ok%22%7D",
                "%7B%22msg%22%3A%22err%20password%3A%22%2C%22other%22%3A%22ok%22%7D",
                []
            ),
            (
                "%7B%27msg%27%3A%27err%20password%3A%27%2C%27other%27%3A%27ok%27%7D",
                "%7B%27msg%27%3A%27err%20password%3A%27%2C%27other%27%3A%27ok%27%7D",
                []
            ),
            (
                "%7B%22pin%22%3A1234%2C%22user%22%3A%22alice%22%7D",
                "%7B%22pin%22%3A[REDACTED]%2C%22user%22%3A%22alice%22%7D",
                ["1234"]
            ),
            (
                "password%3A%22%20SECRET%22",
                "password%3A%22[REDACTED]%22",
                ["SECRET"]
            ),
        ]
        for item in defect48Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-48 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-48 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-48 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-48 pass-3 idempotency failed for '\(item.input)'")
        }

        // DEFECT-49 (C2-DEFECT-43): redactURLEncodedKeyColon line-scoped range-end high-water mark
        let defect49Cases: [(input: String, expected: String, forbidden: [String])] = [
            (
                "%22password%22%3A%22unclosed1\n%22password%22%3A%22part1%20SUPERSECRET%20part2%22",
                "%22password%22%3A%22[REDACTED]\n%22password%22%3A%22[REDACTED]%22",
                ["unclosed1", "SUPERSECRET", "part2"]
            ),
            (
                "%22password%22%3A%22unclosed1%0A%22password%22%3A%22part1%20SUPERSECRET%20part2%22",
                "%22password%22%3A%22[REDACTED]%0A%22password%22%3A%22[REDACTED]%22",
                ["unclosed1", "SUPERSECRET", "part2"]
            ),
            (
                "%27password%27%3A%27unclosed1\n%27password%27%3A%27part1%20SUPERSECRET%20part2%27",
                "%27password%27%3A%27[REDACTED]\n%27password%27%3A%27[REDACTED]%27",
                ["unclosed1", "SUPERSECRET", "part2"]
            ),
            (
                "token%3A%22unclosed1%0D%22token%22%3A%22prefix%3BSUPERSECRET%22",
                "token%3A%22[REDACTED]%0D%22token%22%3A%22[REDACTED]%22",
                ["unclosed1", "SUPERSECRET"]
            ),
        ]
        for item in defect49Cases {
            let r1 = KioskRedactor.redact(item.input)
            let r2 = KioskRedactor.redact(r1)
            let r3 = KioskRedactor.redact(r2)
            for secret in item.forbidden {
                XCTAssertFalse(r1.contains(secret), "DEFECT-49 leak '\(secret)' in '\(r1)'")
            }
            XCTAssertEqual(r1, item.expected, "DEFECT-49 mismatch for '\(item.input)'")
            XCTAssertEqual(r2, r1, "DEFECT-49 pass-2 idempotency failed for '\(item.input)'")
            XCTAssertEqual(r3, r1, "DEFECT-49 pass-3 idempotency failed for '\(item.input)'")
        }
    }
}

