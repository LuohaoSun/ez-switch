import SwiftUI
import AppKit

struct CLISettingsSection: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var service: CLIService
    @StateObject private var cli = CLIInstallModel()

    private var enabled: Bool { store.config.extensions.cliEnabled }
    private var invalidNode: Bool {
        guard let value = store.config.extensions.extensionValue(for: CLIExtension.settingsKey) else { return false }
        return value.objectValue == nil
    }

    var body: some View {
        ExtensionCard(
            title: "命令行工具",
            systemImage: "terminal",
            summary: "用 ezs 查看路由、切换模型和查询用量。停用时保留已安装的链接。",
            isEnabled: Binding(
                get: { enabled },
                set: { value in store.updateExtensions { $0.setCLIEnabled(value) } }
            )
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if invalidNode {
                    PaneNote(text: "命令行扩展配置格式异常，请先修复配置中的 extensions.cli。",
                             tone: .warning)
                } else if let message = service.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppDesign.danger).textSelection(.enabled)
                } else if service.isForwarding {
                    if enabled {
                        Text("命令将转发给核心执行，本机路由与配置不会被修改。")
                            .foregroundStyle(.secondary)
                    }
                } else if enabled && store.runningPort == nil {
                    Text("本机服务启动后，命令行控制将自动可用。")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    cliStatusRow
                    Spacer(minLength: 8)
                    Button { cli.install() } label: {
                        Label("安装命令行工具", systemImage: "terminal")
                    }
                    .disabled(!enabled || !cli.canInstall)
                }
                if let detail = cli.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text("安装会将 \(cli.destinationPath) 链接到“应用程序”中的 EZ Switch。")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("ezs list    ·    ezs set --help    ·    ezs usage")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            .onAppear { cli.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                cli.refresh()
            }
        }
    }

    @ViewBuilder
    private var cliStatusRow: some View {
        switch cli.phase {
        case .appMissing:
            Label("未检测到“应用程序”中的 EZ Switch。", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(AppDesign.warning)
        case .notInstalled:
            Label("尚未安装。", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .installed:
            Label("已安装到 \(cli.destinationPath)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(AppDesign.success)
        case .conflict(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(AppDesign.danger).textSelection(.enabled)
        case .working:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在处理…")
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(AppDesign.danger).textSelection(.enabled)
        }
    }
}
