import Foundation
import Testing
@testable import EZSwitch

struct UpstreamFailureDetailTests {
    private func remote(apiKey: String = "sk-remote-private-key-12345",
                        extraHeaders: [String: String] = ["X-Provider-Secret": "header-secret-98765",
                                                         "Authorization": "Bearer header-bearer-98765"]) -> RemoteModel {
        RemoteModel(id: UUID(), name: "Test provider", apiKey: apiKey, model: "test-model",
                    extraHeaders: extraHeaders, apiEndpoints: .all(baseURL: "https://upstream.example.test/v1"))
    }

    private func response(_ status: Int = 400, headers: [String: String] = [:],
                          contentType: String? = "application/json") throws -> HTTPURLResponse {
        var fields = headers
        if let contentType { fields["Content-Type"] = contentType }
        return try #require(HTTPURLResponse(url: URL(string: "https://upstream.example.test/v1/chat/completions")!,
                                            statusCode: status, httpVersion: nil, headerFields: fields))
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    @Test func extractsRealNestedProviderErrorWithoutStatusPrefix() throws {
        let body = data(#"{"error":{"type":"invalid_request_error","code":"model_not_found","param":"model","message":"The model `missing-model` does not exist"},"debug":{"raw":"arbitrary object"},"choices":[{"message":{"content":"private chat"}}]}"#)
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["x-request-id": "req_abc123", "Retry-After": "30"]),
            body: body, remote: remote()))

        #expect(result.hasPrefix("message=The model `missing-model` does not exist"))
        #expect(result.contains("type=invalid_request_error"))
        #expect(result.contains("code=model_not_found"))
        #expect(result.contains("param=model"))
        #expect(result.contains("request-id=req_abc123"))
        #expect(result.contains("retry-after=30"))
        #expect(!result.contains("arbitrary object"))
        #expect(!result.contains("private chat"))
        #expect(!result.contains("HTTP"))
        #expect(!result.contains("\n"))
        #expect(result.count <= 400)
    }

    @Test func acceptsAllowedTopLevelStringsAndIgnoresOtherKeys() throws {
        let body = data(#"{"message":"Model is temporarily unavailable","detail":"Retry with a smaller request","error":"capacity_exhausted","code":"top_level_code","type":"top_level_type","choices":[{"message":{"content":"private chat"}}]}"#)
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: body, remote: remote(apiKey: "", extraHeaders: [:])))

        #expect(result.contains("message=Model is temporarily unavailable"))
        #expect(result.contains("detail=Retry with a smaller request"))
        #expect(result.contains("error=capacity_exhausted"))
        #expect(!result.contains("top_level_code"))
        #expect(!result.contains("top_level_type"))
        #expect(!result.contains("private chat"))
    }

    @Test func extractsNumericErrorCodeAndDropsNonStringErrorFields() throws {
        let numeric = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: data(#"{"error":{"code":400,"message":"Request schema is invalid"}}"#),
            remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(numeric.contains("message=Request schema is invalid"))
        #expect(numeric.contains("code=400"))

        let objects = data(#"{"error":{"message":{"msg":"VISIBLE-OBJECT"},"param":["body"],"type":42,"code":{"value":"nested"}},"message":["VISIBLE-ARRAY"],"detail":[null,"VISIBLE-STRING",{"msg":{"text":"VISIBLE-DETAIL"},"loc":{"x":1},"type":false}],"choices":[{"message":{"content":"VISIBLE-CHAT"}}]}"#)
        #expect(UpstreamFailureDetail.extract(response: try response(), body: objects,
                                              remote: remote(apiKey: "", extraHeaders: [:] )) == nil)
    }

    @Test func extractsFastAPIDetailsButNeverInputOrContext() throws {
        let payload: [String: Any] = ["detail": [
            ["type": "missing", "loc": ["body", "messages", 0, "content"], "msg": "Field required",
             "input": ["role": "user", "content": "PRIVATE-CHAT-CONTENT"], "ctx": ["error": "CTX-ONLY-DATA"]],
            ["type": "string_type", "loc": ["body", "temperature"], "msg": "Input should be a valid number",
             "input": "INPUT-ONLY-DATA"],
            ["type": "literal_error", "loc": ["body", "model"],
             "msg": "Input should be 'fast' or 'reasoning'", "input": "OTHER-INPUT"],
            ["type": "extra_forbidden", "loc": ["body", "tool_call", "arguments"],
             "msg": "Extra inputs are not permitted"],
            ["type": "value_error", "loc": ["body", "messages", 1], "msg": "Value error, invalid message"]
        ]]
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: try JSONSerialization.data(withJSONObject: payload),
            remote: remote(apiKey: "", extraHeaders: [:])))

        #expect(result.contains("detail=body.messages.0.content: Field required (missing)"))
        #expect(result.contains("detail=body.temperature: Input should be a valid number (string_type)"))
        #expect(result.contains("detail=body.model: Input should be 'fast' or 'reasoning' (literal_error)"))
        #expect(result.components(separatedBy: "detail=").count - 1 == 3)
        #expect(!result.contains("PRIVATE-CHAT-CONTENT"))
        #expect(!result.contains("CTX-ONLY-DATA"))
        #expect(!result.contains("INPUT-ONLY-DATA"))
        #expect(!result.contains("OTHER-INPUT"))
        #expect(!result.contains("Extra inputs are not permitted"))
        #expect(result.count <= 400)
    }

    @Test func clipsAnOverlongValidationMessageButNotTheWholeSummary() throws {
        let message = Array(repeating: "word", count: 40).joined(separator: " ")
        let payload: [String: Any] = ["detail": [
            ["type": "value_error", "loc": ["body", "prompt"], "msg": message, "input": "PRIVATE-CHAT-CONTENT"]
        ]]
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: try JSONSerialization.data(withJSONObject: payload),
            remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(result.hasPrefix("detail=body.prompt: word word word"))
        #expect(result.hasSuffix("… (value_error)"))
        #expect(!result.contains("PRIVATE-CHAT-CONTENT"))
        #expect(!result.contains(message))
        #expect(result.count <= 400)
    }

    @Test func returnsOnlyValidatedRequestIdAndRetryAfterWithoutOtherBodyDetail() throws {
        let value = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["x-request-id": "req-header-42", "Retry-After": "60"]),
            body: data("{}"), remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(value == "request-id=req-header-42; retry-after=60")

        let dated = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["request-id": "req_date", "retry-after": "Wed, 21 Oct 2015 07:28:00 GMT"]),
            body: data("{}"), remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(dated == "request-id=req_date; retry-after=Wed, 21 Oct 2015 07:28:00 GMT")

        let fallback = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["x-request-id": "bad id with spaces", "request-id": "req_multi_99"]),
            body: data("{}"), remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(fallback == "request-id=req_multi_99")
    }

    @Test func rejectsUnsafeRequestIdentifiersAndRetryHints() throws {
        let invalidHeaders: [[String: String]] = [
            ["x-request-id": "https://evil.example/key", "retry-after": "999999999"],
            ["x-request-id": "sk-live-1234567890abcdef", "retry-after": "60; DROP TABLE"],
            ["x-request-id": "has control", "retry-after": "-1"],
            ["x-request-id": String(repeating: "a", count: 81), "retry-after": "Wed, 21 Oct 2015 07:28:00 GMT extra"]
        ]
        for headers in invalidHeaders {
            #expect(UpstreamFailureDetail.extract(response: try response(headers: headers), body: data("{}"),
                                                  remote: remote(apiKey: "", extraHeaders: [:] )) == nil)
        }

        let configured = remote(apiKey: "", extraHeaders: ["X-Custom-ID": "header-secret-98765"])
        #expect(UpstreamFailureDetail.extract(
            response: try response(headers: ["x-request-id": "header-secret-98765"]), body: data("{}"),
            remote: configured) == nil)
        let onlyBadRetry = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["x-request-id": "req_good", "retry-after": "https://evil.example/"]),
            body: data("{}"), remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(onlyBadRetry == "request-id=req_good")
    }

    @Test func rejectsHTMLAndNonJSONAndSuccessfulResponses() throws {
        for body in ["<!doctype html><html><body>Bad Gateway</body></html>", "Bad Request: plain text",
                     "{\"error\":\"unfinished\"", "[{\"message\":\"array is not an error envelope\"}]",
                     "\"message\"", ""] {
            #expect(UpstreamFailureDetail.extract(
                response: try response(headers: ["x-request-id": "req_should_not_leak", "retry-after": "30"]),
                body: Data(body.utf8), remote: remote()) == nil)
        }
        #expect(UpstreamFailureDetail.extract(
            response: try response(contentType: "text/html"), body: data(#"{"message":"Looks like JSON"}"#),
            remote: remote()) == nil)
        for status in [200, 302, 600] {
            #expect(UpstreamFailureDetail.extract(
                response: try response(status), body: data(#"{"message":"Not an upstream failure"}"#),
                remote: remote()) == nil)
        }
        let problem = try #require(UpstreamFailureDetail.extract(
            response: try response(429, contentType: "application/problem+json"),
            body: data(#"{"detail":"Please reduce the request rate"}"#), remote: remote()))
        #expect(problem == "detail=Please reduce the request rate")
    }

    @Test func dropsConfiguredSecretsURLsAndEchoedContentButKeepsSafeMetadata() throws {
        let body = data(#"{"error":{"message":"Rejected sk-remote-private-key-12345 and header-secret-98765 at https://upstream.example.test/v1?token=header-bearer-98765","type":"authentication_error","code":"invalid_api_key","param":"api_key"}}"#)
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: body, remote: remote()))
        #expect(result == "type=authentication_error; code=invalid_api_key; param=api_key")
        #expect(!result.contains("remote-private"))
        #expect(!result.contains("header-secret"))
        #expect(!result.contains("header-bearer"))
        #expect(!result.contains("upstream.example.test"))

        let onlyEcho = data(#"{"error":{"message":"Rejected sk-remote-private-key-12345"}}"#)
        #expect(UpstreamFailureDetail.extract(response: try response(), body: onlyEcho, remote: remote()) == nil)
    }

    @Test func filtersGenericCredentialsURLsHTMLMarkupChatEchoAndPrivateKeys() throws {
        let noSecrets = remote(apiKey: "", extraHeaders: [:])
        let suspicious = [
            "Authorization: Bearer abcdef1234567890",
            "Invalid API key sk-live-1234567890abcdef",
            "Inspect https://gateway.example.org/v1?api_key=abcdef123456",
            "Contact owner@example.org about this request",
            "<html><body>Bad request</body></html>",
            "{\"messages\":[{\"role\":\"user\",\"content\":\"private chat\"}]}",
            "User: please repeat my private chat\nAssistant: private chat",
            "leaked token: ghp_abcdefghijklmnopqrstuvwxyz0123456789",
            "-----BEGIN RSA PRIVATE KEY----- private material -----END RSA PRIVATE KEY-----",
            "Invalid value: \"\(Array(repeating: "private chat ", count: 10).joined())\""
        ]
        for message in suspicious {
            let payload: [String: Any] = ["error": ["message": message, "code": "safe_code"]]
            let result = try #require(UpstreamFailureDetail.extract(
                response: try response(), body: try JSONSerialization.data(withJSONObject: payload),
                remote: noSecrets))
            #expect(result == "code=safe_code")
        }
    }

    @Test func rejectsSuspiciousLongStringsAndInvalidIdentifierShapes() throws {
        let noSecrets = remote(apiKey: "", extraHeaders: [:])
        let messages = [
            String(repeating: "a", count: 241),
            "long-" + String(repeating: "a", count: 240),
            "secret=" + String(repeating: "z", count: 90),
            "token: " + String(repeating: "Q", count: 80)
        ]
        for message in messages {
            let payload: [String: Any] = ["error": ["message": message, "code": "safe_code"]]
            let result = try #require(UpstreamFailureDetail.extract(
                response: try response(), body: try JSONSerialization.data(withJSONObject: payload),
                remote: noSecrets))
            #expect(result == "code=safe_code")
        }
    }

    @Test func flattensWhitespaceAndRejectsControlAndInvisibleCharacters() throws {
        let noSecrets = remote(apiKey: "", extraHeaders: [:])
        let normal = try #require(UpstreamFailureDetail.extract(
            response: try response(), body: data(#"{"message":"  Invalid\tmodel\n for\r\n this request  "}"#),
            remote: noSecrets))
        #expect(normal == "message=Invalid model for this request")
        #expect(!normal.contains("\n"))
        #expect(!normal.contains("\t"))

        let badScalars = ["\u{001B}[31mbad", "\u{202E}bad", "\u{200B}bad", "\u{0000}bad", "\u{FEFF}bad"]
        for scalar in badScalars {
            let payload: [String: Any] = ["error": ["message": scalar, "code": "safe_code"]]
            let body = try JSONSerialization.data(withJSONObject: payload)
            if scalar.unicodeScalars.first?.value == 0xFEFF {
                #expect(UpstreamFailureDetail.extract(response: try response(), body: body,
                                                       remote: noSecrets) == nil)
                continue
            }
            let result = try #require(UpstreamFailureDetail.extract(
                response: try response(), body: body, remote: noSecrets))
            #expect(result == "code=safe_code",
                    "unexpectedly normalized or displayed scalar U+\(String(scalar.unicodeScalars.first?.value ?? 0, radix: 16))")
        }
    }

    @Test func boundsCompositeOutputWhileKeepingHeaders() throws {
        let message = Array(repeating: "word", count: 48).joined(separator: " ")
        let manyDetails = (0..<20).map { index -> [String: Any] in
            ["type": "value_error", "loc": ["body", "items", index],
             "msg": "Please correct this item before retrying", "input": "PRIVATE-CHAT-CONTENT"]
        }
        let payload: [String: Any] = [
            "error": ["message": message, "type": "invalid_request_error", "code": "invalid_value", "param": "items"],
            "detail": manyDetails
        ]
        let requestID = "req_" + String(repeating: "a", count: 76)
        let result = try #require(UpstreamFailureDetail.extract(
            response: try response(headers: ["request-id": requestID, "retry-after": "60"]),
            body: try JSONSerialization.data(withJSONObject: payload), remote: remote(apiKey: "", extraHeaders: [:])))
        #expect(result.hasPrefix("message=word word word"))
        #expect(result.contains("request-id=\(requestID)"))
        #expect(result.contains("retry-after=60"))
        #expect(!result.contains("PRIVATE-CHAT-CONTENT"))
        #expect(result.count <= 400)
    }

    @Test func returnsNilWhenThereAreNoAllowedFieldsOrOnlyUnsafeMetadata() throws {
        let noSecrets = remote(apiKey: "", extraHeaders: [:])
        for body in ["{}", #"{"status":"error","code":"bad_request","type":"invalid_request_error"}"#,
                     #"{"error":{"message":123}}"#,
                     #"{"detail":[{"loc":["body","model"]}]}"#] {
            #expect(UpstreamFailureDetail.extract(response: try response(), body: data(body),
                                                  remote: noSecrets) == nil)
        }
        let unsafeMetadata = data(#"{"error":{"type":"https://evil.example/secret","code":"sk-live-1234567890abcdef","param":"{\"messages\":[{\"role\":\"user\"}]}"}}"#)
        #expect(UpstreamFailureDetail.extract(response: try response(), body: unsafeMetadata,
                                              remote: noSecrets) == nil)
    }

    // MARK: - summary

    private func noSecrets() -> RemoteModel { remote(apiKey: "", extraHeaders: [:]) }

    private static let emptyBody = "上游没有返回任何正文"
    private static let htmlBody = "上游返回的是网页而不是错误详情"
    private static let unparsedBody = "上游返回的内容无法解析"
    private static let noSafeField = "上游返回的错误详情没有可安全展示的信息"

    private func summary(_ body: String, status: Int = 400, headers: [String: String] = [:],
                         contentType: String? = "application/json",
                         remote: RemoteModel? = nil) throws -> String {
        UpstreamFailureDetail.summary(response: try response(status, headers: headers, contentType: contentType),
                                      body: Data(body.utf8), remote: remote ?? noSecrets())
    }

    @Test func summaryReusesSafeJsonFieldsAndVerifiedHeadersWithoutStatus() throws {
        let body = data(#"{"error":{"type":"invalid_request_error","code":"model_not_found","param":"model","message":"The model `missing-model` does not exist"},"debug":{"raw":"arbitrary object"},"choices":[{"message":{"content":"private chat"}}]}"#)
        let result = UpstreamFailureDetail.summary(
            response: try response(headers: ["x-request-id": "req_abc123", "Retry-After": "30"]),
            body: body, remote: remote())

        #expect(result == "message=The model `missing-model` does not exist; type=invalid_request_error; "
                          + "code=model_not_found; param=model; request-id=req_abc123; retry-after=30")
        #expect(!result.contains("arbitrary object"))
        #expect(!result.contains("private chat"))
        #expect(!result.contains("HTTP"))
        #expect(!result.contains("400"))
        #expect(!result.contains("\n"))
    }

    @Test func summaryExplainsWhyNoBodyDetailCouldBeExtracted() throws {
        #expect(try summary("") == Self.emptyBody)
        #expect(try summary("<!doctype html><html><body>Bad Gateway</body></html>", contentType: "text/html")
                == Self.htmlBody)
        // 没有 HTML Content-Type 时按形态识别网页，且不会被当成白名单纯文本错误。
        #expect(try summary("<html><body>503 Service Unavailable</body></html>") == Self.htmlBody)
        #expect(try summary(#"{"message":"Looks like JSON"}"#, contentType: "text/html") == Self.htmlBody)
        #expect(try summary("Bad Request: plain text", contentType: "text/plain") == Self.unparsedBody)
        #expect(try summary(#"{"error":"unfinished"#) == Self.unparsedBody)
        #expect(try summary(#"[{"message":"array is not an error envelope"}]"#) == Self.unparsedBody)
        #expect(try summary(#""message""#) == Self.unparsedBody)
        #expect(try summary("Too Many Requests\u{202E}", contentType: "text/plain") == Self.unparsedBody)
        #expect(try summary("{}") == Self.noSafeField)
        #expect(try summary(#"{"status":"error","code":"bad_request"}"#) == Self.noSafeField)
        #expect(try summary(#"{"error":{"message":123}}"#) == Self.noSafeField)
        #expect(try summary(#"{"error":{"message":"Rejected sk-remote-private-key-12345"}}"#,
                            remote: remote()) == Self.noSafeField)

        // 与 extract 一致：BOM、超大正文、非错误状态都不解析正文。
        let bom = Data([0xEF, 0xBB, 0xBF]) + data(#"{"message":"Looks like JSON"}"#)
        #expect(UpstreamFailureDetail.summary(response: try response(), body: bom, remote: noSecrets()) == Self.unparsedBody)
        #expect(UpstreamFailureDetail.summary(response: try response(),
                                              body: Data(repeating: 0x61, count: 64 * 1024 + 1),
                                              remote: noSecrets()) == Self.unparsedBody)
        #expect(try summary(#"{"message":"Not an upstream failure"}"#, status: 200) == Self.noSafeField)
        #expect(try summary(#"{"error":{"message":"VISIBLE-CHAT-CONTENT"}}"#, status: 302) == Self.noSafeField)
    }

    @Test func summaryKeepsVerifiedHeadersNextToTheBodyReason() throws {
        let headers = ["x-request-id": "req_header_42", "Retry-After": "60"]
        let prefix = "request-id=req_header_42; retry-after=60; "
        #expect(try summary("", headers: headers) == prefix + Self.emptyBody)
        #expect(try summary("<!doctype html><html></html>", headers: headers, contentType: "text/html")
                == prefix + Self.htmlBody)
        #expect(try summary("Bad Request: plain text", headers: headers, contentType: "text/plain")
                == prefix + Self.unparsedBody)
        #expect(try summary("{}", headers: headers) == prefix + Self.noSafeField)

        // 未通过校验的头部字段照旧丢弃，只保留安全的那些。
        #expect(try summary("", headers: ["x-request-id": "bad id with spaces", "retry-after": "999999999"])
                == Self.emptyBody)
        let configured = remote(apiKey: "", extraHeaders: ["X-Custom-ID": "header-secret-98765"])
        let secretRequestID = try summary("{}", headers: ["x-request-id": "header-secret-98765", "Retry-After": "60"],
                                          remote: configured)
        #expect(secretRequestID == "retry-after=60; " + Self.noSafeField)
        let fallback = try summary("{}", headers: ["x-request-id": "https://evil.example/key",
                                                   "request-id": "req_multi_99", "retry-after": "-1"],
                                   remote: configured)
        #expect(fallback == "request-id=req_multi_99; " + Self.noSafeField)
    }

    @Test func summaryRecognizesWhitelistedPlainTextErrorsWithoutEchoingTheBody() throws {
        let cases: [(body: String, expected: String)] = [
            ("Bad Gateway", "message=Bad gateway"),
            ("502 Bad Gateway\n", "message=Bad gateway"),
            ("503 Service Unavailable", "message=Service unavailable"),
            ("429 Too Many Requests", "message=Too many requests"),
            ("too many requests.", "message=Too many requests"),
            ("Internal Server Error", "message=Internal server error"),
            ("504 Gateway Timeout", "message=Gateway timed out"),
            ("401 Unauthorized", "message=Unauthorized"),
            ("Bad   Gateway", "message=Bad gateway"),
            ("upstream connect error or disconnect/reset before headers. reset reason: connection failure",
             "message=Upstream connection failed")
        ]
        for testCase in cases {
            #expect(try summary(testCase.body, status: 502, contentType: "text/plain") == testCase.expected,
                    "body: \(testCase.body)")
        }

        let withHeaders = try summary("502 Bad Gateway\n", status: 502,
                                      headers: ["request-id": "req_plain_1", "retry-after": "30"], contentType: "text/plain")
        #expect(withHeaders == "message=Bad gateway; request-id=req_plain_1; retry-after=30")

        // 任意文本（哪怕包含白名单短语、凭据或 HTML）都不会被回显。
        for body in ["Bad Gateway: upstream returned sk-live-1234567890abcdef",
                     "Bad Request: token=hidden",
                     "Bad Gateway today",
                     "Bad Gateway header-secret-98765",
                     "<html><body>503 Service Unavailable</body></html>"] {
            let result = try summary(body, contentType: "text/plain", remote: remote())
            #expect(result == (body.hasPrefix("<") ? Self.htmlBody : Self.unparsedBody), "body: \(body)")
            #expect(!result.contains("Bad"), "body: \(body)")
            #expect(!result.contains("sk-live"), "body: \(body)")
            #expect(!result.contains("hidden"), "body: \(body)")
            #expect(!result.contains("header-secret"), "body: \(body)")
            #expect(!result.contains("<"), "body: \(body)")
        }

        // 非错误状态不提取纯文本错误，和 JSON 字段一样保持关闭。
        #expect(try summary("Too Many Requests", status: 200, contentType: "text/plain") == Self.unparsedBody)
    }

    @Test func summaryClipsLongSafeJsonMessagesOnlyAfterCheckingTheWholeText() throws {
        let long = Array(repeating: "reduce request size", count: 14).joined(separator: " ") // 279 chars

        let longBody = try JSONSerialization.data(withJSONObject: ["error": ["message": long, "code": "rate_limited"]])
        let result = UpstreamFailureDetail.summary(response: try response(), body: longBody, remote: noSecrets())
        #expect(result.hasPrefix("message=reduce request size reduce request size"))
        #expect(result.hasSuffix("…; code=rate_limited"))
        #expect(!result.contains(long))
        #expect(result.count <= 400)

        // 凭据位于截短点之后：必须先检查完整文本再截短，否则半截文本会被误判为安全。
        let padding = Array(repeating: "reduce request size", count: 12).joined(separator: " ") // 239 chars
        let unsafe = padding + " api_key=abcdef1234567890"
        let unsafeBody = try JSONSerialization.data(withJSONObject: ["error": ["message": unsafe, "code": "safe_code"]])
        #expect(UpstreamFailureDetail.summary(response: try response(), body: unsafeBody, remote: noSecrets())
                == "code=safe_code")
        let unsafeOnly = try JSONSerialization.data(withJSONObject: ["error": ["message": unsafe]])
        #expect(UpstreamFailureDetail.summary(response: try response(), body: unsafeOnly, remote: noSecrets())
                == Self.noSafeField)

        // 超过长文本上限（标量数或字节数）仍整条丢弃。
        for tooLong in [Array(repeating: "word", count: 700).joined(separator: " "),   // 3498 scalars
                        Array(repeating: "word", count: 1000).joined(separator: " ")] { // 4999 bytes
            let body = try JSONSerialization.data(withJSONObject: ["message": tooLong])
            #expect(UpstreamFailureDetail.summary(response: try response(), body: body, remote: noSecrets())
                    == Self.noSafeField)
        }

        // FastAPI 校验项的 msg 同样先检查后截短；input / ctx 永不读取。
        let detailMessage = Array(repeating: "word", count: 60).joined(separator: " ") // 299 chars
        let payload: [String: Any] = ["detail": [
            ["type": "value_error", "loc": ["body", "prompt"], "msg": detailMessage, "input": "PRIVATE-CHAT-CONTENT"]
        ]]
        let detail = UpstreamFailureDetail.summary(
            response: try response(), body: try JSONSerialization.data(withJSONObject: payload), remote: noSecrets())
        #expect(detail.hasPrefix("detail=body.prompt: word word word"))
        #expect(detail.hasSuffix("… (value_error)"))
        #expect(!detail.contains("PRIVATE-CHAT-CONTENT"))
        #expect(!detail.contains(detailMessage))
    }

    @Test func extractKeepsItsStrictMessageLimitWhileSummaryClips() throws {
        let long = Array(repeating: "reduce request size", count: 14).joined(separator: " ")
        let body = try JSONSerialization.data(withJSONObject: ["message": long])
        #expect(UpstreamFailureDetail.extract(response: try response(), body: body, remote: noSecrets()) == nil)
        let result = UpstreamFailureDetail.summary(response: try response(), body: body, remote: noSecrets())
        #expect(result.hasPrefix("message=reduce request size"))
        #expect(result.hasSuffix("…"))
        #expect(!result.contains(long))
    }
}
