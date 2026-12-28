import Combine
import Foundation
import UserNotifications

/// 只监控用户明确选择的供应商，偏好仅存于当前 macOS 账户。
/// 不会将额度、API Key 或上游响应写进偏好。
@MainActor
final class QuotaMonitor: ObservableObject {
    static let shared = QuotaMonitor()
    typealias Query = @Sendable (UUID) async throws -> QuotaResult
    private let defaults: UserDefaults
    private let query: Query
    private var timer: Timer?
    private var observer: AnyCancellable?
    private var job: Task<Void, Never>?
    private var connected = false
    private var revision = 0
    private var warned: [UUID: [String: (level: Int, reset: Date?)]] = [:]
    private var lowBalances: [UUID: Set<String>] = [:]
    private static let prefix = "EZSwitch.Quota."
    private static let schemaVersion = 2
    private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: Self.prefix + key) }

    @Published var interval: Int { didSet { save(interval, "interval"); schedule() } }
    @Published var notify: Bool { didSet {
        save(notify, "notify")
        if notify { authorize() } else { warned.removeAll() }
    } }
    @Published var balanceNotify: Bool { didSet {
        save(balanceNotify, "balanceNotify")
        if balanceNotify { authorize() } else { lowBalances.removeAll() }
    } }
    @Published var cnyThreshold: Double { didSet { save(cnyThreshold, "cnyThreshold") } }
    @Published var usdThreshold: Double { didSet { save(usdThreshold, "usdThreshold") } }
    @Published private(set) var accounts: [QuotaAccount] = []
    @Published private(set) var results: [UUID: QuotaResult] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var message: String?
    /// 明确选择的供应商名称。旧版只保存取消项，迁移时由首次可用的账户列表落成此列表。
    @Published private(set) var selectedProviders: Set<String>
    private var pendingLegacySelection: Bool

    init(defaults: UserDefaults = .standard, query: @escaping Query = { id in
        let data = try await CoreTransport.shared.request("/api/v1/subscription-usage", method: "POST",
                                                          body: JSONEncoder().encode(id))
        return try JSONDecoder().decode(QuotaResult.self, from: data)
    }) {
        self.defaults = defaults
        self.query = query
        let key = Self.prefix
        notify = defaults.bool(forKey: key + "notify")
        balanceNotify = defaults.bool(forKey: key + "balanceNotify")
        cnyThreshold = defaults.object(forKey: key + "cnyThreshold") as? Double ?? 10
        usdThreshold = defaults.object(forKey: key + "usdThreshold") as? Double ?? 5
        let minutes = defaults.integer(forKey: key + "interval")
        interval = [5, 15, 30, 60].contains(minutes) ? minutes : 5
        // 额度从扩展转正内置：新安装与旧版未开启（含默认关闭）的用户都不默认查询任何账户。
        // 旧版开启的用户保留当时的勾选（旧 excluded 存的是「供应商 · 模型」，按供应商归并），
        // 但配置可能尚未载入：先持久化待迁移状态，等拿到账户列表后再写成明确的 selected 列表。
        if defaults.integer(forKey: key + "schemaVersion") < Self.schemaVersion {
            let legacyEnabled = defaults.bool(forKey: key + "enabled")
            let legacyExcluded = Set((defaults.stringArray(forKey: key + "excluded") ?? [])
                .map { splitProviderModel($0).provider })
            selectedProviders = []
            pendingLegacySelection = legacyEnabled
            if legacyEnabled {
                save(Array(legacyExcluded).sorted(), "legacyExcluded")
                save(true, "pendingLegacySelection")
            }
            save(Self.schemaVersion, "schemaVersion")
        } else {
            selectedProviders = Set(defaults.stringArray(forKey: key + "selected") ?? [])
            pendingLegacySelection = defaults.bool(forKey: key + "pendingLegacySelection")
        }
    }

    /// 由菜单栏应用启动时调用一次；观察配置和核心连接，设置窗口关闭也继续监控。
    func observe(_ store: ConfigStore) {
        guard observer == nil else { return }
        observer = store.$config.combineLatest(store.$isCoreConnected)
            .map { (QuotaAccount.accounts(in: $0), $1) }
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] in self?.setAccounts($0.0, connected: $0.1) }
    }

    func setAccounts(_ list: [QuotaAccount], connected: Bool) {
        // 同一模型、同一官方接口的供应商改名时，同步迁移本机选择，避免旧名称被复用时误查。
        if self.connected && connected {
            var updated = selectedProviders
            for previous in accounts where isSelected(previous) {
                guard let current = list.first(where: { $0.id == previous.id && $0.provider == previous.provider }),
                      current.name != previous.name else { continue }
                updated.remove(previous.name)
                updated.insert(current.name)
            }
            if updated != selectedProviders {
                selectedProviders = updated
                persistSelection()
            }
        }
        self.connected = connected
        accounts = list
        results = [:]
        materializeLegacySelectionIfNeeded()
        if connected {
            let ids = Set(list.map(\.id))
            warned = warned.filter { ids.contains($0.key) }
            lowBalances = lowBalances.filter { ids.contains($0.key) }
        }
        restart()
    }

    func isSelected(_ account: QuotaAccount) -> Bool { selectedProviders.contains(account.name) }
    func select(_ account: QuotaAccount, _ selected: Bool) {
        materializeLegacySelectionIfNeeded()
        if selected { selectedProviders.insert(account.name) } else { selectedProviders.remove(account.name) }
        persistSelection()
        results[account.id] = nil
        warned[account.id] = nil
        lowBalances[account.id] = nil
        restart()
    }

    private func materializeLegacySelectionIfNeeded() {
        // 不因启动时配置暂时为空而结束迁移；等首个非空账户列表到达再落成明确选择。
        guard pendingLegacySelection, !accounts.isEmpty else { return }
        let legacyExcluded = Set(defaults.stringArray(forKey: Self.prefix + "legacyExcluded") ?? [])
        selectedProviders.formUnion(accounts.filter { !legacyExcluded.contains($0.name) }.map(\.name))
        persistSelection()
        pendingLegacySelection = false
        save(false, "pendingLegacySelection")
        defaults.removeObject(forKey: Self.prefix + "legacyExcluded")
    }

    private func persistSelection() { save(Array(selectedProviders).sorted(), "selected") }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard connected, accounts.contains(where: isSelected) else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Double(max(5, interval)) * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func restart() {
        revision &+= 1
        job?.cancel()
        refreshing = false
        message = nil
        schedule()
        refresh()
    }

    func refresh() {
        guard !refreshing else { return }
        let selected = accounts.filter(isSelected)
        guard !selected.isEmpty else { return }
        guard connected else { message = "等待连接核心"; return }
        let token = revision
        refreshing = true
        message = nil
        job = Task { [weak self, query] in
            defer { if self?.revision == token { self?.refreshing = false } }
            for account in selected {
                guard !Task.isCancelled, self?.revision == token else { return }
                let version = CoreSession.shared.version
                if version == "2.0.13", account.provider != .command, account.provider != .openCode {
                    self?.results[account.id] = QuotaResult(error: "需要 Core 2.0.14 或更高版本")
                    continue
                }
                var value: QuotaResult
                do { value = try await query(account.id) }
                catch let error as CoreTransportError where error.statusCode == 404 {
                    guard self?.revision == token else { return }
                    self?.results = [:]
                    self?.message = "完整额度查询需要 Core 2.0.16 或更高版本。请在通用中更新核心。"
                    self?.timer?.invalidate()
                    return
                } catch { value = QuotaResult(error: "核心查询失败，请稍后重试") }
                guard !Task.isCancelled, let self, self.revision == token else { return }
                if account.provider == .command { value.summary?.normalizeCommandMonth() }
                // 旧核心仍会返回工具调用月额度，在统计和通知之前排除。
                if account.provider == .bigModel || account.provider == .zai {
                    value.summary?.meters.removeAll { $0.period == .other && $0.label == "工具月额度" }
                }
                if account.provider == .bigModel, value.error == QuotaError.unavailable.message,
                   ["2.0.14", "2.0.15"].contains(version) {
                    value.error = "请更新至 Core 2.0.16 以查询此配置"
                }
                self.results[account.id] = value
                if (self.notify || self.balanceNotify), let summary = value.summary { self.alert(account, summary) }
            }
        }
    }

    private func authorize() {
        Task {
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
            guard notify || balanceNotify else { return }
            if !granted {
                notify = false
                balanceNotify = false
                message = "请在系统设置中允许 EZ Switch 发送通知"
            } else { refresh() }
        }
    }

    static func threshold(_ percent: Double) -> Int { percent >= 95 ? 95 : percent >= 80 ? 80 : 0 }

    func isLow(_ wallet: QuotaWallet) -> Bool {
        switch wallet.currency {
        case "CNY": return wallet.available < cnyThreshold
        case "USD": return wallet.available < usdThreshold
        default: return false
        }
    }

    func alertLines(_ account: QuotaAccount, _ summary: QuotaSummary, now: Date = Date()) -> [String] {
        var lines: [String] = []
        for meter in summary.meters where notify && (meter.resetsAt ?? .distantFuture) > now {
            let level = Self.threshold(meter.percent)
            let prior = warned[account.id]?[meter.identity]
            let last = (prior?.reset ?? .distantFuture) <= now ? 0 : prior?.level ?? 0
            warned[account.id, default: [:]][meter.identity] = (level, meter.resetsAt)
            if level > last { lines.append("\(meter.title)已用 \(Int(meter.percent))%") }
        }
        for wallet in summary.wallets ?? [] where balanceNotify {
            if !isLow(wallet) { lowBalances[account.id]?.remove(wallet.currency); continue }
            if lowBalances[account.id, default: []].insert(wallet.currency).inserted {
                lines.append("可用余额仅剩 \(wallet.amount(wallet.available))")
            }
        }
        return lines
    }

    private func alert(_ account: QuotaAccount, _ summary: QuotaSummary) {
        let lines = alertLines(account, summary)
        guard !lines.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = "额度提醒 · \(account.name.prefix(60))"
        content.body = lines.joined(separator: "，")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "quota-\(account.id)", content: content, trigger: nil), withCompletionHandler: nil)
    }

    deinit { timer?.invalidate(); job?.cancel() }
}
