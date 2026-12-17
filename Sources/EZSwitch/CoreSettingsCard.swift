import SwiftUI

/// 核心状态图标：语义色 10% 底座 + 同色符号；进行中显示原生进度圈。
/// 设置卡片与离线等待页共用，状态只靠图标形状与语义色表达：
/// 绿色 = 运行中 / 已连接，中性灰 = 正常未运行 / 未连接，红色三角 = 异常。
struct CoreStatusGlyph: View {
    let tone: CoreStatusPresentation.Tone
    var size: CGFloat = 40

    private var color: Color {
        switch tone {
        case .connected: return AppDesign.success
        case .working, .offline: return Color.secondary
        case .failed: return AppDesign.danger
        }
    }

    var body: some View {
        ZStack {
            switch tone {
            case .working:
                ProgressView().controlSize(size >= 52 ? .regular : .small)
            case .connected:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(color)
            case .offline:
                Image(systemName: "network.slash")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(color)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .background(
            color.opacity(0.10),
            in: RoundedRectangle(cornerRadius: size >= 52 ? AppDesign.Radius.card : AppDesign.Radius.inset,
                                 style: .continuous)
        )
        .accessibilityHidden(true)
    }
}

/// 模式与端口编辑：设置卡片与等待页共用，放进 `PaneGroup` 使用。
struct CoreModeEditor: View {
    @ObservedObject var draft: CoreSettingsDraft
    var onSubmit: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneRow("运行模式", symbol: "slider.horizontal.3") {
                Picker("运行模式", selection: $draft.mode) {
                    ForEach(CoreMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Text(draft.mode.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, PaneMetrics.rowInset + PaneMetrics.symbolIndent)
                .padding(.trailing, PaneMetrics.rowInset)
                .padding(.bottom, 12)
            PaneDivider()
            PaneRow("核心端口", symbol: "network") {
                TextField("核心端口", text: $draft.portText,
                          prompt: Text(verbatim: String(CorePort.defaultValue)))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 96)
                    .onSubmit(onSubmit)
            }
            if draft.validPort == nil {
                Text("端口范围为 1–65535。")
                    .font(.caption)
                    .foregroundStyle(AppDesign.danger)
                    .padding(.leading, PaneMetrics.rowInset + PaneMetrics.symbolIndent)
                    .padding(.trailing, PaneMetrics.rowInset)
                    .padding(.bottom, 10)
            }
        }
    }
}

@MainActor
enum CoreSettingsCommands {
    /// 先让会话完成切换（必要时有序停掉旧的托管核心），成功后才写偏好。
    /// 失败时模式、端口与偏好都保持原样。不写任何 store 配置。
    @discardableResult
    static func apply(
        mode: CoreMode,
        port: Int,
        preferences: CorePreferences,
        session: CoreSession
    ) async -> Bool {
        guard CorePort.isValid(port), await session.switchTarget(mode: mode, port: port) else { return false }
        return preferences.choose(mode: mode, port: port)
    }
}

/// 通用设置里的“核心”卡片内容，放进 `PaneGroup("核心") { … }` 使用。
struct CoreSettingsCard: View {
    /// 卡片下方的脚注，由放置分组的页面传给 `PaneGroup(footer:)`。
    static let accessSummary = "本机账户和程序可管理配置与用量。"
    static let accessNote = accessSummary + "仅托管账户可停止或重启核心。"

    /// 接入工具使用、可复制的核心地址。
    let endpointURL: String
    /// 1.x 保存的本机端口，仅在用户尚未选择模式时一次性沿用。
    let legacyPort: Int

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
            message: session.message,
            failed: CoreStatusPresentation.failed(in: session.state)
        )
    }

    var body: some View {
        // 生命周期修饰符只挂在这一个容器上，不会被复制到各行。
        VStack(alignment: .leading, spacing: 0) {
            statusRow
            PaneDivider()
            versionRow
            if draft.editingConnection {
                PaneDivider()
                CoreModeEditor(draft: draft, onSubmit: { request(.apply) })
            }
            if draft.validPort == nil || draft.canApply(to: preferences) {
                applyRow
            }
            PaneDivider()
            actionRow
        }
        .onAppear {
            preferences.adoptLegacyPort(legacyPort)
            draft.load(from: preferences)
        }
        .onChange(of: preferences.mode) { mode in draft.mode = mode }
        .onChange(of: preferences.port) { port in draft.portText = String(port) }
    }

