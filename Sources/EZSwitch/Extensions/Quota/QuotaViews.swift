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
                    Toggle("显示菜单栏图标及最高已用百分比", isOn: $model.showMenu)
                    Toggle("套餐或 Key 用量达到 80% 和 95% 时通知我", isOn: $model.notify)
                    Toggle("可用余额低于指定金额时通知我", isOn: $model.balanceNotify)
                    if model.balanceNotify {
                        HStack(spacing: 16) {
                            threshold("人民币 ¥", value: $model.cnyThreshold)
                            threshold("美元 US$", value: $model.usdThreshold)
                        }
                    }
                    Picker("自动刷新", selection: $model.interval) {
                        ForEach([5,15,30,60], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                    }.fixedSize()
                }
                .toggleStyle(.checkbox)
                .disabled(!model.enabled)
                Divider()
                HStack {
                    Text("监控供应商").font(.headline)
                    Spacer()
                    QuotaRefresh(model: model)
                }
                if model.accounts.isEmpty {
                    Text("请添加使用官方接口的供应商，例如 DeepSeek、Kimi 或 OpenCode Go。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                QuotaGroups(model: model, accounts: model.accounts, editable: true)
                Text("完整支持需要 Core 2.0.15。MiniMax 需要 M Plan 订阅密钥。Command Code 和 Kimi Coding 的查询接口可能变动。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func threshold(_ label: String, value: Binding<Double>) -> some View {
        HStack(spacing: 5) {
            Text(label)
            TextField(label, value: Binding(get: { value.wrappedValue }, set: {
                if $0.isFinite && $0 >= 0 { value.wrappedValue = $0 }
            }), format: .number.precision(.fractionLength(0...2)))
            .frame(width: 84).textFieldStyle(.roundedBorder)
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
                Image(systemName: "gauge").foregroundStyle(.secondary)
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
                    ScrollView { cards(selected) }
                }.frame(maxHeight: 420)
            }
            Button(action: openSettings) {
                Label("额度监控设置", systemImage: "gearshape").frame(maxWidth: .infinity).padding(.vertical, 3)
            }
            .buttonStyle(.bordered)
        }
        .padding(12).frame(width: 364).background(AppDesign.canvas).tint(AppDesign.brand)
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
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 3)
            ForEach(items) { account in
                let row = QuotaAccountView(model: model, account: account, editable: editable).padding(12)
                if editable {
                    row.background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                } else {
                    row.ezsCardSurface(cornerRadius: AppDesign.Radius.inset)
                }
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
                Text(account.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(account.name)
                Spacer(minLength: 4)
                let label = result?.summary?.plan ?? account.provider.title
                if label != account.name { Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            if selected && model.enabled {
                if let summary = result?.summary {
                    ForEach(summary.wallets ?? [], id: \.currency) { wallet in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("可用余额").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(wallet.amount(wallet.available)).font(.headline)
                                    .foregroundStyle(model.isLow(wallet) ? AppDesign.warning : Color.primary)
                            }
                            if wallet.cash != nil || wallet.bonus != nil {
                                HStack {
                                    if let cash = wallet.cash {
                                        Text((account.provider == .deepSeek ? "充值 " : "现金 ") + wallet.amount(cash))
                                    }
                                    Spacer(minLength: 0)
                                    if let bonus = wallet.bonus {
                                        Text((account.provider == .moonshot ? "代金券 " : "赠金 ") + wallet.amount(bonus))
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                        }.monospacedDigit()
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
                    if let remaining = summary.monthlyRemaining {
                        HStack {
                            Text("本月剩余").foregroundStyle(.secondary)
                            Spacer()
                            Text(remaining.formatted(.number.precision(.fractionLength(0...4))) + " Credits")
                                .fontWeight(.semibold).monospacedDigit()
                        }.font(.callout)
                    }
                    if summary.balance != nil || summary.renewsAt != nil {
                        HStack {
                            if let balance = summary.balance { Text("额外充值余额 \(QuotaBar.amount(balance))") }
                            Spacer(minLength: 2)
                            if let end = summary.renewsAt { Text("账期截止 \(end, format: .dateTime.month().day())") }
                        }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    } else if summary.monthlyRemaining == nil && summary.meters.isEmpty && !account.provider.walletProvider {
                        Text("暂无周期用量").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error = result?.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(AppDesign.warning)
                } else if model.refreshing {
                    Text("正在读取…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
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
        HStack(spacing: 7) {
            Text(meter.title).frame(width: meter.label == nil ? 48 : 84, alignment: .leading).help(meter.title)
            GeometryReader { geo in
                Capsule().fill(AppDesign.hover).overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: expired ? 0 : geo.size.width * meter.percent / 100)
                }
            }.frame(height: 5)
            Text(expired ? "—" : "\(value)%").fontWeight(.semibold).foregroundStyle(expired ? Color.secondary : tint)
                .frame(width: 39, alignment: .trailing)
            if detailed, !expired, let used = meter.used, let limit = meter.limit {
                Text("\(Self.amount(used)) / \(Self.amount(limit))").foregroundStyle(.secondary).frame(minWidth: 80, alignment: .trailing)
            }
            Group {
                if meter.period == .key, let used = meter.used, let limit = meter.limit {
                    Text("剩余 $" + Self.amount(max(0, limit - used)))
                } else if let date = meter.resetsAt {
                    Text(expired ? "待刷新" : Self.countdown(to: date, now: now) + "后重置")
                        .help("重置时间 \(date.formatted())")
                } else { Text("—") }
            }.foregroundStyle(.secondary).frame(width: 106, alignment: .trailing)
        }
        .font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
        .accessibilityElement(children: .combine)
    }
}
