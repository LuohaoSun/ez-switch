import Foundation

/// 配置脱敏与还原。
///
/// - 脱敏（核心 → 前端）：`RemoteModel.apiKey`、请求头值、Base URL 里的 userinfo / 敏感查询参数、
///   扩展配置里名字像 secret 的字段与带 userinfo 的 URL 字符串，全部换成占位符。
///   空值保持为空（前端据此区分“未设置”与“已保存”）；模板占位 `sk-REPLACE-ME` 不是 secret，原样保留
///   （前端靠它显示“凭据待配置”）。脱敏是幂等的。
/// - 还原（前端 → 核心）：值恰为占位符表示“沿用核心里的原值”。按远端 `id` + 请求头名 / Base URL 协议 /
///   扩展 JSON 路径查找原值；新增远端（id 不存在）沿用同供应商、同来源的既有成员（对应 `addModel` 复制
///   供应商统一配置的语义）。找不到原值一律拒绝，绝不把占位符写进配置。
enum CoreConfigRedaction {
    /// 通用占位符（apiKey、请求头值、扩展内 secret 字符串）。
    static let placeholder = "<redacted>"
    /// URL 内部占位符（userinfo / 查询参数值）；保持 URL 仍可被解析为有效 http(s) 地址。
    static let urlPlaceholder = "__redacted__"
    /// 示例配置里的模板 key，不是 secret。与 `RemoteModel.needsCredentials` 的判断一致。
    static let templateAPIKey = "sk-REPLACE-ME"

    /// 名字（不区分大小写）包含任一片段即视为 secret。扩展若有别的敏感字段名，应使用这些片段之一，
    /// 或在这里追加。
    static let secretNameFragments = [
        "key", "token", "secret", "password", "passwd", "pwd",
        "credential", "authorization", "auth", "cookie", "bearer", "sig",
    ]

