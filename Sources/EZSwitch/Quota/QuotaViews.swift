import SwiftUI

/// 内置额度页：顶栏提供刷新与设置，页面按订阅套餐、账户余额和 Key 限额分组展示真实查询结果。
/// 页面本身不承载扩展开关或菜单栏开关；供应商勾选、自动刷新与提醒都在「额度设置」里完成。
@MainActor
struct QuotaPane: View {
    @ObservedObject var model: QuotaMonitor
    @StateObject private var ui = QuotaPaneUI()
    @Environment(\.settingsPageActive) private var pageActive

    /// 订阅卡片的自适应列：常规窗口两列，窄窗口自动收敛为一列。
    private let subscriptionColumns = [GridItem(.adaptive(minimum: 320), spacing: 14, alignment: .top)]

    var body: some View {
        let selected = model.accounts.filter(model.isSelected)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header(selected)
                if let message = model.message {
                    PaneNote(text: message, tone: .warning)
                }
                if model.accounts.isEmpty {
                    emptyState(title: "暂无支持的供应商",
                               detail: "请添加使用官方接口的供应商，例如 DeepSeek、Kimi 或 OpenCode Go。",
                               symbol: "gauge")
                } else if selected.isEmpty {
                    emptyState(title: "未选择监控供应商",
                               detail: "请在额度设置中勾选要监控的供应商，页面只显示已选的供应商。",
                               symbol: "checklist")
                } else {
                    subscriptionSection(selected.filter { !$0.provider.walletProvider })
                    walletSection(selected.filter { $0.provider.walletProvider })
                    keySection(selected.filter {
                        $0.provider == .openRouter && model.results[$0.id]?.summary != nil
                    })
                }
            }
            .padding(AppDesign.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppDesign.canvas)
        .tint(AppDesign.brand)
        .toolbar {
            if pageActive {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.refresh() } label: {
                        Label("刷新全部", systemImage: "arrow.clockwise")
                    }
                    .help("刷新已选供应商的额度")
                    .disabled(model.refreshing || !model.accounts.contains(where: model.isSelected))

                    Button { ui.showSettings = true } label: {
                        Label("额度设置", systemImage: "gearshape")
                    }
                    .help("选择监控供应商、自动刷新与提醒")
                }
            }
        }
        .sheet(isPresented: $ui.showSettings) {
            QuotaSettingsSheet(model: model)
        }
    }

    // MARK: - 标题与状态

    private func header(_ selected: [QuotaAccount]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("额度监控")
                .font(.title.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    monitoredSummary(selected)
                    Spacer(minLength: 8)
                    refreshStatus(selected)
                }
                VStack(alignment: .leading, spacing: 4) {
                    monitoredSummary(selected)
                    refreshStatus(selected)
                }
            }
        }
    }

    private func monitoredSummary(_ selected: [QuotaAccount]) -> some View {
        Text("已监控 \(selected.count) 个供应商")
            .font(.callout)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    /// 更新时间取自已选供应商中最新的一次真实结果；刷新期间保留上一次的更新时间并显示进度圈。
    private func refreshStatus(_ selected: [QuotaAccount]) -> some View {
        let updated = selected.compactMap { model.results[$0.id]?.updatedAt }.max()
        return HStack(alignment: .center, spacing: 6) {
            if model.refreshing {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("正在刷新额度")
            }
            if let updated {
                Text("更新于 \(updated, style: .time)")
            } else {
                Text(model.refreshing ? "正在刷新" : "尚未更新")
            }
            Text("· 每 \(model.interval) 分钟刷新")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    /// 空状态：两种空状态都提供「额度设置」入口，新安装默认未勾选任何供应商时也能直接开始配置。
    private func emptyState(title: String, detail: String, symbol: String) -> some View {
        VStack(spacing: 0) {
            AppPageState(title: title, detail: detail, symbol: symbol, bottomInset: 16)
            Button { ui.showSettings = true } label: {
                Label("额度设置", systemImage: "gearshape")
            }
            .buttonStyle(.borderedProminent)
            .tint(AppDesign.brand)
            .padding(.bottom, 36)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 分组骨架

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func subscriptionSection(_ accounts: [QuotaAccount]) -> some View {
        if !accounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("订阅套餐")
                LazyVGrid(columns: subscriptionColumns, alignment: .leading, spacing: 14) {
                    ForEach(accounts) { account in
                        QuotaSubscriptionCard(model: model, account: account)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func walletSection(_ accounts: [QuotaAccount]) -> some View {
        if !accounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("账户余额")
                VStack(spacing: 0) {
                    ForEach(accounts) { account in
                        if account.id != accounts.first?.id {
                            Divider().padding(.horizontal, 12)
                        }
                        QuotaWalletAccountRow(model: model, account: account)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(padding: 0)
            }
        }
    }

    /// 只有拿到结果的 OpenRouter 账户才进入 Key 限额分组；报错与加载状态由账户余额行负责，避免重复提示。
    @ViewBuilder
    private func keySection(_ accounts: [QuotaAccount]) -> some View {
        if !accounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Key 限额")
                VStack(spacing: 0) {
                    ForEach(accounts) { account in
                        if account.id != accounts.first?.id {
                            Divider().padding(.horizontal, 12)
                        }
                        QuotaKeyLimitRow(model: model, account: account)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(padding: 0)
            }
        }
    }
}

// MARK: - 订阅套餐卡片

/// 非钱包型供应商的额度卡：套餐标签 + 各周期用量条（已用比例、重置倒计时），
/// Command Code 等额外汇总的月度剩余 / 充值余额 / 到期日作为卡片底部补充信息保留。
@MainActor
private struct QuotaSubscriptionCard: View {
    @ObservedObject var model: QuotaMonitor
    let account: QuotaAccount

    var body: some View {
        let result = model.results[account.id]
        let summary = result?.summary
        VStack(alignment: .leading, spacing: 14) {
            header(summary)
            content(result: result, summary: summary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(padding: 0)
    }

    private func header(_ summary: QuotaSummary?) -> some View {
        HStack(spacing: 10) {
            ProviderBrandTile(brandKey: account.provider.icon, label: account.provider.title, size: 30)
            Text(account.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("\(account.name) · \(account.provider.title)")
            Spacer(minLength: 8)
            if let badge = planBadge(summary) {
                Text(badge)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AppDesign.inset,
                                in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous))
                    .help("套餐 · \(badge)")
                    .accessibilityLabel("套餐 \(badge)")
            }
        }
    }

    /// 优先展示接口返回的真实套餐名；未返回时用供应商的固定套餐类型兜底（例如 OpenCode Go 的 Go）。
    private func planBadge(_ summary: QuotaSummary?) -> String? {
        if let plan = summary?.plan?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plan.isEmpty, plan != account.name {
            return plan
        }
        return account.provider.planBadge
    }

    @ViewBuilder
    private func content(result: QuotaResult?, summary: QuotaSummary?) -> some View {
        if let summary {
            let meters = summary.meters.filter { $0.period != .key }
            if meters.isEmpty && !hasCreditDetails(summary) {
                Text("暂无周期用量").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    if !meters.isEmpty {
                        TimelineView(.everyMinute) { context in
                            VStack(alignment: .leading, spacing: 16) {
                                ForEach(meters, id: \.identity) { meter in
                                    QuotaMeterRow(meter: meter, now: context.date)
                                }
                            }
                        }
                    }
                    if hasCreditDetails(summary) { creditDetails(summary) }
                }
            }
        } else if let error = result?.error {
            QuotaErrorNote(text: error)
        } else if model.refreshing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("读取中…")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
            Text("尚未更新").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func hasCreditDetails(_ summary: QuotaSummary) -> Bool {
        summary.monthlyRemaining != nil || summary.balance != nil || summary.renewsAt != nil
    }

    @ViewBuilder
    private func creditDetails(_ summary: QuotaSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { creditItems(summary) }
            VStack(alignment: .leading, spacing: 4) { creditItems(summary) }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func creditItems(_ summary: QuotaSummary) -> some View {
        if let remaining = summary.monthlyRemaining {
            HStack(spacing: 4) {
                Text("本月剩余")
                Text(QuotaFormat.credits(remaining) + " Credits")
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            }
        }
        if let balance = summary.balance {
            Text("充值余额 \(QuotaFormat.amount(balance))")
                .help("额外充值余额，不含本月剩余")
        }
        if let end = summary.renewsAt {
            Text("截止 \(end, format: .dateTime.month().day())")
                .help("账期截止 \(end.formatted())")
        }
    }
}

// MARK: - 账户余额

/// 钱包型供应商：每个币种一条真实余额记录；DeepSeek 展示充值 / 赠金，Kimi 展示现金 / 代金券，
/// 其余只标「可用余额」。多币种时在说明前标出币种，避免两个金额无法区分。
@MainActor
private struct QuotaWalletAccountRow: View {
    @ObservedObject var model: QuotaMonitor
    let account: QuotaAccount

    var body: some View {
        let result = model.results[account.id]
        let summary = result?.summary
        let wallets = summary?.wallets ?? []
        if wallets.isEmpty {
            placeholder(result: result, summary: summary)
        } else {
            VStack(spacing: 0) {
                ForEach(wallets, id: \.currency) { wallet in
                    if wallet.currency != wallets.first?.currency {
                        Divider().padding(.horizontal, 12)
                    }
                    walletRow(wallet, multiple: wallets.count > 1)
                }
            }
        }
    }

    private func walletRow(_ wallet: QuotaWallet, multiple: Bool) -> some View {
        let detail = walletDetail(wallet, multiple: multiple)
        let low = model.isLow(wallet)
        return HStack(spacing: 10) {
            ProviderBrandTile(brandKey: account.provider.icon, label: account.provider.title, size: 30)
            Text(account.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.85)
                .frame(width: 104, alignment: .leading)
                .help("\(account.name) · \(account.provider.title)")
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(wallet.amount(wallet.available))
                .font(.title.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(low ? AppDesign.warning : Color.primary)
                .lineLimit(1)
                .fixedSize()
                .help(low ? "可用余额偏低 · \(wallet.currency)" : "可用余额 · \(wallet.currency)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func walletDetail(_ wallet: QuotaWallet, multiple: Bool) -> String {
        var parts: [String] = []
        if let cash = wallet.cash {
            parts.append((account.provider == .deepSeek ? "充值 " : "现金 ") + wallet.amount(cash))
        }
        if let bonus = wallet.bonus {
            parts.append((account.provider == .moonshot ? "代金券 " : "赠金 ") + wallet.amount(bonus))
        }
        let detail = parts.isEmpty ? "可用余额" : parts.joined(separator: "  ")
        return multiple ? "\(wallet.currency) · \(detail)" : detail
    }

    /// 账户没有可用钱包（例如 OpenRouter 密钥无 credits 权限）或尚未取得结果时的单行状态。
    private func placeholder(result: QuotaResult?, summary: QuotaSummary?) -> some View {
        HStack(spacing: 10) {
            ProviderBrandTile(brandKey: account.provider.icon, label: account.provider.title, size: 30)
            Text(account.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.85)
                .frame(width: 104, alignment: .leading)
                .help("\(account.name) · \(account.provider.title)")
            if let error = result?.error {
                QuotaErrorNote(text: error)
            } else if summary != nil {
                Text(account.provider == .openRouter ? "账户余额不可用，请检查密钥权限" : "未返回余额数据")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            } else if model.refreshing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("读取中…")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                Spacer(minLength: 8)
            } else {
                Text("尚未更新")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

// MARK: - Key 限额

/// OpenRouter 的 Key 限额单列：真实 used / limit（美元）与已用比例；未设上限或未返回时保留原有说明。
@MainActor
private struct QuotaKeyLimitRow: View {
    @ObservedObject var model: QuotaMonitor
    let account: QuotaAccount

    var body: some View {
        let summary = model.results[account.id]?.summary
        let meters = (summary?.meters ?? []).filter { $0.period == .key }
        if meters.isEmpty {
            HStack(spacing: 10) {
                Text(account.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(summary?.unlimitedKey == true ? "Key 未设消费上限" : "未返回 Key 限额")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        } else {
            VStack(spacing: 0) {
                ForEach(meters, id: \.identity) { meter in
                    if meter.identity != meters.first?.identity {
                        Divider().padding(.horizontal, 12)
                    }
                    keyRow(meter)
                }
            }
        }
    }

    private func keyRow(_ meter: QuotaMeter) -> some View {
        let percent = min(max(meter.percent, 0), 100)
        let tint = QuotaMeterRow.tint(percent)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(account.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("当前 API Key")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let used = meter.used, let limit = meter.limit {
                    Text("\(QuotaFormat.currency(used, code: "USD")) / \(QuotaFormat.fixedAmount(limit))")
                        .font(.callout)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .help("\(meter.title)：\(QuotaFormat.currency(used, code: "USD")) / \(QuotaFormat.currency(limit, code: "USD"))")
                }
                Text("已用 \(Int(percent))%")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .fixedSize()
            }
            QuotaProgressBar(percent: percent, tint: tint)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 用量条与错误文案

/// 单个周期额度：周期名 + 重置倒计时 + 已用比例 + 6pt 进度条。
/// 达到 80% / 95% 分别切到警示 / 危险色，颜色同时作用于比例文字与进度条。
private struct QuotaMeterRow: View {
    let meter: QuotaMeter
    let now: Date

    var body: some View {
        let expired = (meter.resetsAt ?? .distantFuture) <= now
        let percent = min(max(meter.percent, 0), 100)
        let tint = expired ? Color.secondary : Self.tint(percent)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(meter.title)
                    .font(.callout)
                    .lineLimit(1)
                    .help(meter.title)
                if let reset = resetText(expired: expired) {
                    Text(reset)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .help(meter.resetsAt.map { "重置时间 \($0.formatted())" } ?? "")
                }
                Spacer(minLength: 8)
                Text(expired ? "—" : "已用 \(Int(percent))%")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .fixedSize()
                    .help(expired ? "已到重置时间，等待下次刷新" : "已用 \(Int(percent))%")
            }
            QuotaProgressBar(percent: expired ? 0 : percent, tint: tint)
        }
        .accessibilityElement(children: .combine)
    }

    static func tint(_ percent: Double) -> Color {
        percent >= 95 ? AppDesign.danger : percent >= 80 ? AppDesign.warning : AppDesign.brand
    }

    /// 设计稿的倒计时写法：「2 小时 18 分后重置」「46 分钟后重置」「3 天后重置」。
    /// 已到重置时间时提示等待下次刷新，比例位置显示「—」，不再展示过期数值。
    private func resetText(expired: Bool) -> String? {
        if expired { return "待刷新" }
        guard let date = meter.resetsAt else { return nil }
        let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
        if minutes <= 0 { return "待刷新" }
        if minutes >= 1440 {
            let days = minutes / 1440
            let hours = minutes % 1440 / 60
            return hours > 0 ? "\(days) 天 \(hours) 小时后重置" : "\(days) 天后重置"
        }
        if minutes >= 60 {
            let hours = minutes / 60
            let remaining = minutes % 60
            return remaining > 0 ? "\(hours) 小时 \(remaining) 分后重置" : "\(hours) 小时后重置"
        }
        return "\(minutes) 分钟后重置"
    }
}

/// 额度进度条：`AppDesign.hover` 作底轨，填充色由调用方按用量档位给出；比例夹在 0...100。
private struct QuotaProgressBar: View {
    let percent: Double
    let tint: Color

    var body: some View {
        let fraction = min(max(percent, 0), 100) / 100
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(AppDesign.hover)
                if fraction > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(6, geometry.size.width * fraction))
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

/// 卡片内的查询错误：与 `PaneNote` 同一警示语义色，但不限宽铺底，保持卡片内容紧凑。
private struct QuotaErrorNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(AppDesign.warning)
        .help(text)
    }
}

// MARK: - 额度设置 sheet

/// 「额度设置」：勾选监控供应商、自动刷新间隔、用量与低余额提醒阈值。
/// 所有控件直接绑定 `QuotaMonitor`，修改即时保存；「完成」只负责关闭弹窗。
@MainActor
private struct QuotaSettingsSheet: View {
    @ObservedObject var model: QuotaMonitor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("额度设置")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Button("完成") { dismiss() }
                    .providerPrimaryAction()
            }
            .padding(.bottom, 18)
            Divider()
            if let message = model.message {
                PaneNote(text: message, tone: .warning)
                    .padding(.top, 12)
            }
            Text("监控供应商")
                .font(.title3.weight(.semibold))
                .padding(.top, 22)
                .padding(.bottom, 8)
            if model.accounts.isEmpty {
                Text("请添加使用官方接口的供应商，例如 DeepSeek、Kimi 或 OpenCode Go。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let choices = VStack(alignment: .leading, spacing: 16) {
                    ForEach(model.accounts) { account in
                        Toggle(account.name, isOn: Binding(get: { model.isSelected(account) },
                                                           set: { model.select(account, $0) }))
                            .toggleStyle(.checkbox)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help("\(account.provider.title) · \(account.name)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(3)
                ViewThatFits(in: .vertical) {
                    choices.fixedSize(horizontal: false, vertical: true)
                    ScrollView { choices }.frame(height: 190)
                }
                .frame(maxHeight: 190, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
            }
            if model.accounts.contains(where: { $0.provider == .miniMaxCN || $0.provider == .miniMaxGlobal }) {
                Text("MiniMax 需要 M Plan 订阅密钥。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
            Divider().padding(.top, 20)
            HStack(spacing: 12) {
                Text("自动刷新")
                Spacer(minLength: 12)
                Picker("自动刷新", selection: $model.interval) {
                    ForEach([5, 15, 30, 60], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            .padding(.top, 18)
            Toggle("套餐或 Key 用量达到 80% 和 95% 时提醒", isOn: $model.notify)
                .toggleStyle(.checkbox)
                .help("套餐或 Key 用量达到 80% 和 95% 时通知")
                .padding(.top, 16)
            Toggle("低余额提醒", isOn: $model.balanceNotify)
                .toggleStyle(.checkbox)
                .help("可用余额低于阈值时通知")
                .padding(.top, 14)
            if model.balanceNotify {
                HStack(spacing: 8) {
                    Text("低于 ¥")
                    thresholdField("人民币低余额阈值", value: $model.cnyThreshold)
                    Text("或 US$")
                    thresholdField("美元低余额阈值", value: $model.usdThreshold)
                }
                .padding(.top, 12)
                .padding(.leading, 22)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .frame(width: 480, alignment: .leading)
        .background(AppDesign.surface)
        .tint(AppDesign.brand)
    }

    /// 只接受非负有限值，避免误输入把低余额阈值写坏；可输入小数，最多展示两位。
    private func thresholdField(_ label: String, value: Binding<Double>) -> some View {
        TextField("", value: Binding(get: { value.wrappedValue }, set: {
            if $0.isFinite && $0 >= 0 { value.wrappedValue = $0 }
        }), format: .number.precision(.fractionLength(0...2)))
        .labelsHidden()
        .multilineTextAlignment(.leading)
        .textFieldStyle(.roundedBorder)
        .frame(width: 64)
        .accessibilityLabel(label)
    }
}

/// 弹窗开关放在 ObservableObject 里：本机 CommandLineTools 工具链不提供 SwiftUI 的 `@State` 宏。
@MainActor
private final class QuotaPaneUI: ObservableObject {
    @Published var showSettings = false
}

// MARK: - 格式化与供应商兜底标签

private enum QuotaFormat {
    static func amount(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    static func fixedAmount(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }

    static func currency(_ value: Double, code: String) -> String {
        value.formatted(.currency(code: code).locale(Locale(identifier: "zh_CN")).precision(.fractionLength(2...4)))
    }

    static func credits(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...4)))
    }
}

private extension QuotaProvider {
    var icon: String {
        switch self {
        case .command: return "commandcode"
        case .openCode: return "opencode"
        case .moonshot, .kimiCoding: return "kimi"
        case .miniMaxCN, .miniMaxGlobal: return "minimax"
        case .deepSeek: return "deepseek"
        case .openRouter: return "openrouter"
        case .bigModel: return "zhipu"
        case .zai: return "zai"
        }
    }

    /// 接口不返回套餐名时的产品类型标签，沿用设计稿的「Go」「Coding Plan」；
    /// 接口返回真实套餐名时（如 Command Code 的 Pro）以真实值为准。
    var planBadge: String? {
        switch self {
        case .openCode: return "Go"
        case .bigModel, .zai, .kimiCoding: return "Coding Plan"
        default: return nil
        }
    }
}
