import SwiftUI

/// 请求表的列规格。
///
/// 与用量 / 性能明细一样交给 `TableRowLayout`（权重 + 最小宽度 + 固定列间距）分配宽度：
/// - 数字、状态、协议这类短内容列是**定宽列**（权重 0，锁在「最坏内容 + 少量余量」的宽度），
///   `148,220`、`999 ms`、`1234.5` 这类最长的值也放得下，不会折行或被截成 `148,2…`；
/// - 只有「路由」「上游模型」两个文本列按权重分余量，窄了先收缩，超长靠中间截断兜底；
/// - 列间距固定，不随窗口忽大忽小；多出来的宽度只留在左对齐文本列的右侧，与其他表格一致。
///
/// 宽度由布局按「真实提议宽度」解出，表头与数据行同在一个滚动区里，天然同宽——
/// 不需要事先扣掉卡片内边距，也不怕滚动条吃掉宽度。
/// 所有列常驻，「API 类型」「路由」「上游模型」各自独立成列：靠 `minContentWidth`
/// 约束窗口最小宽度保证放得下，而不是隐藏或挤压列。
enum ActivityColumns {
    /// 表头与数据行共用的卡片内边距。
    static let cardInset: CGFloat = 12
    /// 12 列常驻，窄窗口仍可同时对比两种 TPS。
    static let spacing: CGFloat = 4

    // MARK: 定宽列
    //
    // 宽度 = 最坏内容的实测宽度 + 2~4pt 余量，按 11pt 圆体数字、11pt 胶囊、10pt 徽标实测。
    // `ActivityViewModelTests` 用同一组字体量取最坏内容，列宽不够会直接失败。

    /// 展开箭头 + 进行中圆点。
    static let leading: CGFloat = 20
    /// `23:59:59`（实测 50）。
    static let time: CGFloat = 52
    /// `Responses` 徽标含内边距（实测 65）。
    static let api: CGFloat = 68
    /// `429 已回退` / `↩ 连接失败` 状态胶囊含内边距（实测 72）。
    static let status: CGFloat = 76
    /// 输入 / 输出共用：`148,220`（实测 47）；超过 7 个字符的数字已退化成 `1.2M`。
    static let tokens: CGFloat = 50
    /// `999 ms`（实测 40）、`123.4 s`（实测 41）。
    static let ttft: CGFloat = 44
    /// `59.9 s`（实测 34）、`123:45`（实测 40）。
    static let elapsed: CGFloat = 42
    /// 两行表头的第二行需容纳「不含TTFT」。
    static let tps: CGFloat = 54

    // MARK: 文本列

    static let routeMin: CGFloat = 48
    static let upstreamMin: CGFloat = 80
    /// 路由名常是模型 ID（`claude-sonnet-4-5`），上游模型又有 provider / model 两行，
    /// 两列都容易超长；上游模型名更长，分到约 1.5 倍的余量。
    static let routeWeight: CGFloat = 1
    static let upstreamWeight: CGFloat = 1.5

    /// 状态胶囊、协议徽标的左右内边距（视图与列宽测试共用）。
    static let statusPillInset: CGFloat = 7
    static let badgeInset: CGFloat = 6

    /// 列顺序：展开箭头 / 时间 / API 类型 / 路由 / 上游模型 / 状态 / 输入 / 输出 / TTFT / 耗时 / 两种 TPS。
    /// 表头与数据行的子视图必须与它一一对应。
    static let layout = TableRowLayout(
        minWidths: [leading, time, api, routeMin, upstreamMin, status, tokens, tokens, ttft, elapsed, tps, tps],
        weights: [0, 0, 0, routeWeight, upstreamWeight, 0, 0, 0, 0, 0, 0, 0],
        spacing: spacing)

    /// 放得下全部列所需的最小内容宽度（不含卡片内边距）。窗口再窄就只能裁剪，所以窗口最小宽度要跟着它走。
    static var minContentWidth: CGFloat {
        layout.minWidths.reduce(0, +) + spacing * CGFloat(layout.minWidths.count - 1)
    }

    /// 展开详情的左缩进：对齐「API 类型」列起点（卡片内边距 + 展开箭头列 + 时间列 + 两段间距）。
    static let detailLeading: CGFloat = cardInset + leading + spacing + time + spacing
}

