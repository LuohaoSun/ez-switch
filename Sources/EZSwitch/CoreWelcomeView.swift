import SwiftUI

@MainActor final class CoreWelcomeModel: ObservableObject {
    @Published var manual = false
    @Published var portText = String(CorePort.defaultValue)
    @Published var warning: String?
    @Published var submitting = false

    func begin(_ mode: CoreMode, preferences: CorePreferences, session: CoreSession,
               requestedPort: Int?, portIsAvailable: Bool) async -> Bool {
        guard !submitting, !preferences.hasChosenMode else { return false }
        submitting = true
        defer { submitting = false }
        let port: Int
        if mode == .local {
            guard let requestedPort else { return false }
            port = requestedPort
            guard portIsAvailable else {
                warning = "端口 \(port) 已被占用。如果这台 Mac 已在运行 EZ Switch 核心，可以直接连接。"
                portText = String(port)
                manual = true
                return false
            }
        } else {
            guard let value = CorePort.parse(portText) else { return false }
            port = value
        }
        return await CoreSettingsCommands.apply(mode: mode, port: port, preferences: preferences, session: session)
    }
}

private struct WelcomeActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.vertical, 8)
            .background(Color(red: 0.12, green: 0.36, blue: 0.83).gradient,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color.blue.opacity(0.18), radius: 8, y: 4)
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.45)
    }
}

struct CoreWelcomeView: View {
    @StateObject private var model = CoreWelcomeModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().interpolation(.high).frame(width: 116, height: 116)
                .shadow(color: Color.accentColor.opacity(0.16), radius: 18, y: 8)
                .accessibilityHidden(true)
            Text(model.manual ? "连接已有核心" : "欢迎使用 EZ Switch")
                .font(.system(size: 32, weight: .bold, design: .rounded)).padding(.top, 18)
            Text(model.manual ? "使用这台 Mac 上另一个账户的配置和用量记录。" : "一个本地地址，随时切换你常用的 AI 模型。")
                .font(.title3).foregroundStyle(.secondary).padding(.top, 10)
            if model.manual {
                VStack(spacing: 12) {
                    if let warning = model.warning {
                        Text(warning).foregroundStyle(AppDesign.warning).multilineTextAlignment(.center)
                    }
                    HStack(spacing: 4) {
                        Text("127.0.0.1:").foregroundStyle(.secondary)
                        TextField("端口", text: $model.portText).frame(width: 80)
                            .accessibilityLabel("核心端口").onSubmit { submit(.connect) }
                    }.font(.system(.body, design: .monospaced)).controlSize(.large)
                    Text(CorePort.parse(model.portText) == nil ? "请输入 1–65535 之间的端口号。" : "核心离线时会自动重连。")
                        .foregroundStyle(.secondary).font(.callout)
                }.padding(.top, 24)
            }
            Button { submit(model.manual ? .connect : .local) } label: {
                Text(model.manual ? "连接已有核心" : "开始使用").fontWeight(.semibold).frame(width: 178, height: 26)
            }
            .keyboardShortcut(.defaultAction).buttonStyle(WelcomeActionStyle())
            .disabled(model.submitting || (model.manual && CorePort.parse(model.portText) == nil))
            .padding(.top, model.manual ? 22 : 36)
            Button(model.manual ? "返回" : "手动配置") {
                model.warning = nil
                model.manual.toggle()
            }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.top, 16)
            Text("这台 Mac 上的账户和本机程序均可管理共享配置和用量。")
                .font(.caption).foregroundStyle(.secondary).padding(.top, 32)
        }
        .frame(maxWidth: 440).padding(32)
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .background(RadialGradient(colors: [Color.accentColor.opacity(0.11), .clear], center: UnitPoint(x: 0.5, y: 0.32), startRadius: 0, endRadius: 350))
        .background(AppDesign.canvas)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.manual)
    }

    private func submit(_ mode: CoreMode) {
        let prefs = CorePreferences.shared
        let port = mode == .local ? CoreFrontend.localPort(prefs) : nil
        let available = port.map(CoreFrontend.portAvailable) ?? true
        Task { await model.begin(mode, preferences: prefs, session: .shared,
                                 requestedPort: port, portIsAvailable: available) }
    }
}
