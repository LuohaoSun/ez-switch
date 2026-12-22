import SwiftUI

@MainActor
struct QuotaPane: View {
    @ObservedObject var model: QuotaMonitor

    var body: some View {
        ExtensionCard(title: "额度监控", systemImage: "gauge",
                      summary: "按供应商查看套餐用量、重置时间、账户余额和 Key 限额。",
                      isEnabled: $model.enabled) {
            VStack(alignment: .leading, spacing: 12) {
                if let message = model.message { PaneNote(text: message, tone: .warning) }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("在菜单栏显示额度监控图标", isOn: $model.showMenu)
                        Spacer()
                        Picker("自动刷新", selection: $model.interval) {
                            ForEach([5, 15, 30, 60], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                        }.fixedSize()
                    }
                    HStack(spacing: 18) {
                        Toggle("用量提醒（80% 和 95%）", isOn: $model.notify)
                            .help("套餐或 Key 用量达到 80% 和 95% 时通知")
                        Toggle("低余额提醒", isOn: $model.balanceNotify)
                        if model.balanceNotify {
                            ViewThatFits(in: .horizontal) {
                                HStack { thresholds }
                                VStack(alignment: .leading) { thresholds }
                            }
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(!model.enabled)
                Divider()
                HStack {
                    Text("监控供应商").font(.headline)
                    Text("已选 \(model.accounts.filter(model.isSelected).count) / \(model.accounts.count)")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    QuotaRefresh(model: model)
                }
                if model.accounts.isEmpty {
                    Text("请添加使用官方接口的供应商，例如 DeepSeek、Kimi 或 OpenCode Go。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                QuotaGroups(model: model, accounts: model.accounts, editable: true)
                if model.accounts.contains(where: { $0.provider == .miniMaxCN || $0.provider == .miniMaxGlobal }) {
                    Text("MiniMax 需要 M Plan 订阅密钥。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var thresholds: some View {
        threshold("低于 ¥", value: $model.cnyThreshold)
        threshold("低于 US$", value: $model.usdThreshold)
    }

    private func threshold(_ label: String, value: Binding<Double>) -> some View {
        HStack(spacing: 5) {
            Text(label)
            TextField(label, value: Binding(get: { value.wrappedValue }, set: {
                if $0.isFinite && $0 >= 0 { value.wrappedValue = $0 }
            }), format: .number.precision(.fractionLength(0...2)))
            .frame(width: 68).textFieldStyle(.roundedBorder)
        }
    }
}

@MainActor
struct QuotaPopover: View {
    @ObservedObject var model: QuotaMonitor
    let openSettings: () -> Void

    var body: some View {
        let selected = model.accounts.filter(model.isSelected)
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "gauge").foregroundStyle(AppDesign.brand)
                Text("额度监控").font(.headline)
                Spacer()
                QuotaRefresh(model: model)
            }
            if let message = model.message { PaneNote(text: message, tone: .warning) }
            if selected.isEmpty && model.message == nil {
                Text(model.accounts.isEmpty ? "暂无支持的供应商" : "请在设置中选择监控供应商")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 18)
            } else if !model.results.isEmpty || model.message == nil {
                ViewThatFits(in: .vertical) {
                    cards(selected).fixedSize(horizontal: false, vertical: true)
                    ScrollView { cards(selected) }.frame(height: 510)
                }.frame(maxHeight: 510).fixedSize(horizontal: false, vertical: true)
            }
            Button(action: openSettings) {
                HStack {
                    Label("额度监控设置", systemImage: "gearshape")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(.secondary).padding(.horizontal, 4).padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(12).frame(width: 398).background(AppDesign.canvas).tint(AppDesign.brand)
    }

    private func cards(_ accounts: [QuotaAccount]) -> some View {
        QuotaGroups(model: model, accounts: accounts, editable: false)
    }
}

@MainActor
private struct QuotaGroups: View {
    @ObservedObject var model: QuotaMonitor
    let accounts: [QuotaAccount]
    let editable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            group("订阅套餐", accounts.filter { !$0.provider.walletProvider })
            group("账户余额", accounts.filter { $0.provider.walletProvider })
        }
    }

    @ViewBuilder private func group(_ title: String, _ items: [QuotaAccount]) -> some View {
        if !items.isEmpty {
            HStack(spacing: 8) {
                Text(title).fontWeight(.semibold)
                Text("\(items.count)").monospacedDigit()
                Spacer()
                if items.first?.provider.walletProvider == true {
                    Text("可用余额")
                } else {
                    Text("已用").frame(width: 40, alignment: .trailing)
                    if editable { Text("用量 / 上限").frame(width: 112, alignment: .trailing) }
                    Text("重置倒计时").frame(width: 90, alignment: .trailing)
                }
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 4)
            let content = VStack(spacing: 0) {
                ForEach(items) { account in
                    if account.id != items.first?.id { Divider() }
                    QuotaAccountView(model: model, account: account, editable: editable)
                        .padding(.vertical, 11)
                }
            }.padding(.horizontal, 12)
            if editable {
                content.background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
            } else {
                content.ezsCardSurface(cornerRadius: AppDesign.Radius.inset)
            }
        }
    }
}

@MainActor
private struct QuotaRefresh: View {
    @ObservedObject var model: QuotaMonitor
    var body: some View {
        if model.refreshing {
            ProgressView().controlSize(.small)
        } else if let date = model.results.values.compactMap(\.updatedAt).max() {
            Text("更新于 \(date, style: .time)").font(.caption).foregroundStyle(.secondary)
        }
        Button { model.refresh() } label: {
            Image(systemName: "arrow.clockwise").frame(width: 18, height: 18)
        }
        .controlSize(.small).accessibilityLabel("刷新额度").help("刷新已选供应商")
        .disabled(!model.enabled || model.refreshing || !model.accounts.contains(where: model.isSelected))
    }
}

@MainActor
private struct QuotaAccountView: View {
    @ObservedObject var model: QuotaMonitor
    let account: QuotaAccount
    let editable: Bool

    var body: some View {
        let result = model.results[account.id]
        let selected = model.isSelected(account)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if editable {
                    Toggle(account.name, isOn: Binding(get: { model.isSelected(account) },
                                                        set: { model.select(account, $0) }))
                        .toggleStyle(.checkbox).labelsHidden()
                }
                ProviderPresetIcon(brandKey: account.provider.icon, label: account.provider.title)
                    .frame(width: 17, height: 17).accessibilityHidden(true)
                Text(account.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .help("\(account.name) · \(account.provider.title)")
                if let plan = result?.summary?.plan, plan != account.name {
                    Text(plan).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(AppDesign.hover, in: Capsule())
                }
                Spacer(minLength: 0)
                if let wallets = result?.summary?.wallets, wallets.count == 1, let wallet = wallets.first {
                    amount(wallet)
                } else if result?.summary == nil, let error = result?.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                        .foregroundStyle(AppDesign.warning).lineLimit(2).help(error)
                } else if selected && model.refreshing && result == nil {
                    Text("读取中…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if selected && model.enabled {
                if let summary = result?.summary {
                    ForEach(summary.wallets ?? [], id: \.currency) { wallet in
                        HStack(spacing: 14) {
                            if let cash = wallet.cash {
                                Text((account.provider == .deepSeek ? "充值 " : "现金 ") + wallet.amount(cash))
                            }
                            if let bonus = wallet.bonus {
                                Text((account.provider == .moonshot ? "代金券 " : "赠金 ") + wallet.amount(bonus))
                            }
                            if (summary.wallets?.count ?? 0) > 1 { Spacer(); amount(wallet) }
                        }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    if account.provider == .openRouter {
                        if summary.wallets?.isEmpty != false {
                            Text("账户余额不可用，请检查密钥权限").font(.caption).foregroundStyle(.secondary)
                        }
                        if summary.meters.isEmpty {
                            Text(summary.unlimitedKey == true ? "Key 未设消费上限" : "未返回 Key 限额").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !summary.meters.isEmpty {
                        TimelineView(.everyMinute) { tick in
                            VStack(spacing: 7) {
                                ForEach(summary.meters, id: \.identity) { meter in
                                    QuotaBar(meter: meter, now: tick.date, detailed: editable)
                                }
                            }
                        }
                    }
                    if summary.monthlyRemaining != nil || summary.balance != nil || summary.renewsAt != nil {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) { creditDetails(summary) }
                            VStack(alignment: .leading, spacing: 4) { creditDetails(summary) }
                        }
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    } else if summary.meters.isEmpty && !account.provider.walletProvider {
                        Text("暂无周期用量").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func amount(_ wallet: QuotaWallet) -> some View {
        Text(wallet.amount(wallet.available)).font(.headline).monospacedDigit()
            .foregroundStyle(model.isLow(wallet) ? AppDesign.warning : Color.primary)
            .help("可用余额 · \(wallet.currency)").fixedSize()
    }

    @ViewBuilder private func creditDetails(_ summary: QuotaSummary) -> some View {
        if let remaining = summary.monthlyRemaining {
            HStack(spacing: 4) {
                Text("本月剩余")
                Text(remaining.formatted(.number.precision(.fractionLength(0...4))) + " Credits")
                    .fontWeight(.semibold).foregroundStyle(.primary)
            }
        }
        if let balance = summary.balance {
            Text("充值余额 \(QuotaBar.amount(balance))").help("额外充值余额，不含本月剩余")
        }
        if let end = summary.renewsAt {
            Text("截止 \(end, format: .dateTime.month().day())").help("账期截止 \(end.formatted())")
        }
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
}

private struct QuotaBar: View {
    let meter: QuotaMeter
    let now: Date
    let detailed: Bool

    static func amount(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2))) }

    static func countdown(to date: Date, now: Date) -> String {
        let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
        if minutes <= 0 { return "待刷新" }
        if minutes >= 1440 { return "\(minutes / 1440)天\(minutes % 1440 / 60)时" }
        return minutes >= 60 ? "\(minutes / 60)时\(minutes % 60)分" : "\(minutes)分"
    }

    var body: some View {
        let expired = (meter.resetsAt ?? .distantFuture) <= now
        let value = Int(meter.percent)
        let tint = value >= 95 ? AppDesign.danger : value >= 80 ? AppDesign.warning : AppDesign.brand
        HStack(spacing: 8) {
            Text(meter.title).frame(width: 78, alignment: .leading).help(meter.title)
            GeometryReader { geo in
                Capsule().fill(AppDesign.border.opacity(0.68)).overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: expired ? 0 : geo.size.width * meter.percent / 100)
                }
            }.frame(height: 5)
            Text(expired ? "—" : "\(value)%").fontWeight(.semibold).foregroundStyle(expired ? Color.secondary : tint)
                .frame(width: 40, alignment: .trailing)
            if detailed {
                Group {
                    if !expired, let used = meter.used, let limit = meter.limit {
                        Text("\(Self.amount(used)) / \(Self.amount(limit))")
                    } else { Text("—") }
                }.foregroundStyle(.secondary).frame(width: 112, alignment: .trailing)
            }
            Group {
                if meter.period == .key, let used = meter.used, let limit = meter.limit {
                    Text("剩余 $" + Self.amount(max(0, limit - used)))
                } else if let date = meter.resetsAt {
                    Text(expired ? "待刷新" : Self.countdown(to: date, now: now))
                        .help("重置时间 \(date.formatted())")
                } else { Text("—") }
            }.foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
        }
        .font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
        .accessibilityElement(children: .combine)
    }
}
