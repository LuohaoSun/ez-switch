import CoreFoundation
import Foundation

/// 从上游失败响应中提取可安全展示的简短原因。
///
/// 只接受常见的错误壳与 FastAPI 校验项；不回显请求、不序列化任意 JSON 对象，也不返回
/// HTTP 状态。凭据、URL、HTML、聊天回显、异常长串和可疑字符串都会被丢弃。最终文本是
/// 单行，最多 400 个字符；没有可展示内容时返回 nil。
enum UpstreamFailureDetail {
    private static let maximumBodyBytes = 64 * 1024
    private static let maximumResultLength = 400
    private static let maximumMessageScalars = 240
    /// summary 允许“完整检查后截短展示”的长文本上限；超过上限仍整条丢弃。
    private static let maximumLongMessageScalars = 2000
    /// summary 展示长消息时截短到的最大长度。
    private static let summaryMessageMaximum = 200
    private static let maximumValidationItems = 3

    static func extract(response: HTTPURLResponse, body: Data, remote: RemoteModel) -> String? {
        compose(response: response, body: body, remote: remote, mode: .extract)
    }

    /// 供日志 / 活动记录展示的摘要，始终返回可展示文本，不含 HTTP 状态码。
    ///
    /// 复用 extract 已验证的安全字段与 request-id / retry-after 校验，并额外支持白名单内的
    /// 纯文本固定错误（只输出固定文案，不回显原文），以及检查完整文本后再截短的长安全 JSON
    /// message。无法提取正文详情时，用面向普通用户的中文句子说明原因（无正文 / 网页 /
    /// 无法解析 / 没有可安全展示的字段），并保留已验证的头部字段。
    static func summary(response: HTTPURLResponse, body: Data, remote: RemoteModel) -> String {
        compose(response: response, body: body, remote: remote, mode: .summary)
            ?? MissingBodyReason.unparsed.rawValue
    }

    private enum Mode: Equatable {
        case extract
        case summary
    }

    /// 无法提取正文安全详情时的原因；只会出现在 summary 结果中。
    private enum MissingBodyReason: String {
        case empty = "上游没有返回任何正文"
        case html = "上游返回的是网页而不是错误详情"
        case unparsed = "上游返回的内容无法解析"
        case noSafeField = "上游返回的错误详情没有可安全展示的信息"
    }

    /// extract 与 summary 共用的提取过程；返回拼好的文本，extract 下可能为 nil。
    private static func compose(response: HTTPURLResponse, body: Data, remote: RemoteModel,
                                mode: Mode) -> String? {
        let isSummary = mode == .summary
        let isErrorStatus = (400..<600).contains(response.statusCode)
        let guarder = ContentGuard(remote: remote)

        var coreParts: [String] = []
        var seen = Set<String>()
        func add(_ part: String?) {
            guard let part, !part.isEmpty, seen.insert(part).inserted else { return }
            coreParts.append(part)
        }

        var parsedEnvelope = false
        var missing: MissingBodyReason?

        if body.isEmpty {
            missing = .empty
        } else if body.count > maximumBodyBytes || body.range(of: Data([0xEF, 0xBB, 0xBF])) != nil {
            // JSONSerialization strips an embedded U+FEFF during decoding. Reject its UTF-8 bytes
            // before parsing so invisible content cannot be normalized into apparently safe text.
            missing = .unparsed
        } else if hasHTMLContentType(response) {
            missing = .html
        } else if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            parsedEnvelope = true
            // 非错误状态（例如 200）绝不读取错误字段，避免把正常响应 / 聊天内容当成错误壳。
            if isErrorStatus {
                func addMessage(_ key: String, _ raw: String?) {
                    guard let raw else { return }
                    let message = isSummary
                        ? guarder.longMessage(raw, maximum: summaryMessageMaximum)
                        : guarder.message(raw)
                    add(message.map { "\(key)=\($0)" })
                }
                let error = object["error"] as? [String: Any]
                addMessage("message", error?["message"] as? String)
                for key in ["message", "detail", "error"] {
                    addMessage(key, object[key] as? String)
                }
                if let details = object["detail"] as? [Any] {
                    var count = 0
                    for entry in details {
                        guard count < maximumValidationItems,
                              let fields = entry as? [String: Any],
                              let rendered = guarder.validationDetail(fields, clipsLongMessages: isSummary)
                        else { continue }
                        let before = coreParts.count
                        add("detail=\(rendered)")
                        if coreParts.count != before { count += 1 }
                    }
                }
                if let error {
                    for key in ["type", "code", "param"] {
                        if let value = error[key], let clean = guarder.errorField(key, value) {
                            add("\(key)=\(clean)")
                        }
                    }
                }
            }
            if coreParts.isEmpty { missing = .noSafeField }
        } else if isSummary, let rawText = String(data: body, encoding: .utf8) {
            // 非 JSON（或非对象 JSON）：先排除网页，再整段匹配纯文本固定错误白名单，绝不回显原文。
            if looksLikeHTML(rawText) {
                missing = .html
            } else if isErrorStatus, let fixed = plainTextError(rawText) {
                add("message=\(fixed)")
            } else {
                missing = .unparsed
            }
        } else {
            missing = .unparsed
        }

