import SwiftUI

// 供应商表单里的“主页”字段：输入框 + 即时校验 + 浏览器打开按钮，以及保存语义。
// 供「新增供应商」(`RemoteEditSheet`) 与「编辑供应商」(`ProviderEditSheet`) 共用。
// 网址的规范化与合法性只认 `ProviderHomepage.normalized`，这里不重复实现；
// 不使用 `@State`（见 ProviderPresetPicker 的说明），字段本身无状态，文本由调用方草稿持有。

// MARK: - 输入判定与保存语义

/// 主页输入框当前内容的判定（纯值，便于独立测试）。
enum ProviderHomepageInput: Equatable {
    /// 空白：未填写，或用户已清空。
    case empty
    /// 合法；关联值是规范化后的网址（自动补 https 等）。
    case valid(String)
    /// 非空但不是可用的网址。
    case invalid

    init(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .empty
        } else if let normalized = ProviderHomepage.normalized(trimmed), !normalized.isEmpty {
            self = .valid(normalized)
        } else {
            self = .invalid
        }
    }

    var isInvalid: Bool { self == .invalid }

    static let invalidMessage = "主页网址无效，请填写 http(s) 网址，例如 https://example.com"

    /// 阻止保存的错误；仅非法输入有。
    var errorMessage: String? { isInvalid ? Self.invalidMessage : nil }

    /// 可在浏览器中打开的地址：仅合法且为 http(s) 时有值，否则打开按钮置灰。
    var url: URL? {
        guard case .valid(let value) = self,
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// 输入框下的非错误说明：补全后的实际保存值，或清空将移除已有主页。
    /// `original` 是打开表单时已保存的主页（新增为空串）。
    func note(raw: String, original: String = "") -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != saved else { return nil }
        switch self {
        case .invalid:
            return nil
        case .empty:
            return saved.isEmpty ? nil : "保存后将移除该供应商的主页。"
        case .valid(let normalized):
            return normalized == trimmed ? nil : "将保存为 \(normalized)"
        }
    }

    /// 传给 `updateProvider(homepage:)` 的值：nil = 保留现有，空串 = 清空，其余为规范网址。
    /// 与打开表单时相同（含仅空白差异）一律 nil，避免无意改写；非法输入也是 nil（保存已被校验拦截）。
    /// 新增供应商的 `original` 为空串：留空即不写主页，非空则写入规范网址。
    static func submission(raw: String, original: String = "") -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != original.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        switch ProviderHomepageInput(trimmed) {
        case .empty: return ""
        case .valid(let normalized): return normalized
        case .invalid: return nil
        }
    }
}

// MARK: - 视图

/// 表单行：`主页` 标签 + 输入框 + （非法时的警示图标）+ 打开按钮。
/// 与同分区的“名称”“API Key”行同一版式；校验与说明文案由所在分区的 footer / sheet 消息呈现。
struct ProviderHomepageField: View {
    @Binding var text: String
    @Environment(\.openURL) private var openURL

    private var input: ProviderHomepageInput { ProviderHomepageInput(text) }

    private var openHelp: String {
        guard let url = input.url else { return "填写有效网址后可在浏览器中打开" }
        return "在浏览器中打开 \(url.absoluteString)"
    }

    var body: some View {
        LabeledContent("主页") {
            HStack(spacing: 6) {
                TextField("主页", text: $text, prompt: Text("可选，例如 https://example.com"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.leading)
                if input.isInvalid {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppDesign.danger)
                        .help(ProviderHomepageInput.invalidMessage)
                        .accessibilityLabel("主页网址无效")
                }
                Button {
                    if let url = input.url { openURL(url) }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .disabled(input.url == nil)
                .help(openHelp)
                .accessibilityLabel("在浏览器中打开主页")
            }
        }
    }
}

/// 主页字段所在分区 footer 里的一行说明（无说明时不占位）。
struct ProviderHomepageNote: View {
    let raw: String
    var original: String = ""

    var body: some View {
        if let text = ProviderHomepageInput(raw).note(raw: raw, original: original) {
            ProviderFormNote(text)
        }
    }
}

// MARK: - 新增供应商的落盘

@MainActor
enum ProviderHomepageCommit {
    /// 新增供应商并保留主页。`addProvider` 不接收主页，因此在新增成功后用
    /// `updateProvider(homepage:)` 一次性写入该供应商下全部模型（含零模型的空壳、单个与多个模型）。
    /// 返回值只反映新增是否失败：此时供应商已存在，补写主页失败（实际只会因核心离线竞态）
    /// 仅记日志，不再阻塞表单，否则重试会撞上“供应商名称已存在”；主页可在编辑供应商里补填。
    @discardableResult
    static func addProvider(store: ConfigStore, name: String, modelIDs: [String], apiKey: String,
                            extraHeaders: [String: String], apiEndpoints: APIEndpointSettings,
                            homepage rawHomepage: String) -> String? {
        if let error = store.addProvider(name: name, modelIDs: modelIDs, apiKey: apiKey,
                                         extraHeaders: extraHeaders, apiEndpoints: apiEndpoints) {
            return error
        }
        guard let homepage = ProviderHomepageInput.submission(raw: rawHomepage) else { return nil }
        let provider = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = store.updateProvider(provider, name: provider, apiEndpoints: nil, apiKey: nil,
                                            extraHeaders: nil, homepage: homepage) {
            Log.shared.log("provider: \(provider) 已新增，但主页未能保存 — \(error)")
        }
        return nil
    }
}
