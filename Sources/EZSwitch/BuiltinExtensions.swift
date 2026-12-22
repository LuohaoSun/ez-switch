import SwiftUI

/// The only composition point that names optional connector implementations.
enum BuiltinExtensions {
    static var connectors: [ConnectorDefinition] {
        return []
    }

    @MainActor static var panes: [ExtensionPaneEntry] {
        var entries: [ExtensionPaneEntry] = []
        #if EZSWITCH_PROXY_EXTENSION
        entries.append(ProxyExtension.pane)
        #endif
        #if EZSWITCH_FREE_EXTENSION
        entries.append(FreeExtension.pane)
        #endif
        #if EZSWITCH_CLI_EXTENSION
        entries.append(CLIExtension.pane)
        #endif
        #if EZSWITCH_TPS_EXTENSION
        entries.append(TPSExtension.pane)
        #endif
        #if EZSWITCH_QUOTA_EXTENSION
        entries.append(QuotaExtension.pane)
        #endif
        return entries
    }

    @MainActor static func startCore(in store: ConfigStore) {
        #if EZSWITCH_CLI_EXTENSION
        CLIExtension.start(in: store, runtime: .shared)
        #endif
        CoreLive.start(store: store)
    }

    @MainActor static func cliReply(body: Data, store: ConfigStore) async throws -> Data? {
        #if EZSWITCH_CLI_EXTENSION
        return try await CoreCLI.handle(body, store: store)
        #else
        return nil
        #endif
    }

    @MainActor static func forwardCLI(_ transport: CoreTransport?, store: ConfigStore) {
        #if EZSWITCH_CLI_EXTENSION
        if let transport { CoreCLI.attach(transport: transport, store: store) }
        else { CoreCLI.detach() }
        #endif
    }

    /// 由菜单栏应用持有，设置窗口关闭不影响前端扩展。
    @MainActor static func startFrontend(in store: ConfigStore) {
        #if EZSWITCH_FREE_EXTENSION
        FreeExtension.shared.start(in: store, session: .shared)
        #endif
        #if EZSWITCH_TPS_EXTENSION
        TPSExtension.shared.start(in: store)
        #endif
        #if EZSWITCH_QUOTA_EXTENSION
        QuotaExtension.shared.start(in: store)
        #endif
    }

    @MainActor static func subscriptionReply(body: Data, store: ConfigStore) async throws -> Data? {
        #if EZSWITCH_QUOTA_EXTENSION
        return try await QuotaService.shared.reply(body: body, store: store)
        #else
        return nil
        #endif
    }

    // MARK: 核心组合点（无 GUI）

    /// 启动核心侧采样。幂等；与前端是否显示监控无关。
    @MainActor static func startCoreSampling(usage: UsageStore) {
        #if EZSWITCH_TPS_EXTENSION
        TPSCore.shared.start(usage: usage)
        #endif
    }

    /// 当前吞吐读数；未编入吞吐采样时为 nil。
    @MainActor static func liveThroughput(usage: UsageStore, activity: ActivitySnapshot) -> CoreLiveThroughput? {
        #if EZSWITCH_TPS_EXTENSION
        return TPSCore.shared.snapshot(usage: usage, frame: activity, now: activity.generatedAt)
        #else
        return nil
        #endif
    }

    static func outputObserver() -> (any StreamOutputObserver)? {
        #if EZSWITCH_TPS_EXTENSION
        return ActivityThroughput.current.map { ActivityThroughput.Stream(monitor: $0) }
        #else
        return nil
        #endif
    }

    static func recordUsage(_ tokens: UsageTokens, started: Date, performance: UsagePerformance?) {
        #if EZSWITCH_TPS_EXTENSION
        ActivityThroughput.current?.recordUsage(tokens, started: started, performance: performance)
        #endif
    }

    // MARK: 出站代理组合点（具体策略在扩展目录内实现）

    nonisolated static func outboundPolicy(remote: RemoteModel,
                                           settings: ExtensionSettings) -> OutboundPolicy {
        #if EZSWITCH_PROXY_EXTENSION
        return ProxyExtension.policy(remote: remote, settings: settings)
        #else
        return .direct
        #endif
    }

    nonisolated static func outboundPolicy(source: RemoteSource,
                                           settings: ExtensionSettings) -> OutboundPolicy {
        #if EZSWITCH_PROXY_EXTENSION
        return ProxyExtension.policy(source: source, settings: settings)
        #else
        return .direct
        #endif
    }

    static func providerCopied(from source: String, to name: String, in config: inout AppConfig) {
        #if EZSWITCH_PROXY_EXTENSION
        var proxy = config.extensions.outboundProxy
        if proxy.providerNames.contains(source) {
            proxy.providerNames.insert(name)
            config.extensions.outboundProxy = proxy
        }
        #endif
    }

    /// 供应商改名后，让各扩展把按名字保存的选择迁移到新名字。
    static func providerRenamed(from old: String, to new: String, in config: inout AppConfig) {
        #if EZSWITCH_PROXY_EXTENSION
        ProxyExtension.providerRenamed(from: old, to: new, in: &config)
        #endif
    }

    /// 供应商删除后，让各扩展清理按名字保存的选择。
    static func providerRemoved(_ provider: String, in config: inout AppConfig) {
        #if EZSWITCH_PROXY_EXTENSION
        ProxyExtension.providerRemoved(provider, in: &config)
        #endif
    }

    /// 外部编辑后清理各扩展的悬空选择；返回是否改动。具体扩展在扩展目录内实现。
    @discardableResult
    static func pruneSelections(_ config: inout AppConfig) -> Bool {
        #if EZSWITCH_PROXY_EXTENSION
        return ProxyExtension.prune(&config)
        #else
        return false
        #endif
    }
}

/// 核心侧入口放在组合点而非 ActivityCoreLive.swift：这里依赖 ConfigStore，
/// 而 Activity*.swift 要能被 ActivityMock 脚本独立编译。
extension CoreLive {
    /// 核心启动时调用一次。开始无界面的吞吐采样（并从用量库恢复历史）。幂等。
    static func start(store: ConfigStore) {
        BuiltinExtensions.startCoreSampling(usage: store.usageStore)
    }

    /// 核心每秒调用一次，把结果交给传输层。只读 `ActivityStore.shared` 与采样器，
    /// 不含请求/响应正文、API Key。核心尚未 `start` 时会先幂等启动。
    static func snapshot(store: ConfigStore) -> CoreLiveSnapshot {
        let activity = ActivityStore.shared.snapshot()
        return makeSnapshot(activity: activity,
                            throughput: BuiltinExtensions.liveThroughput(usage: store.usageStore,
                                                                         activity: activity))
    }
}
