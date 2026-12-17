import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class GeneralDraft: ObservableObject {
    @Published var previewExpanded = false
    @Published var advancedExpanded = false
    @Published var copied = false
    @Published var harness: HarnessTarget = .codex
}

enum HarnessTarget: String, CaseIterable, Identifiable {
    case codex
    case claudeCode
    case opencode

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        case .opencode: return "OpenCode"
        }
    }

    var endpointPath: String {
        switch self {
        case .codex, .opencode: return "/v1"
        case .claudeCode: return ""
        }
    }

    var requiredEndpoint: EndpointKind? {
        switch self {
        case .codex: return .responses
        case .claudeCode: return .messages
        case .opencode: return nil
        }
    }
}

enum HarnessPrompt {
    static func make(harness: HarnessTarget, endpoint: String, modelIDs: [String]) -> String {
        let models = modelIDs.isEmpty ? "<model-id>" : modelIDs.joined(separator: "、")
        if harness == .opencode {
            return """
            请帮我在 OpenCode 中添加 EZ Switch 供应商，并配置以下全部本机模型 ID：\(models)。

            - OpenAI 兼容端点：\(endpoint)
            - 密钥：任意占位符（例如 ez-switch-local）

            请检查本机 OpenCode 版本与实际配置路径，保留现有供应商和设置，先备份再修改；配置完成后说明如何在 OpenCode 中切换这些模型。EZ Switch 会在本机把每个模型 ID 路由到对应上游。
            """
        }
        let preferred = modelIDs.contains("main") ? "main" : (modelIDs.first ?? "<model-id>")
        let instruction = harness == .codex
            ? "使用 OpenAI Responses 协议，设置 base_url 和 wire_api = \"responses\"，默认模型为 \(preferred)。"
            : "使用 Anthropic Messages 协议，设置 ANTHROPIC_BASE_URL、ANTHROPIC_AUTH_TOKEN 和 ANTHROPIC_MODEL，默认模型为 \(preferred)。"
        return """
        请提供 \(harness.displayName) 的配置示例和手动接入步骤。不要创建或修改文件。

        - 端点：\(endpoint)
        - 密钥：任意占位符（例如 ez-switch-local）
        - 模型：\(models)

        \(instruction)
        请说明如何应用配置和切换模型。
        """
    }
}

struct LoginItemToggleFeedback: Equatable {
    let message: String
    let retryEnabled: Bool?
}

struct LoginItemToggleResult: Equatable {
    let isEnabled: Bool
    let feedback: LoginItemToggleFeedback?
}

enum LoginItemToggleAction: Equatable {
    case register
    case unregister
    case none
}

enum LoginItemToggleEvaluator {
    static func action(requestedEnabled: Bool, status: SMAppService.Status) -> LoginItemToggleAction {
        if requestedEnabled {
            return status == .enabled || status == .requiresApproval ? .none : .register
        }
        return status == .enabled || status == .requiresApproval ? .unregister : .none
    }

    static func evaluate(
        requestedEnabled: Bool,
        before: SMAppService.Status,
        after: SMAppService.Status,
        error: Error?
    ) -> LoginItemToggleResult {
        let isEnabled = after == .enabled

        if requestedEnabled, after == .requiresApproval {
            return LoginItemToggleResult(
                isEnabled: isEnabled,
                feedback: LoginItemToggleFeedback(
                    message: "登录项已登记，但需要系统批准。请在“系统设置 > 通用 > 登录项”中允许 EZ Switch。",
                    retryEnabled: nil
                )
            )
        }

        let disableWhileApprovalPending = !requestedEnabled && after == .requiresApproval
        if isEnabled == requestedEnabled, !disableWhileApprovalPending {
            return LoginItemToggleResult(isEnabled: isEnabled, feedback: nil)
        }

        let action = requestedEnabled ? "开启" : "关闭"
        let stateNote = before == after ? "系统状态未改变" : "系统状态未按预期更新"
        let retryEnabled = requestedEnabled

        if let error {
            return LoginItemToggleResult(
                isEnabled: isEnabled,
                feedback: LoginItemToggleFeedback(
                    message: "无法\(action)登录项：\(error.localizedDescription)（\(stateNote)）。请打开“系统设置 > 通用 > 登录项”检查设置，然后重试。",
                    retryEnabled: retryEnabled
                )
            )
        }

        if after == .notFound {
            return LoginItemToggleResult(
                isEnabled: isEnabled,
                feedback: LoginItemToggleFeedback(
                    message: "系统未找到 EZ Switch 的登录项（\(stateNote)）。请先将 EZ Switch 放入“应用程序”文件夹，再打开登录项设置重试。",
                    retryEnabled: retryEnabled
                )
            )
        }

        return LoginItemToggleResult(
            isEnabled: isEnabled,
            feedback: LoginItemToggleFeedback(
                message: "\(action)登录项未生效，\(stateNote)。请打开“系统设置 > 通用 > 登录项”检查设置，然后重试。",
                retryEnabled: retryEnabled
            )
        )
    }
}

