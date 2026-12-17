import SwiftUI

extension CoreTransportError: CoreRequestFailure {}
extension ConfigStore: CoreConfigMirroring {
    func coreSessionDidReceiveConfigSnapshot(_ json: Data, port: Int) {
        guard let snapshot = try? JSONDecoder().decode(CoreConfigSnapshot.self, from: json) else { return }
        acceptCoreSnapshot(snapshot, port: port)
    }
    func coreSessionDidDisconnect() { disconnectCore() }
}

@MainActor enum CoreFrontend {
    static func start() {
        let store = ConfigStore.shared
        let prefs = CorePreferences.shared
        let session = CoreSession.shared
        if !prefs.hasChosenMode {
            let url = store.configURL
            struct PortOnly: Decodable { let port: Int }
            let legacy = try? JSONDecoder().decode(PortOnly.self, from: Data(contentsOf: url))
            let env = ProcessInfo.processInfo.environment
            prefs.adoptLegacyPort((env["EZSWITCH_PORT"] ?? env["MODELROUTER_PORT"]).flatMap(Int.init) ?? legacy?.port ?? 8788)
            // First launch only. Never assume that an occupied port belongs to this account.
            if portAvailable(prefs.port) { prefs.choose(mode: .local, port: prefs.port) }
        }
        ExtensionRuntime.shared.start(in: store)
        _ = session.addObserver { event in
            switch event {
            case .connected:
                if session.mode == .connect { BuiltinExtensions.forwardCLI(.shared, store: store) }
            case .disconnected: BuiltinExtensions.forwardCLI(nil, store: store)
            case .event(let event):
                if event["type"]?.stringValue == "usage" { store.usageStore.notifyRemoteChange() }
                if let object = event["fallback"]?.objectValue,
                   let notice = try? object.decoded(AutoFallbackEvent.self, using: JSONDecoder()) {
                    AutoFallbackNotificationService.shared.receive(notice)
                }
            }
        }
        CoreFrontendBootstrap.bootstrap(configMirror: store)
    }

    static func portAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

@MainActor final class CorePairingModel: ObservableObject {
    @Published var code = ""
    @Published var message = ""
    @Published var pending = false

    func pair() {
        let preferences = CorePreferences.shared
        let port = preferences.port
        let mode = preferences.mode
        pending = true
        Task {
            defer { pending = false }
            do {
                if mode == .local {
                    let data = try await CoreTransport.shared.request("/api/v1/pair/open", method: "POST", body: nil)
                    code = try JSONDecoder().decode([String:String].self, from: data)["code"] ?? ""
                    message = "在另一个账户中输入此码，5 分钟内有效，仅可使用一次。"
                } else {
                    let client = try CoreAuthPairingClient(code: code, deviceName: NSUserName())
                    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/pair")!)
                    request.httpMethod = "POST"
                    request.httpBody = try JSONEncoder().encode(client.request)
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (data, response) = try await URLSessionCoreHTTPClient(requestTimeout: 5).send(request)
                    guard response.statusCode == 200, preferences.mode == mode, preferences.port == port else { throw URLError(.badServerResponse) }
                    let credential = try client.complete(JSONDecoder().decode(CoreAuthPairResponse.self, from: data))
                    try CoreAuthPrivateDirectory.openOrCreate(CoreUserCredentialStore.defaultDirectory()).saveCredential(credential)
                    code = ""
                    message = "已配对，正在连接…"
                    CoreSession.shared.retry()
                }
            } catch { message = mode == .local ? "无法生成配对码，请检查核心状态。" : "配对失败，请检查端口和配对码。" }
        }
    }
}

struct CorePairingView: View {
    @StateObject private var model = CorePairingModel()
    @ObservedObject private var prefs = CorePreferences.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if prefs.mode == .local {
                    Text("允许其他账户管理此核心")
                    Spacer()
                    Text(model.code).monospaced().textSelection(.enabled)
                } else {
                    TextField("在托管账户的「通用」中生成配对码", text: $model.code)
                }
                Button(prefs.mode == .local ? "生成配对码" : "配对", action: model.pair).disabled(model.pending)
            }
            if !model.message.isEmpty { Text(model.message).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