    // MARK: 状态

    private var statusRow: some View {
        HStack(spacing: 14) {
            CoreStatusGlyph(tone: status.tone, size: 40)
            VStack(alignment: .leading, spacing: 5) {
                Text(status.title).font(.headline)
                Text(endpointURL)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        PanePalette.well,
                        in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous)
                    )
                if let detail = status.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(status.tone == .failed ? AppDesign.danger : Color.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Button {
                draft.editingConnection.toggle()
            } label: {
                Label(preferences.mode.displayName, systemImage: draft.editingConnection ? "chevron.down" : "chevron.right")
            }
            .disabled(draft.validPort == nil || draft.canApply(to: preferences))
            .buttonStyle(.borderless).help("运行模式与端口")
            Button { copyText(endpointURL) } label: {
                Label("复制地址", systemImage: "doc.on.doc")
            }
            .help("复制地址")
        }
        .panePadding(vertical: 14)
    }

    /// 核心版本与（连接后的）进行中请求并排，数值等宽、未知值变灰。
    /// 应用版本只在“应用”分组的更新区显示一次，这里不再重复。
    private var versionRow: some View {
        HStack(spacing: 0) {
            PaneValueCell(title: "核心版本", value: CoreVersionText.core(session.version))
            if session.connected {
                Divider().frame(height: 28)
                PaneValueCell(title: "进行中请求", value: String(session.activeCount))
            }
        }
        .padding(.vertical, 12)
    }

    // MARK: 应用 / 操作

    private var applyRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(AppDesign.warning)
                .accessibilityHidden(true)
            Text(preferences.hasChosenMode ? "更改尚未应用。" : "请选择运行模式。")
                .font(.caption)
                .foregroundStyle(AppDesign.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if preferences.hasChosenMode {
                Button("还原") { draft.load(from: preferences) }
            }
            Button(CoreSettingsAction.apply.title) { request(.apply) }
                .buttonStyle(.borderedProminent)
                .disabled(session.busy || draft.validPort == nil)
        }
        .panePadding(vertical: 10)
        .background(AppDesign.warning.opacity(0.06))
    }

    /// 重启 / 更新 / 重新连接靠左；停止核心是破坏性操作，红色并单独放在最右。
    private var actionRow: some View {
        let actions = CoreSettingsPolicy.actions(for: preferences.mode)
        return HStack(spacing: 10) {
            ForEach(actions.filter { !CoreSettingsPolicy.isDestructive($0) }, id: \.self) { action in
                actionButton(action)
            }
            if session.busy {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: 12)
            ForEach(actions.filter { CoreSettingsPolicy.isDestructive($0) }, id: \.self) { action in
                actionButton(action)
            }
        }
        .panePadding(vertical: 12)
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
                Button(action.title, role: CoreSettingsPolicy.isDestructive(action) ? .destructive : nil) {
                    perform(action)
                }
                Button("取消", role: .cancel) {}
            }
        } message: {
            if let action = pendingAction {
                Text(CoreSettingsPolicy.confirmationMessage(for: action, activeCount: session.activeCount))
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: CoreSettingsAction) -> some View {
        if CoreSettingsPolicy.isDestructive(action) {
            Button(role: .destructive) {
                request(action)
            } label: {
                Label(action.title, systemImage: action.systemImage)
                    .foregroundStyle(AppDesign.danger)
            }
        } else {
            Button {
                request(action)
            } label: {
                Label(action.title, systemImage: action.systemImage)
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
            let target = draft.mode
            Task { await CoreSettingsCommands.apply(mode: target, port: port, preferences: preferences, session: session) }
        case .retry: session.retry()
        case .restart: session.restart()
        case .update: session.update()
        case .stop: session.stop()
        }
    }
}
