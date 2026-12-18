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
/// - 地址绑定（见 `CoreCredentialBinding`）：占位符只能沿用给「原来那个地址」。远端的 apiKey / 请求头值
///   绑定到其已启用接口的 scheme://host:port 集合；URL 里的 userinfo / 敏感查询参数绑定到该 URL 的源；
///   扩展里的 secret 字段绑定到同一对象（含祖先对象）里的地址类字段（url / host / proxy / port 等）。
///   地址变了、模型被挪到另一个已有供应商，一律不还原并要求重新输入，否则前端改个 Base URL 就能让核心把
///   真实密钥发给任意主机。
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
    static func restore(_ incoming: AppConfig, from current: AppConfig,
                        templates: [UUID: UUID] = [:]) throws -> AppConfig {
        let existing = Dictionary(current.remotes.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        if !templates.isEmpty {
            // 目录替换可能把旧记录全部删除。只信任当前版本里的模板，不接受串联引用或同时编辑模板。
            let submitted = Dictionary(incoming.remotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (newID, sourceID) in templates {
                guard existing[newID] == nil, let target = submitted[newID], let source = existing[sourceID] else {
                    throw CoreConfigError.invalid("新模型或供应商模板已变更，请重新获取模型目录。")
                }
                var expected = redact(source)
                if let retained = submitted[sourceID], retained != expected {
                    throw CoreConfigError.invalid("供应商模板已被修改，请重新获取模型目录。")
                }
                expected.id = newID
                expected.model = target.model
                expected.name = "\(splitProviderModel(source.name).provider) · \(target.model)"
                guard target == expected else {
                    throw CoreConfigError.unresolvedPlaceholder("新模型须沿用原供应商和完整连接配置")
                }
            }
        }
        let currentProviders = Set(current.remotes.map { splitProviderModel($0.name).provider })
        // 既有远端被挪进另一个「已存在」的供应商（改名为新名字属于整体改名，不算）。
        func move(of remote: RemoteModel) -> CoreCredentialBinding.ProviderMove? {
            guard let original = existing[remote.id],
                  original.name.contains(" · "), remote.name.contains(" · ") else { return nil }
            let from = splitProviderModel(original.name).provider
            let to = splitProviderModel(remote.name).provider
            return from != to && currentProviders.contains(to)
                ? CoreCredentialBinding.ProviderMove(from: from, to: to) : nil
        }
        var out = incoming
        out.remotes = try incoming.remotes.map { remote in
            let original = existing[remote.id]
            var template = templates[remote.id].flatMap { existing[$0] }
            if original == nil && template == nil {
                let provider = splitProviderModel(remote.name).provider
                // 模板只能来自「仍在自己供应商里」的既有成员：被挪走的成员不能把原供应商的密钥带过来。
                let candidates = incoming.remotes
                    .filter { sibling in
                        sibling.id != remote.id && existing[sibling.id] != nil
                            && sibling.source == remote.source
                            && splitProviderModel(sibling.name).provider == provider
                            && move(of: sibling) == nil
                    }
                    .compactMap { existing[$0.id] }
                // 同供应商成员的地址可能不一致（混合配置）：优先选地址绑定相容的那条。
                template = candidates.first {
                    CoreCredentialBinding.violation(incoming: remote, source: $0, move: nil) == nil
                } ?? candidates.first
            }
            return try restore(remote, original: original, template: template,
                               move: original == nil ? nil : move(of: remote))
        }
        out.extensions = try restore(incoming.extensions, from: current.extensions)
        return out
    }

    private static func restore(_ incoming: RemoteModel, original: RemoteModel?,
                                template: RemoteModel?,
                                move: CoreCredentialBinding.ProviderMove?) throws -> RemoteModel {
        let source = original ?? template
        let label = incoming.name
        var out = incoming

        /// apiKey / 请求头沿用原值前的统一把关：有原值，且接口地址、供应商归属都没有越出原绑定。
        func authorizedSource(_ subject: String) throws -> RemoteModel {
            guard let source else { throw CoreConfigError.unresolvedPlaceholder(subject) }
            if let reason = CoreCredentialBinding.violation(incoming: incoming, source: source, move: move) {
                throw CoreConfigError.unresolvedPlaceholder("\(subject)：\(reason)")
            }
            return source
        }

        if incoming.apiKey == placeholder {
            out.apiKey = try authorizedSource("\(label) 的 API Key").apiKey
        }
        for name in incoming.extraHeaders.keys.sorted() where incoming.extraHeaders[name] == placeholder {
            let subject = "\(label) 的请求头 \(name)"
            guard let restored = try authorizedSource(subject).extraHeaders[name] else {
                throw CoreConfigError.unresolvedPlaceholder(subject)
            }
            out.extraHeaders[name] = restored
        }
        for kind in EndpointKind.allCases {
            let raw = incoming.apiEndpoints[kind].baseURL
            guard raw.contains(urlPlaceholder) else { continue }
            let subject = "\(label) 的 \(kind.displayName) Base URL"
            guard let source else { throw CoreConfigError.unresolvedPlaceholder(subject) }
            // URL 里的 userinfo / 查询参数只属于它所在的那个 URL 的源，不看其它接口。
            if let reason = CoreCredentialBinding.violation(
                incoming: raw, original: source.apiEndpoints[kind].baseURL, move: move) {
                throw CoreConfigError.unresolvedPlaceholder("\(subject)：\(reason)")
            }
            guard let restored = CoreURLSecrets.restore(raw, from: source.apiEndpoints[kind].baseURL) else {
                throw CoreConfigError.unresolvedPlaceholder(subject)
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

    /// 某个对象里（自身直接字段）发生了变化的地址类字段；其下所有 secret 占位符都不能再沿用。
    private struct AddressDrift {
        var path: String
        var fields: [String]
    }

    private static func restoreValue(_ incoming: ExtensionJSONValue, original: ExtensionJSONValue?,
                                     path: String, drift: AddressDrift? = nil) throws -> ExtensionJSONValue {
        switch incoming {
        case .string(let text):
            if text == placeholder {
                if let drift {
                    throw CoreConfigError.unresolvedPlaceholder(
                        "\(path)：\(drift.path) 的地址字段（\(drift.fields.joined(separator: "、"))）已变更，"
                        + "凭据仅绑定原地址，不会发往新地址")
                }
                // 占位符可能顶替过非字符串类型（数字 token 等），原值按原类型还原。
                guard let original, original != .null else {
                    throw CoreConfigError.unresolvedPlaceholder(path)
                }
                return original
            }
            if text.contains(CoreConfigRedaction.urlPlaceholder) {
                guard case .string(let originalText)? = original else {
                    throw CoreConfigError.unresolvedPlaceholder(path)
                }
                if let reason = CoreCredentialBinding.violation(
                    incoming: text, original: originalText, move: nil) {
                    throw CoreConfigError.unresolvedPlaceholder("\(path)：\(reason)")
                }
                guard let restored = CoreURLSecrets.restore(text, from: originalText) else {
                    throw CoreConfigError.unresolvedPlaceholder(path)
                }
                return .string(restored)
            }
            return incoming
        case .object(let fields):
            let originalFields = original?.objectValue
            let changed = CoreCredentialBinding.changedAddressFields(incoming: fields, original: originalFields)
            let scope = drift ?? (changed.isEmpty ? nil : AddressDrift(path: path, fields: changed))
            var out: [String: ExtensionJSONValue] = [:]
            for (name, field) in fields {
                out[name] = try restoreValue(field, original: originalFields?[name],
                                             path: path + "." + name, drift: scope)
            }
            return .object(out)
        case .array(let items):
            // 数组只在长度未变时按下标对应；长度变了则其中的占位符无法可靠还原。
            var originalItems: [ExtensionJSONValue]?
            if case .array(let old)? = original, old.count == items.count { originalItems = old }
            var out: [ExtensionJSONValue] = []
            for (index, item) in items.enumerated() {
                out.append(try restoreValue(item, original: originalItems?[index],
                                            path: "\(path)[\(index)]", drift: drift))
            }
            return .array(out)
        default:
            return incoming
        }
    }
}

// MARK: - 地址绑定

/// 凭据与地址的绑定规则。核心只在「地址仍是原来那个」时才把占位符还原成真实密钥：
/// - 远端：apiKey / 请求头值绑定到已启用接口的 `scheme://host:port` 集合（不含 userinfo、路径、查询，
///   同源内改路径、补默认端口、大小写不算变更）；新地址必须是原集合的子集，只减少或同源调整不受影响，
///   所以同供应商新增模型（复制供应商统一配置）照常工作。
/// - 供应商归属：既有远端被挪进另一个已存在的供应商时，原供应商的凭据不能带过去。
/// - URL 内部 secret（userinfo / 敏感查询参数）：绑定到该 URL 自己的源。
/// - 扩展 JSON：secret 字段绑定到同一对象（及其祖先对象）里的地址类字段（值含 `://`，或名字含
///   url / host / address / server / port / proxy 等词）；这些字段变了，其下占位符一律不还原。
/// 不满足时由调用方抛 `unresolvedPlaceholder`，信息里写明原因，并由其统一后缀提示重新输入。
/// 原因文本只含 `scheme://host:port` 与字段名，绝不含 userinfo / 查询参数 / 密钥。
enum CoreCredentialBinding {
    struct ProviderMove: Equatable {
        var from: String
        var to: String
    }

    /// 远端凭据会被发往的地址：已启用且填了 Base URL 的接口的源。
    static func destinations(of remote: RemoteModel) -> Set<String> {
        Set(EndpointKind.allCases.compactMap { kind -> String? in
            let setting = remote.apiEndpoints[kind]
            guard setting.enabled,
                  !setting.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return CoreURLSecrets.origin(setting.baseURL)
        })
    }

    /// 远端 apiKey / 请求头占位符能否沿用 `source` 的原值；nil = 可以，否则是可展示的原因。
    static func violation(incoming: RemoteModel, source: RemoteModel, move: ProviderMove?) -> String? {
        if let reason = moveReason(move) { return reason }
        guard incoming.source == source.source else { return "记录来源已变更，凭据不能沿用" }
        let bound = destinations(of: source)
        let target = destinations(of: incoming)
        guard !target.isSubset(of: bound) else { return nil }
        if bound.isEmpty {
            return "原凭据未绑定任何接口地址，不会发往新地址 \(describe(target))"
        }
        return "接口地址由 \(describe(bound)) 变更为 \(describe(target))，凭据仅绑定原地址，不会发往新地址"
    }

    /// URL 内部 secret 能否沿用 `original` 的原值：供应商归属不变，且源（scheme/host/port）不变。
    static func violation(incoming: String, original: String?, move: ProviderMove?) -> String? {
        if let reason = moveReason(move) { return reason }
        guard let original else { return nil }   // 没有原 URL：由 `CoreURLSecrets.restore` 判定为无法还原
        let old = CoreURLSecrets.origin(original)
        let new = CoreURLSecrets.origin(incoming)
        guard old != new else { return nil }
        return "地址由 \(display(old)) 变更为 \(display(new))，URL 中的凭据（用户信息 / 查询参数）"
            + "仅绑定原地址，不会发往新地址"
    }

    private static func moveReason(_ move: ProviderMove?) -> String? {
        guard let move else { return nil }
        return "已从供应商「\(move.from)」改到已有的供应商「\(move.to)」，凭据只属于原供应商，不能跨供应商沿用"
    }

    private static func describe(_ origins: Set<String>) -> String {
        origins.sorted().map(display).joined(separator: "、")
    }

    private static func display(_ origin: String) -> String {
        origin.hasPrefix("raw:") ? "（无法解析的地址）" : origin
    }

    // MARK: 扩展 JSON 里的地址字段

    private static let addressWords: Set<String> = [
        "url", "uri", "host", "hostname", "address", "addr", "server", "domain",
        "port", "endpoint", "proxy", "origin", "gateway", "baseurl",
    ]

    /// 名字按非字母数字与 camelCase 拆词后，是否含地址类词（`proxyUrl`、`base_url`、`serverHost` 都算；
    /// `enabledEndpoints`、`export` 不算）。
    static func isAddressName(_ name: String) -> Bool {
        var words: [String] = []
        var word = ""
        var previousLower = false
        for ch in name {
            guard ch.isLetter || ch.isNumber else {
                if !word.isEmpty { words.append(word.lowercased()) }
                word = ""
                previousLower = false
                continue
            }
            if ch.isUppercase, previousLower {
                words.append(word.lowercased())
                word = ""
            }
            word.append(ch)
            previousLower = ch.isLowercase || ch.isNumber
        }
        if !word.isEmpty { words.append(word.lowercased()) }
        return words.contains(where: addressWords.contains)
    }

    /// 地址类字段的可比较文本：含 `://` 的字符串取其源，地址名字下的字符串 / 数字取规范化原文，
    /// 数组逐项取；其它（含嵌套对象，由递归自行处理）返回 nil。
    private static func addressText(_ value: ExtensionJSONValue?, named: Bool) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let text):
            if text.contains("://") { return "url:" + CoreURLSecrets.origin(text) }
            return named ? "text:" + text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : nil
        case .int(let number): return named ? "num:\(number)" : nil
        case .uint(let number): return named ? "num:\(number)" : nil
        case .decimal(let number): return named ? "num:\(number)" : nil
        case .number(let number): return named ? "num:\(number)" : nil
        case .array(let items):
            let parts = items.map { addressText($0, named: named) }
            guard parts.contains(where: { $0 != nil }) else { return nil }
            return "[" + parts.map { $0 ?? "-" }.joined(separator: "|") + "]"
        case .null, .bool, .object:
            return nil
        }
    }

    /// 对象自身（不含嵌套对象）里相对 `original` 发生了变化的地址类字段名。原对象不存在时返回空：
    /// 新对象里的占位符本来就无从还原。值恰为占位符的字段（地址本身被脱敏）视为未改。
    static func changedAddressFields(incoming: [String: ExtensionJSONValue],
                                     original: [String: ExtensionJSONValue]?) -> [String] {
        guard let original else { return [] }
        var changed: [String] = []
        for name in Set(incoming.keys).union(original.keys).sorted() {
            if incoming[name] == .string(CoreConfigRedaction.placeholder) { continue }
            let named = isAddressName(name)
            if addressText(incoming[name], named: named) != addressText(original[name], named: named) {
                changed.append(name)
            }
        }
        return changed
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

    /// 凭据绑定用的「源」：`scheme://host[:port]`，scheme / host 小写、省略 http(s) 默认端口，
    /// 不含 userinfo、路径、查询、片段（同源内的路径调整不算换了接收方）。
    /// 无法可靠解析的地址（反斜杠 / 空白 / 控制字符、多个 `@`、非 ASCII 主机、坏端口……）返回
    /// `raw:` + 原文：只在逐字相同时才相等，宁可多要求重新输入，也不把不同主机判成同一个。
    /// 返回值可能含 userinfo（仅 `raw:` 形式），只用于比较，不要展示。
    static func origin(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let opaque = "raw:" + text
        guard !text.unicodeScalars.contains(where: { $0 == "\\" || $0.value < 0x21 || $0.value == 0x7F }),
              let parts = Parts(text), !(parts.userinfo?.contains("@") ?? false) else { return opaque }
        let scheme = parts.head.dropLast(3).lowercased()
        guard !scheme.isEmpty,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { return opaque }

        var host = parts.host
        var port: String?
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return opaque }
            let rest = host[host.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return opaque }
                port = String(rest.dropFirst())
            }
            host = String(host[...close])
        } else if let colon = host.lastIndex(of: ":") {
            port = String(host[host.index(after: colon)...])
            host = String(host[..<colon])
            if host.contains(":") { return opaque }
        }
        guard !host.isEmpty, host.allSatisfy(\.isASCII) else { return opaque }
        if let digits = port {
            if digits.isEmpty {
                port = nil
            } else {
                guard digits.allSatisfy({ ("0"..."9").contains($0) }), let number = Int(digits),
                      number <= 65535 else { return opaque }
                port = String(number)
            }
        }
        if (scheme == "https" && port == "443") || (scheme == "http" && port == "80") { port = nil }
        return scheme + "://" + host.lowercased() + (port.map { ":" + $0 } ?? "")
    }

    /// 把 `raw` 里的 URL 占位符还原为 `original` 里对应位置的值；缺少对应原值、或源（scheme/host/port）
    /// 与原值不同（会把 userinfo / 查询参数里的凭据发往新主机）返回 nil。
    /// 同名查询参数按出现次序一一对应。
    static func restore(_ raw: String, from original: String?) -> String? {
        guard raw.contains(CoreConfigRedaction.urlPlaceholder) else { return raw }
        guard var parts = Parts(raw), let original, let source = Parts(original),
              origin(raw) == origin(original) else { return nil }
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
