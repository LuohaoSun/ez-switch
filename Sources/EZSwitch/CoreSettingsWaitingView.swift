import SwiftUI

struct CoreWaitingView: View {
    @ObservedObject private var preferences = CorePreferences.shared
    @ObservedObject private var session = CoreSession.shared
    @StateObject private var draft = CoreSettingsDraft(preferences: CorePreferences.shared)
    private var status: CoreStatusPresentation {
        CoreStatusPresentation.make(
            mode: preferences.mode,
            connected: session.connected,
            busy: session.busy,
            message: session.message
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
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
        .onChange(of: preferences.mode) { mode in draft.mode = mode }
        .onChange(of: preferences.port) { port in draft.portText = String(port) }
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

    private func applyDraft() {
        guard draft.canApply(to: preferences), let port = draft.validPort else { return }
        let target = draft.mode
        Task { await CoreSettingsCommands.apply(mode: target, port: port, preferences: preferences, session: session) }
    }
}
