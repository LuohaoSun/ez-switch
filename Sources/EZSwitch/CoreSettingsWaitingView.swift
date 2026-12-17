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
            message: session.message,
            failed: CoreStatusPresentation.failed(in: session.state)
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: PaneMetrics.groupSpacing) {
                header
                PaneGroup("运行模式") {
                    CoreModeEditor(draft: draft, onSubmit: applyDraft)
                    if draft.canApply(to: preferences) {
                        PaneDivider()
                        HStack {
                            Spacer(minLength: 0)
                            Button(draft.mode == .local ? "应用并启动" : "应用并连接", action: applyDraft)
                                .buttonStyle(.borderedProminent)
                                .disabled(session.busy || draft.validPort == nil)
                        }
                        .panePadding()
                    }
                }
                PaneGroup {
                    HStack(spacing: 0) {
                        PaneValueCell(title: "应用版本", value: CoreVersionText.app())
                        Divider().frame(height: 28)
                        PaneValueCell(title: "核心版本", value: CoreVersionText.core(session.version))
                    }
                    .padding(.vertical, 12)
                    PaneDivider()
                    HStack {
                        Button { session.retry() } label: {
                            Label(CoreSettingsAction.retry.title, systemImage: CoreSettingsAction.retry.systemImage)
                        }
                        .disabled(session.busy)
                        Spacer(minLength: 0)
                    }
                    .panePadding()
                }
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, AppDesign.Space.page)
            .padding(.top, AppDesign.Space.page * 2)
            .padding(.bottom, AppDesign.Space.page)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanePalette.canvas)
        .tint(PanePalette.cobalt)
        .onChange(of: preferences.mode) { mode in draft.mode = mode }
        .onChange(of: preferences.port) { port in draft.portText = String(port) }
    }

    // MARK: 头部

    private var header: some View {
        VStack(spacing: 14) {
            CoreStatusGlyph(tone: status.tone, size: 56)
            VStack(spacing: 5) {
                Text(status.title).font(.title3.weight(.semibold))
                if let detail = status.detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(status.tone == .failed ? AppDesign.danger : Color.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    private func applyDraft() {
        guard draft.canApply(to: preferences), let port = draft.validPort else { return }
        let target = draft.mode
        Task { await CoreSettingsCommands.apply(mode: target, port: port, preferences: preferences, session: session) }
    }
}