/// 性能列的 help / accessibility 口径说明（表头与数据行共用，避免两处口径漂移）。
enum ActivityPerformanceHelp {
    static let ttft = "从准备本次上游请求到收到首个有效输出，包含建连、上传、上游等待和首段传输。此前的回退等待单独统计。"
    static let tpsExcluding = "TPS（不含 TTFT）= 输出 Token 数 ÷ 首段有效输出到流结束的秒数。上游集中返回时可能偏高。"
    static let tpsIncluding = "TPS（含 TTFT）= 本次尝试输出 tokens × 1000 /（本次尝试 TTFT + 生成时长）；分母覆盖该次尝试的整个响应期。"
    static let validity = "仅成功完成的流式尝试显示最终值；已回退、进行中、非流式、失败或数据不足显示 —。"
}

private extension View {
    /// 表格单元：占满列宽与行高，内容按 `alignment` 对齐（文本靠左、数字靠右），行内垂直居中。
    func activityCell(_ alignment: Alignment) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
}

/// 表头：与请求行同一份列规格。
struct ActivityListHeader: View {
    var body: some View {
        ActivityColumns.layout {
            Color.clear.frame(height: 1)
            Text("时间").lineLimit(1).activityCell(.leading)
            Text("API 类型").lineLimit(1).activityCell(.leading)
            Text("路由").lineLimit(1).activityCell(.leading)
            Text("上游模型").lineLimit(1).activityCell(.leading)
            Text("状态").lineLimit(1).activityCell(.leading)
            Text("输入").lineLimit(1).activityCell(.trailing)
            Text("输出").lineLimit(1).activityCell(.trailing)
            Text("TTFT")
                .lineLimit(1)
                .activityCell(.trailing)
                .help("\(ActivityPerformanceHelp.ttft)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TTFT（首字等待）")
            Text("耗时").lineLimit(1).activityCell(.trailing)
            Text("TPS\n含TTFT")
                .multilineTextAlignment(.trailing)
                .activityCell(.trailing)
                .help("\(ActivityPerformanceHelp.tpsIncluding)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS（含 TTFT）")
            Text("TPS\n不含TTFT")
                .multilineTextAlignment(.trailing)
                .activityCell(.trailing)
                .help("\(ActivityPerformanceHelp.tpsExcluding)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS（不含 TTFT）")
        }
        .font(ActivityTypeScale.cell)
        .foregroundStyle(.secondary)
        .padding(.horizontal, ActivityColumns.cardInset)
        .padding(.vertical, 7)
        .background(AppDesign.inset)
    }
}

/// 一行请求。点击展开详情（缓存 / TTFT / 回退链），点图节点只高亮本行。
/// 展开状态由 `ActivityViewModel.expandedIDs` 持有，避免 `@State`（仅 CLT 环境不支持其宏）。
struct ActivityRequestRow: View {
    let row: ActivityRowModel
    let accent: Color
    let isHighlighted: Bool
    let isExpanded: Bool
    let onToggleExpand: () -> Void

    /// 与 `ActivityFormat` 一致的缺失值占位；缺失值统一淡一档显示。
    private static let missing = "—"

