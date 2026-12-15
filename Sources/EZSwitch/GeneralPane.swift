import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class GeneralDraft: ObservableObject {
    @Published var port = ""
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
        请帮我配置 \(harness.displayName) 供应商：

        - 端点：\(endpoint)
        - 密钥：任意占位符（例如 ez-switch-local）
        - 模型：\(models)

        \(instruction)
        请修改 \(harness.displayName) 的配置文件，先备份并保留其他设置，完成后说明如何重启和切换模型。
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

    private var validPort: Int? {
        guard let port = Int(draft.port), (1...65535).contains(port) else { return nil }
        return port
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (\(build))"
    }

    private var promptText: String {
        HarnessPrompt.make(
            harness: draft.harness,
            endpoint: store.connectionURL + draft.harness.endpointPath,
            modelIDs: compatibleFakes.map(\.fakeModelID)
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
        Form {
            Section("本地服务") {
                ServiceSummary(store: store, embeddedInForm: true)
                if let error = store.serverError {
                    Text(error).font(.callout).foregroundStyle(AppDesign.danger).textSelection(.enabled)
                }
                HStack {
                    TextField("监听端口", text: $draft.port)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit { savePort() }
                    Button("保存端口") { savePort() }
                        .disabled(validPort == nil || validPort == store.config.port)
                }
                if validPort == nil {
                    Text("请输入 1–65535 之间的整数端口。").font(.caption).foregroundStyle(AppDesign.danger)
                }
                if let running = store.runningPort, running != store.config.port {
                    Label("当前使用 \(String(running))；已保存的端口 \(String(store.config.port)) 将在重启后生效。", systemImage: "arrow.clockwise")
                        .font(.caption).foregroundStyle(AppDesign.warning)
                } else {
                    Text("修改端口后需要重启应用。路由切换即时生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("接入工具") {
                Picker("工具", selection: $draft.harness) {
                    ForEach(HarnessTarget.allCases) { harness in
                        Text(harness.displayName).tag(harness)
                    }
                }
                if compatibleFakes.isEmpty {
                    Text(store.config.fakes.isEmpty ? "请先在“供应商与路由”页添加本机模型 ID。" : "请先绑定支持所选工具协议的上游，并检查凭据。")
                        .foregroundStyle(AppDesign.warning)
                } else {
                    Text(promptText)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(AppDesign.Space.card)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                    HStack {
                        Text("将提示词交给 \(draft.harness.displayName) 完成接入。")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { copyText(promptText) } label: {
                            Label("复制提示词", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            Section("启动") {
                Toggle("登录时启动", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { setLoginItemEnabled($0) }
                ))
                if let error = loginItem.errorMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(error)
                            .textSelection(.enabled)
                    }
                    .font(.caption)
                    .foregroundStyle(AppDesign.danger)

                    HStack {
                        if let retryEnabled = loginItem.retryEnabled {
                            Button("重试") { setLoginItemEnabled(retryEnabled) }
                        }
                        Button("打开登录项设置") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                    .controlSize(.small)
                }
            }
            Section("应用") {
                HStack {
                    Text("版本")
                    Spacer()
                    Text(appVersion).foregroundStyle(.secondary)
                }
                Toggle("自动检查更新", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.setAutomaticallyChecksForUpdates($0) }
                ))
                updateContent
            }
            Section("通知") {
                Toggle("自动切换通知", isOn: Binding(
                    get: { notifications.isEnabled },
                    set: { notifications.setEnabled($0) }
                ))
                Text(notificationStatusText)
                    .font(.caption).foregroundStyle(.secondary)
                if notifications.authorization == .denied {
                    Button("打开通知设置") { openNotificationSettings() }
                }
                if let error = notifications.deliveryError {
                    Text(error).font(.caption).foregroundStyle(AppDesign.danger).textSelection(.enabled)
                }
            }
            Section("配置文件") {
                Text(store.configURL.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([store.configURL]) }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .top, spacing: 0) {
            AppPageHeader(title: "通用", subtitle: "本地服务、接入工具与启动设置")
                .padding(.horizontal, AppDesign.Space.page)
                .padding(.top, AppDesign.Space.page)
                .padding(.bottom, AppDesign.Space.section)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppDesign.canvas)
        }
        .background(AppDesign.canvas)
        .onAppear {
            draft.port = String(store.config.port)
            refreshLoginItemState()
            Task { await notifications.refreshAuthorization() }
        }
        .onChange(of: store.config.port) { port in draft.port = String(port) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginItemState()
            Task { await notifications.refreshAuthorization() }
        }
    }

    private var notificationStatusText: String {
        if !notifications.isEnabled { return "已关闭自动切换通知。" }
        switch notifications.authorization {
        case .authorized, .provisional:
            return "自动回退到下一个候选模型时通知。"
        case .denied:
            return "macOS 未允许通知，请在系统设置中开启。"
        case .notDetermined:
            return "等待系统授权结果。"
        }
    }

    private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    private func savePort() {
        guard let port = validPort, port != store.config.port else { return }
        store.setPort(port)
    }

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

    @ViewBuilder
    private var updateContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            updateStatus
            Spacer(minLength: 8)
            Button {
                Task { await updater.check() }
            } label: {
                Label("检查更新", systemImage: "arrow.clockwise")
            }
            .disabled(updateBusy)
            .help("检查是否有新版本")
        }

        if case .available(let release) = updater.state {
            availableReleaseView(release)
        }
    }

    private var updateBusy: Bool {
        switch updater.state {
        case .checking, .downloading, .verifying: return true
        default: return false
        }
    }

    @ViewBuilder
    private var updateStatus: some View {
        switch updater.state {
        case .idle:
            Text("尚未检查更新").foregroundStyle(.secondary)
        case .checking:
            busyStatus("正在检查更新…")
        case .upToDate:
            Label("当前已是最新版本", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .available(let release):
            Label("发现新版本 \(release.version)", systemImage: "arrow.down.circle")
                .font(.headline)
        case .downloading:
            busyStatus("正在下载 DMG…")
        case .verifying:
            busyStatus("正在校验 SHA-256…")
        case .ready(let fileName):
            Label("已打开 \(fileName)，请拖入 Applications 完成更新。", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label {
                Text(message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(AppDesign.danger)
            .textSelection(.enabled)
        }
    }

    private func busyStatus(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }

    private func availableReleaseView(_ release: UpdateRelease) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let body = release.body, !body.isEmpty {
                ScrollView {
                    Text(body)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
            HStack {
                Link("查看 Release", destination: release.htmlURL)
                Button {
                    Task { await updater.downloadAndOpen(release) }
                } label: {
                    Label("下载并打开 DMG", systemImage: "arrow.down.doc")
                }
                .disabled(updateBusy)
            }
        }
    }
}