@MainActor
final class LoginItemDraft: ObservableObject {
    @Published var isEnabled = false
    @Published var errorMessage: String?
    @Published var retryEnabled: Bool?
}

struct GeneralPane: View {
    @ObservedObject var store: ConfigStore
    @StateObject private var draft = GeneralDraft()
    @StateObject private var loginItem = LoginItemDraft()
    @ObservedObject private var updater = UpdateChecker.shared
    @ObservedObject private var notifications = AutoFallbackNotificationService.shared
    @ObservedObject private var core = CorePreferences.shared

    private var appVersion: String { CoreVersionText.app() }

    private var endpointURL: String { "http://127.0.0.1:\(core.port)" }

    private var promptModelIDs: [String] {
        core.mode == .connect ? [] : compatibleFakes.map(\.fakeModelID)
    }

    private var promptText: String {
        HarnessPrompt.make(
            harness: draft.harness,
            endpoint: endpointURL + draft.harness.endpointPath,
            modelIDs: promptModelIDs
        )
    }

    private var compatibleFakes: [FakeModel] {
        guard let kind = draft.harness.requiredEndpoint else { return store.config.fakes }
        return store.config.fakes.filter { fake in
            guard let remote = store.routeRemote(fake) else { return false }
            return store.config.supports(kind, remote: remote) && !remote.needsCredentials
        }
    }

