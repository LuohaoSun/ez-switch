import Combine
import Foundation
import UserNotifications

/// 监控开关只影响当前 macOS 账户。不会将额度、API Key 或上游响应写进偏好。
@MainActor
final class QuotaMonitor: ObservableObject {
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
    private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: Self.prefix + key) }

    @Published var enabled: Bool { didSet { save(enabled, "enabled"); restart() } }
    @Published var showMenu: Bool { didSet { save(showMenu, "showMenu") } }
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
    @Published private var excluded: Set<String>

    init(defaults: UserDefaults = .standard, query: @escaping Query = { id in
        let data = try await CoreTransport.shared.request("/api/v1/subscription-usage", method: "POST",
                                                          body: JSONEncoder().encode(id))
        return try JSONDecoder().decode(QuotaResult.self, from: data)
    }) {
        self.defaults = defaults
        self.query = query
        let key = Self.prefix
        enabled = defaults.bool(forKey: key + "enabled")
        showMenu = defaults.object(forKey: key + "showMenu") as? Bool ?? true
        notify = defaults.bool(forKey: key + "notify")
        balanceNotify = defaults.bool(forKey: key + "balanceNotify")
        cnyThreshold = defaults.object(forKey: key + "cnyThreshold") as? Double ?? 10
        usdThreshold = defaults.object(forKey: key + "usdThreshold") as? Double ?? 5
        let minutes = defaults.integer(forKey: key + "interval")
        interval = [5, 15, 30, 60].contains(minutes) ? minutes : 5
        // 旧版偏好存的是「供应商 · 模型」。曾取消勾选的供应商保持关闭，避免意外查询。
        let saved = defaults.stringArray(forKey: key + "excluded") ?? []
        excluded = Set(saved.map { splitProviderModel($0).provider })
        if excluded != Set(saved) { defaults.set(excluded.sorted(), forKey: key + "excluded") }
    }

    func observe(_ store: ConfigStore) {
        observer = store.$config.combineLatest(store.$isCoreConnected)
            .map { (QuotaAccount.accounts(in: $0), $1) }
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] in self?.setAccounts($0.0, connected: $0.1) }
    }

    func setAccounts(_ list: [QuotaAccount], connected: Bool) {
        self.connected = connected
        accounts = list
        results = [:]
        if connected {
            let ids = Set(list.map(\.id))
            warned = warned.filter { ids.contains($0.key) }
            lowBalances = lowBalances.filter { ids.contains($0.key) }
        }
        restart()
    }

    func isSelected(_ account: QuotaAccount) -> Bool { !excluded.contains(account.name) }
    func select(_ account: QuotaAccount, _ selected: Bool) {
        if selected { excluded.remove(account.name) } else { excluded.insert(account.name) }
        save(Array(excluded).sorted(), "excluded")
        results[account.id] = nil
        warned[account.id] = nil
        lowBalances[account.id] = nil
        restart()
    }

    var peak: Int? {
        let now = Date()
        return results.values.filter { $0.error == nil }.flatMap { $0.summary?.meters ?? [] }
            .filter { ($0.resetsAt ?? .distantFuture) > now }.map { Int($0.percent.rounded(.down)) }.max()
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard enabled, connected, accounts.contains(where: isSelected) else { return }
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
        guard enabled else { results = [:]; warned = [:]; lowBalances = [:]; return }
        refresh()
    }

    func refresh() {
        guard enabled, !refreshing else { return }
        guard connected else { message = "等待连接核心"; return }
        let selected = accounts.filter(isSelected)
        guard !selected.isEmpty else { return }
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