    static func isSecretName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return secretNameFragments.contains { lower.contains($0) }
    }

    static func isPlaceholder(_ value: String) -> Bool { value == placeholder }

    /// 编辑框里的凭据文本 → 提交值。SecureField 初值是占位符，用户可能在其后追加 / 前置输入而不是全选替换：
    /// 去掉残留的占位符后为空，说明用户没改（继续提交占位符 = 沿用核心原值）；
    /// 非空则是用户输入的新值；用户清空文本则提交空串（= 清除 key）。
    static func reconcileEditedCredential(_ text: String) -> String {
        guard text != placeholder, text.contains(placeholder) else { return text }
        let stripped = text.replacingOccurrences(of: placeholder, with: "")
        return stripped.isEmpty ? placeholder : stripped
    }

    // MARK: 脱敏

    static func redact(_ config: AppConfig) -> AppConfig {
        var out = config
        out.remotes = config.remotes.map(redact(_:))
        out.extensions = redact(config.extensions)
        return out
    }

    static func redact(_ remote: RemoteModel) -> RemoteModel {
        var out = remote
        out.apiKey = redactCredential(remote.apiKey)
        out.extraHeaders = remote.extraHeaders.mapValues { redactCredential($0) }
        for kind in EndpointKind.allCases {
            out.apiEndpoints[kind].baseURL = CoreURLSecrets.redact(remote.apiEndpoints[kind].baseURL)
        }
        return out
    }

    static func redactCredential(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == templateAPIKey ? value : placeholder
    }

    static func redact(_ settings: ExtensionSettings) -> ExtensionSettings {
        var out = settings
        for key in settings.extensionKeys {
            guard let value = settings.extensionValue(for: key) else { continue }
            out.setExtensionValue(redactValue(value, secret: isSecretName(key)), for: key)
        }
        return out
    }

    private static func redactValue(_ value: ExtensionJSONValue, secret: Bool) -> ExtensionJSONValue {
        switch value {
        case .null, .bool:
            return value
        case .string(let text):
            if secret { return text.isEmpty ? value : .string(placeholder) }
            return .string(CoreURLSecrets.redact(text))
        case .int, .uint, .decimal, .number:
            return secret ? .string(placeholder) : value
        case .array(let items):
            return .array(items.map { redactValue($0, secret: secret) })
        case .object(let fields):
            var out: [String: ExtensionJSONValue] = [:]
            for (name, field) in fields {
                out[name] = redactValue(field, secret: secret || isSecretName(name))
            }
            return .object(out)
        }
    }

    // MARK: 判断

    /// 该记录是否还带着占位符（即前端拿不到真实凭据，不能直接拿去请求上游）。
    static func containsPlaceholder(_ remote: RemoteModel) -> Bool {
        if remote.apiKey == placeholder { return true }
        if remote.extraHeaders.values.contains(placeholder) { return true }
        return EndpointKind.allCases.contains {
            remote.apiEndpoints[$0].baseURL.contains(urlPlaceholder)
        }
    }

    // MARK: 还原

    /// 把前端回传的配置里的占位符还原成 `current`（核心真实配置）里的原值。
    static func restore(_ incoming: AppConfig, from current: AppConfig) throws -> AppConfig {
        let existing = Dictionary(current.remotes.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        var out = incoming
        out.remotes = try incoming.remotes.map { remote in
            let original = existing[remote.id]
            var template: RemoteModel?
            if original == nil {
                let provider = splitProviderModel(remote.name).provider
                template = incoming.remotes
                    .first { sibling in
                        sibling.id != remote.id && existing[sibling.id] != nil
                            && sibling.source == remote.source
                            && splitProviderModel(sibling.name).provider == provider
                    }
                    .flatMap { existing[$0.id] }
            }
            return try restore(remote, original: original, template: template)
        }
        out.extensions = try restore(incoming.extensions, from: current.extensions)
        return out
    }

    private static func restore(_ incoming: RemoteModel, original: RemoteModel?,
                                template: RemoteModel?) throws -> RemoteModel {
        let source = original ?? template
        let label = incoming.name
        var out = incoming
        if incoming.apiKey == placeholder {
            guard let source else { throw CoreConfigError.unresolvedPlaceholder("\(label) 的 API Key") }
            out.apiKey = source.apiKey
        }
        for (name, value) in incoming.extraHeaders where value == placeholder {
            guard let restored = source?.extraHeaders[name] else {
                throw CoreConfigError.unresolvedPlaceholder("\(label) 的请求头 \(name)")
            }
            out.extraHeaders[name] = restored
        }
        for kind in EndpointKind.allCases {
            let raw = incoming.apiEndpoints[kind].baseURL
            guard raw.contains(urlPlaceholder) else { continue }
            guard let restored = CoreURLSecrets.restore(raw, from: source?.apiEndpoints[kind].baseURL) else {
                throw CoreConfigError.unresolvedPlaceholder("\(label) 的 \(kind.displayName) Base URL")
            }
            out.apiEndpoints[kind].baseURL = restored
        }
        return out
    }

    static func restore(_ incoming: ExtensionSettings,
                        from current: ExtensionSettings) throws -> ExtensionSettings {
        var out = incoming
        for key in incoming.extensionKeys {
            guard let value = incoming.extensionValue(for: key) else { continue }
            let restored = try restoreValue(value, original: current.extensionValue(for: key),
                                            path: "extensions.\(key)")
            out.setExtensionValue(restored, for: key)
        }
        return out
    }

    private static func restoreValue(_ incoming: ExtensionJSONValue, original: ExtensionJSONValue?,
                                     path: String) throws -> ExtensionJSONValue {
        switch incoming {
        case .string(let text):
            if text == placeholder {
                // 占位符可能顶替过非字符串类型（数字 token 等），原值按原类型还原。
                guard let original, original != .null else {
                    throw CoreConfigError.unresolvedPlaceholder(path)
                }
                return original
            }
            if text.contains(CoreConfigRedaction.urlPlaceholder) {
                guard case .string(let originalText)? = original,
                      let restored = CoreURLSecrets.restore(text, from: originalText) else {
                    throw CoreConfigError.unresolvedPlaceholder(path)
                }
                return .string(restored)
            }
            return incoming
        case .object(let fields):
            let originalFields = original?.objectValue
            var out: [String: ExtensionJSONValue] = [:]
            for (name, field) in fields {
                out[name] = try restoreValue(field, original: originalFields?[name],
                                             path: path + "." + name)
            }
            return .object(out)
        case .array(let items):
            // 数组只在长度未变时按下标对应；长度变了则其中的占位符无法可靠还原。
            var originalItems: [ExtensionJSONValue]?
            if case .array(let old)? = original, old.count == items.count { originalItems = old }
            var out: [ExtensionJSONValue] = []
            for (index, item) in items.enumerated() {
                out.append(try restoreValue(item, original: originalItems?[index],
                                            path: "\(path)[\(index)]"))
            }
            return .array(out)
        default:
            return incoming
        }
    }
}