        let headerParts = guarder.headerParts(response)

        if !isSummary {
            // extract 保持原有门控：非错误状态、非 JSON 对象壳都不返回任何内容。
            guard isErrorStatus, parsedEnvelope else { return nil }
        }

        // summary 没有正文详情时要追加原因，先为其预留空间（头部字段本身上限约 134 字符，不受影响）。
        let reason = (missing ?? .noSafeField).rawValue
        let reasonSpace = isSummary ? reason.count + 2 : 0
        // 头部字段单独校验并预留空间，避免长错误详情挤掉可用的请求 ID / 重试提示。
        let headerText = Self.join(headerParts, limit: maximumResultLength - reasonSpace)
        let reserved = headerText.map { $0.count + (coreParts.isEmpty ? 0 : 2) } ?? 0
        if let coreText = Self.join(coreParts, limit: maximumResultLength - reserved) {
            return headerText.map { coreText + "; " + $0 } ?? coreText
        }
        // extract：没有可展示正文时只返回头部字段（可能为 nil）。
        // summary：正文没有可展示详情（或字段都因长度被丢弃）时说明原因，并保留已验证的头部字段。
        guard isSummary else { return headerText }
        return headerText.map { $0 + "; " + reason } ?? reason
    }

    private static func join(_ parts: [String], limit: Int) -> String? {
        var result = ""
        for part in parts where !part.isEmpty {
            let separator = result.isEmpty ? "" : "; "
            guard result.count + separator.count + part.count <= limit else { continue }
            result += separator + part
        }
        return result.isEmpty ? nil : result
    }

    /// 检查通过后的展示截短：超过上限时保留前缀并以省略号结尾。
    private static func clip(_ text: String, maximum: Int) -> String {
        guard text.count > maximum else { return text }
        let prefix = String(text.prefix(maximum - 1)).trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }

    private static func hasHTMLContentType(_ response: HTTPURLResponse) -> Bool {
        guard let contentType = response.value(forHTTPHeaderField: "Content-Type") else { return false }
        return contentType.split(separator: ";", maxSplits: 1).first?.lowercased().contains("html") == true
    }

    /// 没有 HTML Content-Type 时按正文形态兜底判断网页 / 标记文本；只用于归类原因，不展示原文。
    private static func looksLikeHTML(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<") else { return false }
        let folded = comparisonText(String(trimmed.prefix(512))).lowercased()
        guard folded.hasPrefix("<") else { return false }
        for marker in ["<!doctype", "<html", "<head", "<body", "<title", "<script", "<style", "<!--", "<?xml"] {
            if folded.hasPrefix(marker) { return true }
        }
        var rest = folded.unicodeScalars.dropFirst()
        guard let first = rest.first else { return false }
        switch first.value {
        case 33, 47, 63: return true // "!" / "/" / "?" 开头都是标记文本
        default: break
        }
        guard isASCIIAlphanumeric(first) else { return false }
        rest = rest.dropFirst()
        while let scalar = rest.first, isASCIIAlphanumeric(scalar) || scalar.value == 45 || scalar.value == 58 {
            rest = rest.dropFirst() // 跳过标签名（字母数字、"-"、":"）
        }
        guard let boundary = rest.first else { return false }
        // 标签名之后必须紧跟空白、">" 或 "/"，避免把 "<unknown" 这类普通文本当成网页。
        return boundary.value == 62 || boundary.value == 47 || boundary.value == 32
            || boundary.value == 9 || boundary.value == 10 || boundary.value == 13
    }

    /// 常见的纯文本固定错误。只按整段正文精确匹配并返回固定文案，绝不回显原文。
    private static let plainTextErrors: [(matches: String, display: String)] = [
        ("bad request", "Bad request"),
        ("unauthorized", "Unauthorized"),
        ("forbidden", "Forbidden"),
        ("not found", "Not found"),
        ("method not allowed", "Method not allowed"),
        ("not allowed", "Method not allowed"),
        ("request timeout", "Request timed out"),
        ("request time-out", "Request timed out"),
        ("timeout", "Request timed out"),
        ("payload too large", "Request payload too large"),
        ("request entity too large", "Request payload too large"),
        ("content too large", "Request payload too large"),
        ("too many requests", "Too many requests"),
        ("rate limit exceeded", "Rate limit exceeded"),
        ("rate limit reached", "Rate limit exceeded"),
        ("insufficient quota", "Quota exceeded"),
        ("quota exceeded", "Quota exceeded"),
        ("exceeded your current quota", "Quota exceeded"),
        ("invalid api key", "Invalid API key"),
        ("incorrect api key provided", "Invalid API key"),
        ("model not found", "Model not found"),
        ("context length exceeded", "Context length exceeded"),
        ("maximum context length exceeded", "Context length exceeded"),
        ("internal server error", "Internal server error"),
        ("internal error", "Internal server error"),
        ("bad gateway", "Bad gateway"),
        ("gateway timeout", "Gateway timed out"),
        ("gateway time-out", "Gateway timed out"),
        ("service unavailable", "Service unavailable"),
        ("service temporarily unavailable", "Service temporarily unavailable"),
        ("temporarily unavailable", "Service temporarily unavailable"),
        ("overloaded", "Server is overloaded"),
        ("server is overloaded", "Server is overloaded"),
        ("no healthy upstream", "No healthy upstream"),
        ("upstream request timeout", "Upstream request timed out"),
        ("upstream connect error or disconnect/reset before headers. reset reason: connection failure",
         "Upstream connection failed"),
        ("upstream connect error or disconnect/reset before headers. reset reason: connection termination",
         "Upstream connection failed")
    ]

    /// 匹配纯文本固定错误：忽略大小写 / 全半角 / 多余空白，允许结尾标点与 nginx 风格的前导
    /// 状态码（如 "502 Bad Gateway"）。整段正文不等于白名单短语时返回 nil。
    private static func plainTextError(_ raw: String) -> String? {
        guard let text = cleanText(raw, maximumScalars: maximumMessageScalars) else { return nil }
        var key = comparisonText(text).lowercased()
        let trailing: Set<Character> = [".", "!", "?", "。"]
        while let last = key.last, trailing.contains(last) { key.removeLast() }
        var candidates = [key]
        if let space = key.firstIndex(of: " ") {
            let head = key[key.startIndex..<space]
            if head.unicodeScalars.count == 3, head.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) {
                candidates.append(String(key[key.index(after: space)...]))
            }
        }
        for candidate in candidates {
            if let entry = plainTextErrors.first(where: { $0.matches == candidate }) {
                return entry.display
            }
        }
        return nil
    }

    private static func cleanText(_ raw: String, maximumScalars: Int) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 4096, !hasDisallowedScalars(raw) else { return nil }
        let normalized = raw.precomposedStringWithCompatibilityMapping
        guard normalized.utf8.count <= 4096, !hasDisallowedScalars(normalized) else { return nil }
        let compact = normalized.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !compact.isEmpty,
              compact.unicodeScalars.count <= maximumScalars,
              compact.count <= maximumScalars,
              compact.utf8.count <= 4096 else { return nil }
        return compact
    }

    private static func comparisonText(_ text: String) -> String {
        let normalized = text.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        return normalized.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func hasDisallowedScalars(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x09, 0x0A, 0x0D:
                continue
            case 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0x9F,
                 0xAD, 0x061C, 0x180B...0x180F,
                 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F,
                 0xFE00...0xFE0F, 0xFEFF, 0xFFF9...0xFFFB,
                 0xE0000...0xE007F, 0xE0100...0xE01EF:
                return true
            default:
                if (0xFDD0...0xFDEF).contains(value) || value & 0xFFFF == 0xFFFE || value & 0xFFFF == 0xFFFF {
                    return true
                }
            }
        }
        return false
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122: return true
        default: return false
        }
    }

    private static func matches(_ text: String, anyOf patterns: [String]) -> Bool {
        patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 凭据/密钥的形式，以及不能出现在可展示文本里的内容类型。
    private static let credentialPatterns: [String] = [
        #"\b(?:bearer|basic)\s+[a-z0-9._~+/=-]{8,}"#,
        #"\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|secret|password|passwd|pwd|credential|credentials|authorization|proxy-authorization|cookie|set-cookie|session[_-]?id)\s*(?:[:=]|\bis\b)\s*["']?[a-z0-9._/+-]{8,}"#,
        #"\b(?:sk|pk|rk)-[a-z0-9_-]{6,}"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr|github_pat)[_-][a-z0-9_]{12,}"#,
        #"\bxox[baprs]-[a-z0-9-]{10,}"#,
        #"\b(?:akia|asia)[a-z0-9]{12,}"#,
        #"\baiza[a-z0-9_-]{12,}"#,
        #"\b(?:glpat|hf|npm|pypi)[_-][a-z0-9_-]{16,}"#,
        #"\b(?:dop_v1|doo_v1)_[a-z0-9]{16,}"#,
        #"\beyj[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}"#,
        #"-{5}begin [a-z0-9 ]{0,40}private key-{5}"#
    ]

    private static let displayUnsafePatterns: [String] = [
        #"\b[a-z][a-z0-9+.-]{1,15}:\/\/"#,
        #"\b(?:https?|ftp|file|wss?|data|javascript|mailto|blob):"#,
        #"\bwww\.[a-z0-9-]+(?:\.[a-z0-9-]+)+"#,
        #"\b(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d{1,5})?/[^\s]*"#,
        #"\b[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\b"#,
        #"(?:<!doctype\s+html|<!--|</?(?:html|head|body|title|script|style|iframe|svg|div|span|p|a|b|i|em|strong|br|ul|ol|li|table|tr|td|th|pre|code|form|input|button|img|meta|link|h[1-6])\b[^<>]{0,200}>)"#,
        #"(?:<\|im_(?:start|end|sep)\|>|\[/?inst\]|<start_of_turn>|<end_of_turn>|<\|(?:system|user|assistant)\|>|###\s*(?:instruction|response|user|assistant|human)\b)"#,
        #"\b(?:user|assistant|human|system)\s*:\s*"#,
        #""(?:messages|roles?|contents?|choices?)"\s*:"#,
        #"\b(?:messages|contents?)\b\s*(?:=|:)\s*[\[{]"#
    ]

    private static let opaqueTokenPatterns: [String] = [
        #"\b[a-f0-9]{32,}\b"#,
        #"\b[a-z0-9+/]{40,}={0,2}\b"#,
        #"\b[a-z0-9_+/=-]{80,}\b"#
    ]

    private static func hasUnsafeDisplayContent(_ text: String) -> Bool {
        if matches(text, anyOf: credentialPatterns) || matches(text, anyOf: displayUnsafePatterns)
            || matches(text, anyOf: opaqueTokenPatterns) {
            return true
        }
        return looksLikeSerializedData(text) || containsLongQuotedRun(text)
    }

    private static func hasCredential(_ text: String) -> Bool {
        matches(text, anyOf: credentialPatterns)
    }

    private static func looksLikeSerializedData(_ text: String) -> Bool {
        if text.contains("```") { return true }
        guard text.contains("{") || text.contains("[") else { return false }
        return (text.contains("\"") || text.contains("\\\"")) && text.contains(":")
    }

    private static func containsLongQuotedRun(_ text: String, threshold: Int = 80) -> Bool {
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("`", "`")]
        for (open, close) in pairs {
            var start: String.Index?
            var index = text.startIndex
            while index < text.endIndex {
                let character = text[index]
                if let startIndex = start {
                    if character == close {
                        if text.distance(from: startIndex, to: index) >= threshold { return true }
                        start = nil
                    }
                } else if character == open {
                    start = text.index(after: index)
                }
                index = text.index(after: index)
            }
        }
        return false
    }

    private static func isHTTPDate(_ text: String) -> Bool {
        guard text.unicodeScalars.allSatisfy({
            isASCIIAlphanumeric($0) || [32, 44, 45, 58].contains($0.value)
        }) else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.isLenient = false
        return formatter.date(from: text) != nil
    }

    private struct ContentGuard {
        private let secrets: [String]

        init(remote: RemoteModel) {
            var candidates: [String] = [remote.apiKey]
            for value in remote.extraHeaders.values {
                candidates.append(value)
                candidates.append(contentsOf: value.split(whereSeparator: { $0.isWhitespace }).map(String.init))
            }
            for kind in EndpointKind.allCases where remote.apiEndpoints[kind].enabled {
                if let host = URL(string: remote.apiEndpoints[kind].baseURL)?.host {
                    candidates.append(host)
                }
            }
            var unique = Set<String>()
            for candidate in candidates {
                let folded = UpstreamFailureDetail.comparisonText(candidate)
                if !folded.isEmpty { unique.insert(folded) }
            }
            secrets = unique.sorted()
        }

        private func containsConfiguredSecret(_ text: String) -> Bool {
            let folded = UpstreamFailureDetail.comparisonText(text)
            return secrets.contains { folded.contains($0) }
        }

        func message(_ raw: String) -> String? {
            guard let text = UpstreamFailureDetail.cleanText(raw, maximumScalars: 240),
                  !containsConfiguredSecret(text),
                  !UpstreamFailureDetail.hasUnsafeDisplayContent(text) else { return nil }
            return text
        }

        func clippedMessage(_ raw: String, maximum: Int) -> String? {
            guard let text = message(raw) else { return nil }
            return UpstreamFailureDetail.clip(text, maximum: maximum)
        }

        /// summary 专用：对完整文本（有界）做同样的安全检查后再截短展示。
        /// 先检查后截短，截断不会把凭据 / URL / 回显内容切出检查范围。
        func longMessage(_ raw: String, maximum: Int) -> String? {
            guard let text = UpstreamFailureDetail.cleanText(raw, maximumScalars: UpstreamFailureDetail.maximumLongMessageScalars),
                  !containsConfiguredSecret(text),
                  !UpstreamFailureDetail.hasUnsafeDisplayContent(text) else { return nil }
            return UpstreamFailureDetail.clip(text, maximum: maximum)
        }

        func metadata(_ raw: String, maximum: Int = 80) -> String? {
            guard let text = UpstreamFailureDetail.cleanText(raw, maximumScalars: maximum),
                  !containsConfiguredSecret(text),
                  !UpstreamFailureDetail.hasUnsafeDisplayContent(text) else { return nil }
            return text
        }

        func errorField(_ key: String, _ value: Any) -> String? {
            if let text = value as? String { return metadata(text, maximum: key == "param" ? 120 : 80) }
            guard key == "code", let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let numeric = number.doubleValue
            guard numeric.isFinite, numeric.rounded() == numeric, abs(numeric) <= 999_999_999 else { return nil }
            return String(Int64(numeric))
        }

        private func locationToken(_ raw: String) -> String? {
            guard let text = metadata(raw, maximum: 48),
                  text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." || $0 == "$" })
            else { return nil }
            return text
        }

        private func location(_ value: Any) -> String? {
            if let single = value as? String { return locationToken(single) }
            guard let components = value as? [Any], !components.isEmpty, components.count <= 8 else { return nil }
            var tokens: [String] = []
            for component in components {
                if let text = component as? String {
                    guard let token = locationToken(text) else { return nil }
                    tokens.append(token)
                } else if let number = component as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID() {
                    let numeric = number.doubleValue
                    guard numeric.isFinite, numeric.rounded() == numeric,
                          numeric >= 0, numeric <= 999_999 else { return nil }
                    tokens.append(String(Int64(numeric)))
                } else {
                    return nil
                }
            }
            let joined = tokens.joined(separator: ".")
            return joined.count <= 96 ? joined : nil
        }

        func validationDetail(_ fields: [String: Any], clipsLongMessages: Bool = false) -> String? {
            // 有意不读取 input / ctx：它们通常直接携带整段请求或聊天内容。
            let rawMessage = fields["msg"] as? String
            let message: String?
            if clipsLongMessages {
                message = rawMessage.flatMap { longMessage($0, maximum: 160) }
            } else {
                message = rawMessage.flatMap { clippedMessage($0, maximum: 160) }
            }
            let type = (fields["type"] as? String).flatMap { metadata($0, maximum: 40) }
            guard message != nil || type != nil else { return nil }
            let path = fields["loc"].flatMap { location($0) }
            var rendered = path ?? ""
            if let message {
                rendered += rendered.isEmpty ? message : ": \(message)"
            }
            if let type {
                if message != nil, !rendered.isEmpty {
                    rendered += " (\(type))"
                } else if !rendered.isEmpty {
                    rendered += " (\(type))"
                } else {
                    rendered = type
                }
            }
            return rendered.count <= 400 ? rendered : nil
        }

        private func safeRequestID(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= 80,
                  let first = trimmed.unicodeScalars.first,
                  UpstreamFailureDetail.isASCIIAlphanumeric(first) else { return nil }
            let allowedPunctuation: Set<Unicode.Scalar> = [".", "_", ":", "-"]
            guard trimmed.unicodeScalars.allSatisfy({
                UpstreamFailureDetail.isASCIIAlphanumeric($0) || allowedPunctuation.contains($0)
            }),
                  !containsConfiguredSecret(trimmed),
                  !UpstreamFailureDetail.hasCredential(trimmed) else { return nil }
            return trimmed
        }

        private func safeRetryAfter(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 64, !containsConfiguredSecret(trimmed) else { return nil }
            if trimmed.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) {
                guard trimmed.count <= 9, let seconds = Int(trimmed), (0...604_800).contains(seconds) else {
                    return nil
                }
                return String(seconds)
            }
            return UpstreamFailureDetail.isHTTPDate(trimmed) ? trimmed : nil
        }

        func headerParts(_ response: HTTPURLResponse) -> [String] {
            var parts: [String] = []
            let requestIDNames = ["x-request-id", "request-id", "x-amzn-requestid", "x-ms-request-id",
                                  "apim-request-id"]
            for name in requestIDNames {
                if let raw = response.value(forHTTPHeaderField: name), let value = safeRequestID(raw) {
                    parts.append("request-id=\(value)")
                    break
                }
            }
            if let raw = response.value(forHTTPHeaderField: "Retry-After"),
               let value = safeRetryAfter(raw) {
                parts.append("retry-after=\(value)")
            }
            return parts
        }
    }
}
