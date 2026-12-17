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
    /// 两行表头的第二行需容纳「(含TTFT)」。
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
    static let ttft = "从准备本次上游请求到收到首个有效输出，包含建连、上传、上游等待和首段传输。此前的自动切换等待单独统计。"
    static let tpsExcluding = "TPS = 输出 Token 数 ÷ 生成时长（秒）。从首个有效输出计时到流结束，上游集中返回时数值可能偏高。"
    static let tpsIncluding = "TPS(含TTFT) = 输出 Token 数 ÷（TTFT + 生成时长），时间均以秒计。"
    static let validity = "仅成功完成的流式尝试显示最终值；已切换、进行中、非流式、失败或数据不足显示 —。"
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
            Text("路由 ID").lineLimit(1).activityCell(.leading)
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
            Text("TPS\n(含TTFT)")
                .multilineTextAlignment(.trailing)
                .activityCell(.trailing)
                .help("\(ActivityPerformanceHelp.tpsIncluding)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS(含TTFT)")
            Text("TPS")
                .multilineTextAlignment(.trailing)
                .activityCell(.trailing)
                .help("\(ActivityPerformanceHelp.tpsExcluding)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS")
        }
        .font(ActivityTypeScale.cell)
        .foregroundStyle(.secondary)
        .padding(.horizontal, ActivityColumns.cardInset)
        .padding(.vertical, 7)
        // 表头是一条下沉的冷灰带；必须不透明，滚动的行才不会从它下面透出来。
        .background(ActivityTheme.well)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            summary
            if isExpanded { detail }
        }
        .background(rowBackground)
        // 行状态轨：2pt 贴左边缘，不占布局宽度，也不改变行高。
        .overlay(alignment: .leading) { stateRail }
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
    }

    /// 图上高亮优先；其次悬停给一层极淡的底，最后是最终失败行的淡玫瑰底。都不改变行高。
    private var rowBackground: Color {
        if isHighlighted { return ActivityTheme.brand.opacity(0.07) }
        if hover.isHovered { return ActivityTheme.hover }
        return row.phase == .failed ? ActivityTheme.danger.opacity(0.05) : Color.clear
    }

    /// 左缘状态轨：高亮为钴蓝；异常（失败 / 回退 / 停顿 / 慢请求）取各自的语义色；
    /// 正常进行中沿用该请求在流向图里的识别色；正常结束的行没有状态轨，成功不制造噪音。
    private var stateRail: some View {
        Rectangle()
            .fill(railColor ?? Color.clear)
            .frame(width: 2)
    }

    private var railColor: Color? {
        if isHighlighted { return ActivityTheme.brand }
        switch row.emphasis {
        case .alert: return statusTone
        case .live: return accent
        case .quiet: return nil
        }
    }

    private var statusTone: Color { ActivityTheme.color(for: row.tone) }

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

            statusCell
                .activityCell(.leading)
                .help(statusHelp)

            numberCell(ActivityFormat.tokenCell(row.tokens.input), emphasized: true)
            numberCell(ActivityFormat.tokenCell(row.tokens.output), emphasized: true)

            // 首字等待达到慢请求阈值的行，TTFT 数字转琥珀；其余保持次色。
            numberCell(row.ttftText, tint: ActivityFilter.slow.includes(row) ? ActivityTheme.warning : nil)
                .help("\(ActivityPerformanceHelp.ttft)\n当前：\(row.ttftText)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TTFT（首字等待） \(row.ttftText)")

            numberCell(row.durationText)

            // 两列 TPS 与耗时同为次色：有效值是常态，不再给成功行单独着色，颜色留给异常。
            numberCell(row.tpsIncludingTTFTText)
                .help("\(ActivityPerformanceHelp.tpsIncluding)\n当前：\(row.tpsIncludingTTFTText)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS(含TTFT) \(row.tpsIncludingTTFTText)")
            numberCell(row.tpsExcludingTTFTText)
                .help("\(ActivityPerformanceHelp.tpsExcluding)\n当前：\(row.tpsExcludingTTFTText)\n\(ActivityPerformanceHelp.validity)")
                .accessibilityLabel("TPS \(row.tpsExcludingTTFTText)")
        }
        .padding(.horizontal, ActivityColumns.cardInset)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) { onToggleExpand() }
        }
    }

    /// 状态单元：异常强调、成功降噪。三档共用同样的左右内边距，文字左缘在各行对齐，宽度口径不变：
    /// - 异常（失败 / 回退 / 停顿 / 慢请求）：语义色胶囊（11% 淡底 + 0.5pt 同色细边）；
    /// - 进行中的正常阶段：语义色纯文字；
    /// - 正常结束（成功 / 取消）：次要色纯文字，没有胶囊、对勾或底色。
    @ViewBuilder
    private var statusCell: some View {
        switch row.emphasis {
        case .alert:
            statusLabel(weight: .medium, color: statusTone)
                .background(statusTone.opacity(0.11), in: Capsule())
                .overlay(Capsule().strokeBorder(statusTone.opacity(0.24), lineWidth: 0.5))
        case .live:
            statusLabel(weight: .medium, color: statusTone)
        case .quiet:
            statusLabel(weight: .regular, color: Color.secondary)
        }
    }

    private func statusLabel(weight: Font.Weight, color: Color) -> some View {
        Text(row.displayStatusText)
            .font(.system(size: 11, weight: weight))
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, ActivityColumns.statusPillInset)
            .padding(.vertical, 2)
    }

    /// 数字单元：全部数字列同一字体（11pt 圆体、逐位等宽），强弱只靠颜色——
    /// token 用主色，时间与性能列用次色；无值（「—」）最淡，明确的零（「0」）用次要色，二者可分。
    /// `tint` 只给有值的单元换色（目前只有琥珀的慢 TTFT）。
    /// 数字宁可略微越出列宽，也不折行、不被截成「148,2…」。
    private func numberCell(_ text: String, alignment: Alignment = .trailing,
                            emphasized: Bool = false, tint: Color? = nil) -> some View {
        let style: AnyShapeStyle
        if text == Self.missing {
            style = AnyShapeStyle(HierarchicalShapeStyle.tertiary)
        } else if text == "0" {
            style = AnyShapeStyle(HierarchicalShapeStyle.secondary)
        } else if let tint {
            style = AnyShapeStyle(tint)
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
        guard row.attemptCount > 1 else { return row.displayStatusText }
        return "\(row.displayStatusText) · 第 \(row.attemptIndex)/\(row.attemptCount) 次尝试"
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
                // 无值：与「—」同一档的最淡色。
                Text("未绑定上游")
                    .font(ActivityTypeScale.cell).foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .activityCell(.leading)
        .help(row.identityModelText)
    }

    /// 协议徽标：中性底色 + 次色文字 + 0.5pt 细边。颜色留给状态胶囊表达成败，
    /// 协议名称本身已经写在字上，不再用四种色相重复编码（Responses / Gemini 还曾同为绿色系）。
    private var protocolBadge: some View {
        Text(row.protocolKind.badgeTitle)
            .font(ActivityTypeScale.badge)
            .foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, ActivityColumns.badgeInset).padding(.vertical, 1)
            .background(ActivityTheme.well, in: Capsule())
            .overlay(Capsule().strokeBorder(ActivityTheme.hairline, lineWidth: 0.5))
    }

    // MARK: 展开详情

    /// 详情文本按性质分成四类块，长文本各自按合适的方式折行，而不是全部堆成同样的整段：
    /// - `headline`：首句结论，整句折行；异常请求用语义色；
    /// - `attempts`：回退链，每次尝试单独一行（序号 + 描述），结论另起一行，不再是一条超长的「A → B → C」；
    /// - `segments`：「A · B · C」并列短语（缓存 / 推理 / 首字 / 请求形状等），以短语为单位折行，
    ///   窄了整段换到下一行，不会在短语中间断开；
    /// - `note`：其余说明句，整句折行。
    /// 数据与顺序与 `detailLines` 完全一致，只是版式不同。
    private enum DetailBlock {
        case headline(String)
        case attempts(conclusion: String?)
        case segments([String])
        case note(String)
    }

    private var detailBlocks: [DetailBlock] {
        var blocks: [DetailBlock] = []
        for (index, line) in row.detailLines.enumerated() {
            if index == 0 {
                if let chain = row.attemptChainText, line.hasPrefix(chain) {
                    let rest = String(line.dropFirst(chain.count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "；; "))
                    blocks.append(.attempts(conclusion: rest.isEmpty ? nil : rest))
                } else {
                    blocks.append(.headline(line))
                }
            } else if line.contains(" · ") {
                blocks.append(.segments(line.components(separatedBy: " · ")))
            } else {
                blocks.append(.note(line))
            }
        }
        return blocks
    }

    /// 展开详情：收进一块下沉的冷灰面板，左缘引导线：异常取状态语义色，其余用该请求的识别色（与流向图连线同色）。
    private var detail: some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(row.emphasis == .alert ? statusTone.opacity(0.8) : accent.opacity(0.5))
                .frame(width: 2)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(detailBlocks.enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
                if let timing = row.ttftBreakdown {
                    TTFTBreakdownView(timing: timing)
                        .padding(.vertical, 4)
                }
                ActivityFlowLayout(horizontalSpacing: 12, verticalSpacing: 2) {
                    ForEach(Array(row.detailFooterText.components(separatedBy: " · ").enumerated()),
                            id: \.offset) { _, part in
                        Text(part)
                            .font(ActivityTypeScale.cell)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(ActivityTheme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.top, 2)
        .padding(.bottom, 8)
        .padding(.leading, ActivityColumns.detailLeading)
        .padding(.trailing, ActivityColumns.cardInset)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: DetailBlock) -> some View {
        switch block {
        case .headline(let text):
            Text(text)
                .font(ActivityTypeScale.label)
                .foregroundStyle(row.emphasis == .alert ? statusTone : Color.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        case .attempts(let conclusion):
            attemptList(conclusion: conclusion)
        case .segments(let parts):
            ActivityFlowLayout(horizontalSpacing: 14, verticalSpacing: 3) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Text(part)
                        .font(ActivityTypeScale.label)
                        .foregroundStyle(.secondary)
                }
            }
        case .note(let text):
            Text(text)
                .font(ActivityTypeScale.label)
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 回退链：每次尝试一行，序号列右对齐；失败的尝试序号用琥珀色，成功与进行中保持淡色。
    private func attemptList(conclusion: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(row.attempts) { attempt in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(attempt.attempt)")
                        .font(ActivityTypeScale.cell)
                        .monospacedDigit()
                        .foregroundStyle(attempt.outcome.isFailure ? ActivityTheme.warning : Color.secondary.opacity(0.7))
                        .frame(width: 14, alignment: .trailing)
                    Text(attempt.chainPhrase)
                        .font(ActivityTypeScale.label)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let conclusion {
                Text(conclusion)
                    .font(ActivityTypeScale.label)
                    .foregroundStyle(row.emphasis == .alert ? statusTone : Color.secondary)
                    .padding(.leading, 20)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 并列短语的流式布局：一行放得下就横排，放不下就整个短语换到下一行；
/// 单个短语本身比一行还长时，限制到整行宽度，由它自己在内部折行。
/// 用自定义 `Layout` 而不是 `LazyVGrid`：短语宽度各不相同，网格会把它们撑成等宽列。
private struct ActivityFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(maxWidth: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, result.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let width = min(natural.width, maxWidth)
            let height = width < natural.width
                ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
                : natural.height
            if x > 0, x + width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: width, height: height))
            usedWidth = max(usedWidth, x + width)
            x += width + horizontalSpacing
            rowHeight = max(rowHeight, height)
        }
        return (frames, CGSize(width: usedWidth, height: frames.isEmpty ? 0 : y + rowHeight))
    }
}