    @StateObject private var hover = HoverState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            summary
            if isExpanded { detail }
        }
        .background(rowBackground)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
    }

    /// 图上高亮优先；没有高亮对象时，悬停给一层极淡的底，帮助扫行且不改变行高。
    private var rowBackground: Color {
        if isHighlighted { return ActivityPalette.active.opacity(0.08) }
        return hover.isHovered ? AppDesign.hover : Color.clear
    }

    private var summary: some View {
        ActivityColumns.layout {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(ActivityTypeScale.microSymbol)
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Circle().fill(row.isActive ? accent : Color.clear).frame(width: 6, height: 6)
            }
            .activityCell(.leading)

            numberCell(ActivityFormat.time(row.startedAt), alignment: .leading)

            protocolBadge
                .activityCell(.leading)

            Text(row.routeName)
                .font(ActivityTypeScale.labelMedium)
                .lineLimit(1).truncationMode(.middle)
                .activityCell(.leading)
                .help(row.routeName)

            upstreamCell

            Text(row.statusText)
                .font(ActivityTypeScale.pill)
                .foregroundStyle(row.tone.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, ActivityColumns.statusPillInset)
                .padding(.vertical, 2)
                .background(row.tone.color.opacity(0.12), in: Capsule())
                .activityCell(.leading)
                .help(statusHelp)

            numberCell(ActivityFormat.tokenCell(row.tokens.input), emphasized: true)
            numberCell(ActivityFormat.tokenCell(row.tokens.output), emphasized: true)

            numberCell(row.ttftText)
                .help("\(ActivityPerformanceHelp.ttft)\n当前：\(row.ttftText)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TTFT（首字等待） \(row.ttftText)")

            numberCell(row.durationText)

            numberCell(row.tpsIncludingTTFTText)
                .help("\(ActivityPerformanceHelp.tpsIncluding)\n当前：\(row.tpsIncludingTTFTText)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS（含 TTFT） \(row.tpsIncludingTTFTText)")
            numberCell(row.tpsExcludingTTFTText)
                .help("\(ActivityPerformanceHelp.tpsExcluding)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS（不含 TTFT） \(row.tpsExcludingTTFTText)")
        }
        .padding(.horizontal, ActivityColumns.cardInset)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.12)) { onToggleExpand() }
        }
    }

    /// 数字单元：全部数字列同一字体（11pt 圆体、逐位等宽），强弱只靠颜色——
    /// token 用主色，时间与性能列用次色，缺失值（「—」）再淡一档，不和有值的数字抢眼。
    /// 数字宁可略微越出列宽，也不折行、不被截成「148,2…」。
    private func numberCell(_ text: String, alignment: Alignment = .trailing,
                            emphasized: Bool = false) -> some View {
        let style: AnyShapeStyle
        if text == Self.missing {
            style = AnyShapeStyle(HierarchicalShapeStyle.tertiary)
        } else {
            style = emphasized
                ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                : AnyShapeStyle(HierarchicalShapeStyle.secondary)
        }
        return Text(text)
            .font(ActivityTypeScale.number).monospacedDigit()
            .foregroundStyle(style)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .activityCell(alignment)
    }

    /// 状态胶囊的悬停说明。多次尝试时在这里补出尝试序号——表格不再单列「尝试」，
    /// 但回退了几次仍然看得到（明细、复制文本里也有）。
    private var statusHelp: String {
        if let progress = row.progressHelp { return progress }
        guard row.attemptCount > 1 else { return row.statusText }
        return "\(row.statusText) · 第 \(row.attemptIndex)/\(row.attemptCount) 次尝试"
    }

    /// 上游模型列：provider 与 model 分两行，长文本尾部截断、悬停可看全称。
    private var upstreamCell: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let provider = row.upstreamProvider, !provider.isEmpty {
                Text(provider)
                    .font(ActivityTypeScale.cell)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let model = row.upstreamModel, !model.isEmpty {
                Text(model)
                    .font(ActivityTypeScale.cell).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if !row.hasUpstream {
                Text("未绑定上游")
                    .font(ActivityTypeScale.cell).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .activityCell(.leading)
        .help(row.identityModelText)
    }

    /// 协议徽标：中性底色 + 次色文字。颜色留给状态胶囊表达成败，
    /// 协议名称本身已经写在字上，不再用四种色相重复编码（Responses / Gemini 还曾同为绿色系）。
    private var protocolBadge: some View {
        Text(row.protocolKind.badgeTitle)
            .font(ActivityTypeScale.badge)
            .foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, ActivityColumns.badgeInset).padding(.vertical, 1)
            .background(AppDesign.inset, in: Capsule())
    }

    private var detail: some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(accent.opacity(0.45))
                .frame(width: 2)

            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(row.detailLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(ActivityTypeScale.label)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let timing = row.ttftBreakdown {
                    TTFTBreakdownView(timing: timing)
                        .padding(.vertical, 6)
                }
                Text(row.detailFooterText)
                    .font(ActivityTypeScale.cell).foregroundStyle(.tertiary)
                    .padding(.top, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 2)
        .padding(.bottom, 10)
        .padding(.leading, ActivityColumns.detailLeading)
        .padding(.trailing, ActivityColumns.cardInset)
        .textSelection(.enabled)
    }
}
