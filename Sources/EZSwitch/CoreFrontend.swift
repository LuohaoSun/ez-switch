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
        let session = CoreSession.shared
        // 实时帧由 CoreFrontendConnection 直接接收，这里只订阅连接、用量与回退通知。
        _ = session.addObserver(live: { _ in }) { event in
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

    static func localPort(_ prefs: CorePreferences) -> Int {
        if !prefs.hasChosenMode {
            let url = ConfigStore.clientAnchorURL()
            struct PortOnly: Decodable { let port: Int }
            let legacy = try? JSONDecoder().decode(PortOnly.self, from: Data(contentsOf: url))
            let env = ProcessInfo.processInfo.environment
            prefs.adoptLegacyPort((env["EZSWITCH_PORT"] ?? env["MODEL_ROUTER_PORT"]).flatMap(Int.init) ?? legacy?.port ?? 8788)
        }
        return prefs.port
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