/// URL 字符串里的 secret：userinfo（`user:pass@`）与敏感名字的查询参数值。纯字符串处理，
/// 不经 `URLComponents`，避免重新编码弄坏原始地址；除被替换的部分外逐字节保持。
enum CoreURLSecrets {
    private struct Parts {
        var head: String        // "https://"
        var userinfo: String?
        var host: String        // authority 去掉 userinfo
        var path: String
        var query: String?
        var fragment: String?

        init?(_ raw: String) {
            guard let marker = raw.range(of: "://") else { return nil }
            head = String(raw[..<marker.upperBound])
            let rest = raw[marker.upperBound...]
            let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
            let authority = rest[..<authorityEnd]
            if let at = authority.lastIndex(of: "@") {
                userinfo = String(authority[..<at])
                host = String(authority[authority.index(after: at)...])
            } else {
                userinfo = nil
                host = String(authority)
            }
            var remainder = rest[authorityEnd...]
            if let hash = remainder.firstIndex(of: "#") {
                fragment = String(remainder[remainder.index(after: hash)...])
                remainder = remainder[..<hash]
            } else {
                fragment = nil
            }
            if let mark = remainder.firstIndex(of: "?") {
                query = String(remainder[remainder.index(after: mark)...])
                remainder = remainder[..<mark]
            } else {
                query = nil
            }
            path = String(remainder)
        }

        var string: String {
            head + (userinfo.map { $0 + "@" } ?? "") + host + path
                + (query.map { "?" + $0 } ?? "") + (fragment.map { "#" + $0 } ?? "")
        }
    }

    private struct QueryItem {
        var name: String
        var value: String?
        var text: String { value.map { name + "=" + $0 } ?? name }

        init(_ segment: Substring) {
            if let eq = segment.firstIndex(of: "=") {
                name = String(segment[..<eq])
                value = String(segment[segment.index(after: eq)...])
            } else {
                name = String(segment)
                value = nil
            }
        }
    }

    private static func items(_ query: String) -> [QueryItem] {
        query.split(separator: "&", omittingEmptySubsequences: false).map { QueryItem($0) }
    }

    private static func join(_ items: [QueryItem]) -> String {
        items.map(\.text).joined(separator: "&")
    }

    static func redact(_ raw: String) -> String {
        guard var parts = Parts(raw) else { return raw }
        if let userinfo = parts.userinfo, !userinfo.isEmpty {
            parts.userinfo = CoreConfigRedaction.urlPlaceholder
        }
        if let query = parts.query {
            parts.query = join(items(query).map { item in
                var out = item
                if let value = item.value, !value.isEmpty,
                   CoreConfigRedaction.isSecretName(item.name) {
                    out.value = CoreConfigRedaction.urlPlaceholder
                }
                return out
            })
        }
        return parts.string
    }

    /// 把 `raw` 里的 URL 占位符还原为 `original` 里对应位置的值；缺少对应原值返回 nil。
    /// 同名查询参数按出现次序一一对应。
    static func restore(_ raw: String, from original: String?) -> String? {
        guard raw.contains(CoreConfigRedaction.urlPlaceholder) else { return raw }
        guard var parts = Parts(raw), let original, let source = Parts(original) else { return nil }
        if parts.userinfo == CoreConfigRedaction.urlPlaceholder {
            guard let userinfo = source.userinfo else { return nil }
            parts.userinfo = userinfo
        }
        if let query = parts.query {
            let originalItems = source.query.map(items) ?? []
            var seen: [String: Int] = [:]
            var failed = false
            let restored = items(query).map { item -> QueryItem in
                let occurrence = seen[item.name, default: 0]
                seen[item.name] = occurrence + 1
                guard item.value == CoreConfigRedaction.urlPlaceholder else { return item }
                let candidates = originalItems.filter { $0.name == item.name && $0.value != nil }
                guard occurrence < candidates.count else {
                    failed = true
                    return item
                }
                var out = item
                out.value = candidates[occurrence].value
                return out
            }
            if failed { return nil }
            parts.query = join(restored)
        }
        let result = parts.string
        return result.contains(CoreConfigRedaction.urlPlaceholder) ? nil : result
    }
}
