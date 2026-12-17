import SwiftUI

/// 应用模式与端口：设置卡片与等待页共用，把端口并入核心设置，避免重复端口输入。
struct CoreModeEditor: View {
    @ObservedObject var draft: CoreSettingsDraft
    var onSubmit: () -> Void = {}

    var body: some View {
        Group {
            Picker("运行模式", selection: $draft.mode) {
                ForEach(CoreMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(draft.mode.summary)
                .font(.caption).foregroundStyle(.secondary)
            TextField("核心端口", text: $draft.portText)
                .font(.system(.body, design: .monospaced))
                .onSubmit(onSubmit)
            if draft.validPort == nil {
                Text("请输入 1–65535 之间的整数端口。")
                    .font(.caption).foregroundStyle(AppDesign.danger)
            }
        }
    }
}

/// 把用户的选择落到偏好与会话上。设置卡片与等待页共用，保证两处行为一致。
@MainActor
enum CoreSettingsCommands {
    /// 写偏好 → （仅本机托管）同步 1.x 本地端口 → 通知会话。
    /// 连接已有模式不碰 `onLocalPortSaved`，因此不会写入或创建任何本地供应商配置。
    static func apply(
        mode: CoreMode,
        port: Int,
        preferences: CorePreferences,
        session: CoreSession,
        onLocalPortSaved: ((Int) -> Void)? = nil
    ) {
        guard preferences.choose(mode: mode, port: port) else { return }
        if CoreSettingsPolicy.syncsLocalConfig(mode: mode) {
            onLocalPortSaved?(port)
        }
        session.select(mode: mode, port: port)
    }
}

/// 通用设置里的“核心”卡片内容，放进 `Section("核心") { … }` 使用。
///
/// 展示连接状态、应用 / 核心双版本，整合原“监听端口”；宿主可重启 / 更新 / 停止，
/// 连接者只能重新连接；有进行中的请求时，会影响请求的操作先确认。
struct CoreSettingsCard: View {
    /// 接入工具使用、可复制的核心地址。
    let endpointURL: String
    let appVersion: String
    /// 1.x 保存的本机端口，仅在用户尚未选择模式时一次性沿用。
    let legacyPort: Int
    /// 本机托管应用端口后同步 1.x 本地服务端口（连接已有模式不会调用）。
    let onLocalPortSaved: (Int) -> Void

    @ObservedObject private var preferences = CorePreferences.shared
    @ObservedObject private var session = CoreSession.shared
    @StateObject private var draft = CoreSettingsDraft(preferences: CorePreferences.shared)
    private var pendingAction: CoreSettingsAction? {
        get { draft.pendingAction }
        nonmutating set { draft.pendingAction = newValue }
    }

    private var status: CoreStatusPresentation {
        CoreStatusPresentation.make(
            mode: preferences.mode,
            connected: session.connected,
            busy: session.busy,
            message: session.message
        )
    }

    var body: some View {
        // 生命周期修饰符只挂在单个行上，避免 Group 把它们复制到每个子视图。
        statusRow
            .onAppear {
                preferences.adoptLegacyPort(legacyPort)
                draft.load(from: preferences)
            }
            .onChange(of: preferences.mode) { mode in draft.mode = mode }
            .onChange(of: preferences.port) { port in draft.portText = String(port) }
        LabeledContent("应用版本", value: appVersion)
        LabeledContent("核心版本", value: CoreVersionText.core(session.version))
        if session.connected {
            LabeledContent("进行中的请求", value: String(session.activeCount))
        }
        CoreModeEditor(draft: draft, onSubmit: { request(.apply) })
        if draft.canApply(to: preferences) {
            applyRow
        }
        actionRow
        if preferences.mode == .local && session.connected { CorePairingView() }
    }

    // MARK: 状态

    private var statusRow: some View {
        HStack(spacing: 12) {
            statusIcon
                .frame(width: 40, height: 40)
                .background(
                    statusColor.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(status.title).font(.headline)
                Text(endpointURL)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        AppDesign.inset,
                        in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous)
                    )
                if let detail = status.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(status.tone == .offline ? AppDesign.warning : Color.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            Button { copyText(endpointURL) } label: {
                Label("复制地址", systemImage: "doc.on.doc")
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch status.tone {
        case .working:
            ProgressView().controlSize(.small)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(statusColor)
        case .offline:
            Image(systemName: "network.slash")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(statusColor)
        }
    }

    private var statusColor: Color {
        switch status.tone {
        case .connected: return AppDesign.success
        case .working: return Color.secondary
        case .offline: return AppDesign.warning
        }
    }

    // MARK: 应用 / 操作

    private var applyRow: some View {
        HStack {
            Text(preferences.hasChosenMode ? "模式或端口已修改，尚未生效。" : "尚未确认运行模式，请确认后应用。")
                .font(.caption).foregroundStyle(AppDesign.warning)
            Spacer()
            if preferences.hasChosenMode {
                Button("还原") { draft.load(from: preferences) }
            }
            Button(CoreSettingsAction.apply.title) { request(.apply) }
                .disabled(session.busy || draft.validPort == nil)
        }
    }

    private var actionRow: some View {
        HStack {
            ForEach(CoreSettingsPolicy.actions(for: preferences.mode), id: \.self) { action in
                Button(role: action == .stop ? .destructive : nil) {
                    request(action)
                } label: {
                    Label(action.title, systemImage: action.systemImage)
                }
            }
            if session.busy {
                ProgressView().controlSize(.small)
            }
            Spacer()
        }
        .disabled(session.busy)
        .confirmationDialog(
            pendingAction?.confirmationTitle ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = pendingAction {
                Button(action.title, role: .destructive) { perform(action) }
                Button("取消", role: .cancel) {}
            }
        } message: {
            if let action = pendingAction {
                Text(CoreSettingsPolicy.confirmationMessage(for: action, activeCount: session.activeCount))
            }
        }
    }

    private func request(_ action: CoreSettingsAction) {
        guard CoreSettingsPolicy.permits(action, mode: preferences.mode) else { return }
        if action == .apply, !draft.canApply(to: preferences) { return }
        if CoreSettingsPolicy.needsConfirmation(
            action,
            activeCount: session.activeCount,
            connectionChanges: draft.connectionChanges(from: preferences)
        ) {
            pendingAction = action
        } else {
            perform(action)
        }
    }

    private func perform(_ action: CoreSettingsAction) {
        switch action {
        case .apply:
            guard let port = draft.validPort else { return }
            CoreSettingsCommands.apply(
                mode: draft.mode,
                port: port,
                preferences: preferences,
                session: session,
                onLocalPortSaved: onLocalPortSaved
            )
        case .retry: session.retry()
        case .restart: session.restart()
        case .update: session.update()
        case .stop: session.stop()
        }
    }
}