    var body: some View {
        PanePage(title: "通用") {
            corePanel
            harnessPanel
            appPanel
            if core.mode == .local { configPanel }
        }
        .onAppear {
            refreshLoginItemState()
            Task { await notifications.refreshAuthorization() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginItemState()
            Task { await notifications.refreshAuthorization() }
        }
    }

    // MARK: 核心

    private var corePanel: some View {
        PaneGroup("核心", footer: CoreSettingsCard.accessNote) {
            CoreSettingsCard(
                endpointURL: endpointURL,
                appVersion: appVersion,
                legacyPort: store.config.port
            )
            if core.mode == .local, let error = store.serverError {
                PaneDivider()
                PaneNote(text: error, tone: .danger)
                    .panePadding()
            }
        }
    }

    // MARK: 接入工具

    private var harnessPanel: some View {
        PaneGroup("接入工具") {
            PaneRow("工具", symbol: "wrench.and.screwdriver") {
                Picker("工具", selection: $draft.harness) {
                    ForEach(HarnessTarget.allCases) { harness in
                        Text(harness.displayName).tag(harness)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            PaneDivider()
            if core.mode == .local && compatibleFakes.isEmpty {
                PaneNote(
                    text: store.config.fakes.isEmpty
                        ? "请先添加路由。"
                        : "暂无可用路由，请检查接口协议和凭据。",
                    tone: .warning
                )
                .panePadding()
            } else {
                promptBlock
            }
        }
    }

    private var promptBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("接口地址") {
                Text(endpointURL + draft.harness.endpointPath).textSelection(.enabled)
            }
            LabeledContent("路由 ID") {
                if core.mode == .connect {
                    Text("将 <model-id> 替换为已有的路由 ID")
                } else {
                    let ids = promptModelIDs.joined(separator: "、")
                    Text(ids).lineLimit(2).help(ids).textSelection(.enabled)
                }
            }
            HStack {
                Button { draft.previewExpanded.toggle() } label: {
                    Label(draft.previewExpanded ? "收起提示词" : "预览提示词",
                          systemImage: draft.previewExpanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain).foregroundStyle(AppDesign.brand)
                Spacer()
                Button {
                    copyText(promptText)
                    draft.copied = true
                } label: {
                    Label(draft.copied ? "已复制" : "复制提示词", systemImage: draft.copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 84)
                }
                .buttonStyle(.borderedProminent)
                .onChange(of: promptText) { _ in draft.copied = false }
                .task(id: draft.copied) {
                    guard draft.copied else { return }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    draft.copied = false
                }
            }
            if draft.previewExpanded {
                Text(promptText).font(.system(.callout, design: .monospaced)).lineSpacing(2)
                    .textSelection(.enabled).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanePalette.well, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
            }
        }.panePadding(vertical: 14)
    }

    // MARK: 启动

    private var startupPanel: some View {
        VStack(spacing: 0) {
            PaneRow("登录时启动", symbol: "power") {
                Toggle("登录时启动", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { setLoginItemEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            if let error = loginItem.errorMessage {
                PaneDivider()
                VStack(alignment: .leading, spacing: 10) {
                    PaneNote(text: error, tone: .danger)
                    HStack(spacing: 8) {
                        if let retryEnabled = loginItem.retryEnabled {
                            Button("重试") { setLoginItemEnabled(retryEnabled) }
                        }
                        Button("打开登录项设置") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                    .controlSize(.small)
                }
                .panePadding()
            }
        }
    }

    // MARK: 应用与更新

    private var appPanel: some View {
        PaneGroup("应用") {
            startupPanel
            PaneDivider()
            notificationPanel
            PaneDivider()
            PaneRow("自动检查更新", symbol: "arrow.triangle.2.circlepath") {
                Toggle("自动检查更新", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.setAutomaticallyChecksForUpdates($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            PaneDivider()
            updateRow
            if case .available(let release) = updater.state {
                PaneDivider()
                availableReleaseView(release)
            }
        }
    }

    // MARK: 通知

    private var notificationPanel: some View {
        VStack(spacing: 0) {
            PaneRow(
                "自动切换通知",
                detail: notificationStatusText,
                detailColor: notificationStatusIsWarning ? AppDesign.warning : Color.secondary,
                symbol: "bell"
            ) {
                Toggle("自动切换通知", isOn: Binding(
                    get: { notifications.isEnabled },
                    set: { notifications.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            if notifications.authorization == .denied {
                PaneDivider()
                PaneRow("系统通知权限") {
                    Button("打开通知设置") { openNotificationSettings() }
                }
            }
            if let error = notifications.deliveryError {
                PaneDivider()
                PaneNote(text: error, tone: .danger)
                    .panePadding()
            }
        }
    }

    private var notificationStatusText: String? {
        if !notifications.isEnabled { return nil }
        switch notifications.authorization {
        case .authorized, .provisional:
            return "自动回退到下一个候选模型时通知。"
        case .denied:
            return "macOS 未允许通知，请在系统设置中开启。"
        case .notDetermined:
            return "等待系统授权结果。"
        }
    }

    private var notificationStatusIsWarning: Bool {
        notifications.isEnabled && notifications.authorization == .denied
    }

    private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: 配置文件

    private var configPanel: some View {
        PaneGroup("高级") {
            DisclosureGroup("配置文件", isExpanded: $draft.advancedExpanded) {
                HStack(alignment: .center, spacing: 12) {
                    Text(store.configURL.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            PanePalette.well,
                            in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous)
                        )
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([store.configURL])
                    } label: {
                        Label("在 Finder 中显示", systemImage: "folder")
                    }
                }
                .padding(.top, 8)
            }.panePadding()
        }
    }

    // MARK: 登录项

    private func setLoginItemEnabled(_ enabled: Bool) {
        let before = SMAppService.mainApp.status

        var operationError: Error?
        do {
            switch LoginItemToggleEvaluator.action(requestedEnabled: enabled, status: before) {
            case .register:
                try SMAppService.mainApp.register()
            case .unregister:
                try SMAppService.mainApp.unregister()
            case .none:
                break
            }
        } catch {
            operationError = error
        }

        let after = SMAppService.mainApp.status
        let result = LoginItemToggleEvaluator.evaluate(
            requestedEnabled: enabled,
            before: before,
            after: after,
            error: operationError
        )
        apply(result)
        Log.shared.log("login item: requested=\(enabled), before=\(before), after=\(after), error=\(String(describing: operationError))")
    }

    private func refreshLoginItemState() {
        let status = SMAppService.mainApp.status
        loginItem.isEnabled = status == .enabled

        if status == .requiresApproval {
            apply(LoginItemToggleEvaluator.evaluate(
                requestedEnabled: true,
                before: status,
                after: status,
                error: nil
            ))
        } else if status == .enabled, loginItem.retryEnabled == true {
            clearLoginItemError()
        } else if status == .notRegistered, loginItem.retryEnabled == false {
            clearLoginItemError()
        }
    }

    private func apply(_ result: LoginItemToggleResult) {
        loginItem.isEnabled = result.isEnabled
        loginItem.errorMessage = result.feedback?.message
        loginItem.retryEnabled = result.feedback?.retryEnabled
    }

    private func clearLoginItemError() {
        loginItem.errorMessage = nil
        loginItem.retryEnabled = nil
    }

    // MARK: 更新状态

    /// 更新行的展示数据：图标、标题、弱化说明与语义色，让每个状态一眼可辨。
    private struct UpdateLine {
        enum Icon {
            case busy
            case symbol(String, Color)
        }

        let icon: Icon
        let title: String
        let detail: String?
        let titleColor: Color
        var emphasized = false
    }

    private var updateLine: UpdateLine {
        let current = "当前版本 \(appVersion)"
        switch updater.state {
        case .idle:
            return UpdateLine(icon: .symbol("circle.dashed", Color.secondary),
                              title: "尚未检查更新", detail: current, titleColor: Color.primary)
        case .checking:
            return UpdateLine(icon: .busy, title: "正在检查更新…", detail: current, titleColor: Color.primary)
        case .upToDate:
            return UpdateLine(icon: .symbol("checkmark.circle.fill", AppDesign.success),
                              title: "当前已是最新版本", detail: current, titleColor: Color.primary)
        case .available(let release):
            return UpdateLine(icon: .symbol("arrow.down.circle.fill", PanePalette.cobalt),
                              title: "发现新版本 \(release.version)", detail: current,
                              titleColor: PanePalette.cobalt, emphasized: true)
        case .downloading:
            return UpdateLine(icon: .busy, title: "正在下载 DMG…", detail: nil, titleColor: Color.primary)
        case .verifying:
            return UpdateLine(icon: .busy, title: "正在校验 SHA-256…", detail: nil, titleColor: Color.primary)
        case .ready(let fileName):
            return UpdateLine(icon: .symbol("checkmark.circle.fill", AppDesign.success),
                              title: "已打开 \(fileName)，请拖入 Applications 完成更新。",
                              detail: nil, titleColor: Color.primary)
        case .failed(let message):
            return UpdateLine(icon: .symbol("exclamationmark.triangle.fill", AppDesign.danger),
                              title: message, detail: nil, titleColor: AppDesign.danger)
        }
    }

    private var updateBusy: Bool {
        switch updater.state {
        case .checking, .downloading, .verifying: return true
        default: return false
        }
    }

    private var updateRow: some View {
        let line = updateLine
        return HStack(alignment: .center, spacing: PaneMetrics.symbolSpacing) {
            Group {
                switch line.icon {
                case .busy:
                    ProgressView().controlSize(.small)
                case .symbol(let name, let color):
                    Image(systemName: name)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(color)
                }
            }
            .frame(width: PaneMetrics.symbolWidth)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.title)
                    .fontWeight(line.emphasized ? .semibold : .regular)
                    .foregroundStyle(line.titleColor)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = line.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 12)
            Button {
                Task { await updater.check() }
            } label: {
                Label("检查更新", systemImage: "arrow.clockwise")
            }
            .disabled(updateBusy)
            .help("检查是否有新版本")
        }
        .padding(.horizontal, PaneMetrics.rowInset)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: PaneMetrics.rowMinHeight, alignment: .leading)
    }

    private func availableReleaseView(_ release: UpdateRelease) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let body = release.body, !body.isEmpty {
                ScrollView {
                    Text(body)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxHeight: 140)
                .background(
                    PanePalette.well,
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
                )
            }
            HStack(spacing: 12) {
                Link("查看 Release", destination: release.htmlURL)
                Spacer(minLength: 8)
                Button {
                    Task { await updater.downloadAndOpen(release) }
                } label: {
                    Label("下载并打开 DMG", systemImage: "arrow.down.doc")
                }
                .buttonStyle(.borderedProminent)
                .disabled(updateBusy)
            }
        }
        .panePadding(vertical: 14)
    }
}
