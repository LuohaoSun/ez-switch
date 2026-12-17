import SwiftUI

/// 核心未就绪时的等待页：模式选择、手动重连、首次检测其他核心的引导。
/// 首次（`hasChosenMode == false`）只用“只连接”方式检测偏好端口，检测本身不持久化模式，由用户明确选择。
struct CoreWaitingView: View {
    /// 1.x 保存的本机端口，仅首次沿用；不传则使用核心默认端口。
    var legacyPort: Int?

    @ObservedObject private var preferences = CorePreferences.shared
    @ObservedObject private var session = CoreSession.shared
    @StateObject private var draft = CoreSettingsDraft(preferences: CorePreferences.shared)
    private var probeStarted: Bool {
        get { draft.probeStarted }
        nonmutating set { draft.probeStarted = newValue }
    }

    init(legacyPort: Int? = nil) {
        self.legacyPort = legacyPort
    }

    private var stage: CoreFirstRunStage {
        CoreFirstRunGuide.stage(
            hasChosenMode: preferences.hasChosenMode,
            probeStarted: probeStarted,
            connected: session.connected,
            busy: session.busy,
            version: session.version,
            credentialsMissing: session.credentialsMissing
        )
    }

    private var status: CoreStatusPresentation {
        CoreStatusPresentation.make(
            mode: preferences.hasChosenMode ? preferences.mode : .connect,
            connected: session.connected,
            busy: session.busy,
            message: session.message
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                if stage != .notNeeded {
                    Section { firstRunGuide }
                }
                Section("运行模式") {
                    CoreModeEditor(draft: draft, onSubmit: applyDraft)
                    if draft.canApply(to: preferences) {
                        HStack {
                            Spacer()
                            Button(draft.mode == .local ? "应用并启动" : "应用并连接", action: applyDraft)
                                .disabled(session.busy || draft.validPort == nil)
                        }
                    }
                }
                if preferences.mode == .connect {
                    Section { CorePairingView() }
                }
                Section {
                    HStack {
                        Button { session.retry() } label: {
                            Label("手动重连", systemImage: "arrow.clockwise")
                        }
                        .disabled(session.busy)
                        Spacer()
                        Text("应用 \(CoreVersionText.app()) · 核心 \(CoreVersionText.core(session.version))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppDesign.canvas)
        .onAppear {
            if let legacyPort { preferences.adoptLegacyPort(legacyPort) }
            draft.load(from: preferences)
            probeIfNeeded()
        }
        .onChange(of: preferences.mode) { mode in draft.mode = mode }
        .onChange(of: preferences.port) { port in draft.portText = String(port) }
        .onChange(of: session.busy) { _ in probeIfNeeded() }
    }

    // MARK: 头部

    private var header: some View {
        VStack(spacing: 10) {
            Group {
                switch status.tone {
                case .working:
                    ProgressView().controlSize(.large)
                case .connected:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(AppDesign.success)
                case .offline:
                    Image(systemName: "network.slash")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(AppDesign.warning)
                }
            }
            .frame(height: 40)
            Text(status.title).font(.title3.weight(.semibold))
            if let detail = status.detail {
                Text(detail)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, AppDesign.Space.page)
        .padding(.top, AppDesign.Space.page * 2)
        .padding(.bottom, AppDesign.Space.section)
        .frame(maxWidth: .infinity)
    }

    // MARK: 首次检测引导

    @ViewBuilder
    private var firstRunGuide: some View {
        switch stage {
        case .notNeeded:
            EmptyView()
        case .probing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检测端口 \(String(preferences.port)) 上是否已有核心…")
            }
        case .found(let version):
            VStack(alignment: .leading, spacing: 8) {
                Label("检测到已有核心", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(AppDesign.success)
                Text("端口 \(String(preferences.port)) · 版本 \(version)")
                    .font(.system(.callout, design: .monospaced))
                Text("连接后将沿用该核心，EZ Switch 不会另起本机核心。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("连接已有核心") { choose(.connect) }
                        .buttonStyle(.borderedProminent)
                    Button("改用本机核心") { choose(.local) }
                }
            }
        case .credentialsMissing:
            VStack(alignment: .leading, spacing: 8) {
                Label("无法确认端口 \(String(preferences.port)) 上是否已有核心", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(AppDesign.warning)
                Text("缺少认证凭据，检测无法进行。请明确选择：在本机启动核心，或连接已有核心（需要先配对）。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("在本机启动核心") { choose(.local) }
                        .buttonStyle(.borderedProminent)
                    Button("连接已有核心") { choose(.connect) }
                }
            }
        case .notFound:
            VStack(alignment: .leading, spacing: 8) {
                Label("未发现其他核心", systemImage: "magnifyingglass")
                    .font(.headline)
                Text("可在本机启动核心，或在下方指定端口后手动连接。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("在本机启动核心") { choose(.local) }
                        .buttonStyle(.borderedProminent)
                    Button("重新检测") { session.retry() }
                        .disabled(session.busy)
                }
            }
        }
    }

    // MARK: 动作

    private func probeIfNeeded() {
        guard !preferences.hasChosenMode, !probeStarted, !session.connected, !session.busy else { return }
        probeStarted = true
        session.select(mode: .connect, port: preferences.port)
    }

    private func choose(_ mode: CoreMode) {
        let port = preferences.port
        Task { await CoreSettingsCommands.apply(mode: mode, port: port, preferences: preferences, session: session) }
    }

    private func applyDraft() {
        guard draft.canApply(to: preferences), let port = draft.validPort else { return }
        let target = draft.mode
        Task { await CoreSettingsCommands.apply(mode: target, port: port, preferences: preferences, session: session) }
    }
}
