import SwiftUI
import AppKit
import Charts

// MARK: - 用量 / 性能页共用样式

/// 悬停状态的轻量盒。
/// 该工程的 CLI 工具链下 SwiftUI 的 `@State` 宏不可用，所以统一用 `ObservableObject` + `@StateObject`。
final class HoverState: ObservableObject {
    @Published var isHovered = false
}

/// 图表悬停的柱（以柱起点日期标识）。只在值变化时才发布，鼠标在同一根柱内移动不会重绘图表。
final class ChartHoverState: ObservableObject {
    @Published private(set) var date: Date?

    func update(_ newValue: Date?) {
        if date != newValue { date = newValue }
    }
}

/// 卡片与表格行的统一尺寸，集中在一处避免两页各自漂移。
/// 数值直接取自设计令牌，页面不要再写第二套圆角字面量。
enum UsageCardMetrics {
    static let cardCornerRadius: CGFloat = AppDesign.Radius.card
    static let tileCornerRadius: CGFloat = AppDesign.Radius.inset
    static let rowCornerRadius: CGFloat = AppDesign.Radius.row
    static let bannerCornerRadius: CGFloat = AppDesign.Radius.inset
    /// 明细表行与表头的水平内缩：表头底色带与悬停底色都落在这一圈内，列宽两处一致。
    static let tableInset: CGFloat = 10
    /// 总览指标块的水平内边距；折行后的横向分隔线按它内缩，与指标文字左缘对齐。
    static let tilePadding: CGFloat = 16
    /// 页面内卡片之间的纵向间距：比全局区块间距更紧，一屏能多放一张卡。
    static let sectionSpacing: CGFloat = 12
    /// 卡片内边距：用量 / 性能页的卡片比全局默认更紧凑。
    static let cardPadding: CGFloat = 14
}

// MARK: - 调色

/// 用量 / 性能页专属色板：冷灰画布 + 钴蓝 / 青绿两条数据色。
///
/// 钴蓝（输入、请求数、主指标）与青绿（输出、TPS）直接取 `AppDesign` 的图表令牌，
/// 这里只补页面画布与图表发丝线等中性色；全部为浅 / 深成对的动态色。
/// 若 `AppDesign` 日后收编这几档中性色，把对应常量改成转发即可，页面无需改动。
enum UsagePalette {
    /// 页面画布：浅色为冷灰，深色为石墨。白色 / 石墨卡片（`AppDesign.surface`）在其上高一档。
    static let canvas: Color = AppDesign.canvas
    /// 钴蓝：输入序列、请求数序列。
    static let cobalt: Color = AppDesign.chartInput
    /// 品牌钴蓝：主指标数值与选中态，比序列色略深，保证大字对比度。
    static let cobaltStrong: Color = AppDesign.brand
    /// 青绿：输出序列、吞吐类指标。
    static let teal: Color = AppDesign.chartOutput
    /// 石板灰：中性阶段与不带序列含义的指标标记。
    static let slate: Color = usageDynamicColor(light: 0x8791A3, dark: 0x7E889A)
    /// 图表网格 / 基线：比卡片描边更淡的发丝线。
    static let gridLine: Color = usageDynamicColor(light: 0xE7EAF0, dark: 0x2E3138)
    /// 比例条与进度条的底轨。
    static let track: Color = usageDynamicColor(light: 0xE9ECF2, dark: 0x33363D)
    /// 缺失值（—）的数字色：比次要文字再淡一档，空态一眼可辨又不抢眼。
    static let missing: Color = Color.secondary.opacity(0.55)
}

/// 0xRRGGBB → 随系统外观解析的 sRGB 动态色（与 `AppDesign` 内部实现同口径）。
private func usageDynamicColor(light: UInt32, dark: UInt32) -> Color {
    let resolved = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rgb = isDark ? dark : light
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                       green: CGFloat((rgb >> 8) & 0xFF) / 255,
                       blue: CGFloat(rgb & 0xFF) / 255,
                       alpha: 1)
    }
    return Color(nsColor: resolved)
}

// MARK: - 卡片 / 图表修饰

extension View {
    /// 轻量卡片：统一表面色、细描边、统一内边距，右边缘留白。
    /// `padding` 默认 16，活动页的流向图卡片可传更紧凑的 12。
    /// 生产实现只有 `CardSurfaceModifier` 一处；这里不裁剪内容，原生表格的绘制余量不受影响。
    func cardSurface(padding: CGFloat = AppDesign.Space.card) -> some View {
        modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.card,
                                     padding: padding,
                                     clipsContent: false,
                                     trailingInset: 2))
    }

    /// 图表坐标轴：左侧 compact 数值 + 发丝网格，底部按天或按小时刻度。
    /// 不画轴线与刻度，数值标签统一用 caption2 次要色，图表读起来更轻。
    func statsChartAxes(isHourly: Bool, dates: [Date]) -> some View {
        self
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(UsagePalette.gridLine)
                    AxisValueLabel {
                        Text(statsAxisCompactText(value))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: dates) { value in
                    AxisValueLabel {
                        if let date = value.as(Date.self) {
                            Text(isHourly ? UsageFormat.axisHour(date) : UsageFormat.axisDay(date))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
    }

    /// 图表交互层：鼠标悬停回报所在的柱（读数用），点击回报点击处的日期（选柱用）。
    /// 点在绘图区之外时回调 `nil`，由页面决定是否清除选择。
    ///
    /// 悬停读数以浮动小卡片贴在所悬停的柱旁（柱在左半区时卡片在右侧，反之在左侧），
    /// 不占用图表上方的固定行，悬停进出时图表也不会上下跳动；浮层不接收鼠标事件，不会抢走悬停。
    func statsChartInteraction(points: [UsageDay],
                               unit: Calendar.Component,
                               hover: ChartHoverState,
                               readout: ChartReadout?,
                               onTap: @escaping (Date?) -> Void) -> some View {
        chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = geometry[proxy.plotAreaFrame]
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let date = StatsChartHit.date(at: location, proxy: proxy, geometry: geometry)
                            let point = date.flatMap { UsageChartSelection.point(at: $0, points: points, unit: unit) }
                            hover.update(point?.date)
                        case .ended:
                            hover.update(nil)
                        }
                    }
                    .onTapGesture { location in
                        onTap(StatsChartHit.date(at: location, proxy: proxy, geometry: geometry))
                    }
                    // 用 overlay 而不是 ZStack：浮卡的对齐线偏移不会参与容器尺寸计算，
                    // 绘图区的命中范围不会因为卡片宽度而被推移。
                    .overlay(alignment: .topLeading) {
                        if let readout = readout,
                           let hovered = hover.date,
                           let center = StatsChartHit.barCenterX(of: hovered, unit: unit, proxy: proxy, plot: plot) {
                            let onRight = center <= plot.midX
                            ChartHoverCard(readout: readout)
                                .alignmentGuide(.leading) { dimensions in
                                    onRight ? -(center + 14) : dimensions.width - (center - 14)
                                }
                                .alignmentGuide(.top) { _ in -(plot.minY + 4) }
                        }
                    }
            }
        }
    }

    /// 页头状态胶囊：着色 10% 底 + 0.5pt 同色描边。选中态传品牌钴蓝，加载传中性色，失败传警告色。
    func statusChip(tint: Color) -> some View {
        self
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(tint.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 0.5))
    }
}

/// Y 轴标签文本：Int / Double 两种刻度都按 compact 写法；非有限值不显示，避免 `Int(_:)` 陷阱。
private func statsAxisCompactText(_ value: AxisValue) -> String {
    if let number = value.as(Int.self) { return UsageFormat.compact(number) }
    if let number = value.as(Double.self), number.isFinite, abs(number) < 1e15 {
        return UsageFormat.compact(Int(number.rounded()))
    }
    return ""
}

/// 把图表覆盖层内的坐标换算成日期：不在绘图区内返回 `nil`。
enum StatsChartHit {
    static func date(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> Date? {
        let plot = geometry[proxy.plotAreaFrame]
        guard plot.contains(location) else { return nil }
        let date: Date? = proxy.value(atX: location.x - plot.minX)
        return date
    }

    /// 某根柱（以起点日期标识）在覆盖层坐标系里的水平中心；取不到位置时返回 `nil`。
    /// 柱宽取下一个粒度起点与本柱起点的距离，所以天 / 小时两种粒度都适用。
    static func barCenterX(of date: Date,
                           unit: Calendar.Component,
                           proxy: ChartProxy,
                           plot: CGRect,
                           calendar: Calendar = .current) -> CGFloat? {
        guard let start: CGFloat = proxy.position(forX: date) else { return nil }
        let next: Date? = calendar.date(byAdding: unit, value: 1, to: date)
        let end: CGFloat = next.flatMap { (value: Date) -> CGFloat? in proxy.position(forX: value) } ?? start
        guard start.isFinite, end.isFinite else { return nil }
        return plot.minX + (start + end) / 2
    }
}

// MARK: - 图表卡片

/// 图例条目：序列色 + 名称。
struct ChartLegendEntry: Identifiable {
    let label: String
    let color: Color
    var id: String { label }
}

/// 悬停读数的单项。
struct ChartReadoutValue: Identifiable {
    let label: String
    let value: String
    let color: Color
    var id: String { label }
}

/// 悬停读数：时段 + 各序列数值（精确值）。
struct ChartReadout {
    let heading: String
    let values: [ChartReadoutValue]
}

/// 悬停时贴在柱旁的浮动读数卡：时段标题 + 各序列色点、名称与精确数值（右对齐）。
/// 纯展示，不接收鼠标事件；外观与卡片表面同源（`AppDesign.surface` + 细描边 + 轻投影）。
struct ChartHoverCard: View {
    let readout: ChartReadout

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
        return Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
            GridRow {
                Text(readout.heading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .gridCellColumns(3)
            }
            ForEach(readout.values) { item in
                GridRow {
                    Circle().fill(item.color).frame(width: 6, height: 6)
                    Text(item.label).foregroundStyle(.secondary)
                    Text(item.value)
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .gridColumnAlignment(.trailing)
                }
            }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppDesign.surface, in: shape)
        .overlay(shape.strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// 图表卡片外壳：标题 + 图例一行，下面直接是图。
/// 悬停读数由图表的交互层以浮动卡片呈现（见 `statsChartInteraction`），操作提示收进 tooltip，
/// 卡片内不再常驻读数行或教学文字，悬停进出时图表也不会上下跳动。
struct StatsChartCard<Plot: View>: View {
    let title: String
    let legend: [ChartLegendEntry]
    let hint: String
    let height: CGFloat
    private let plot: Plot

    init(title: String,
         legend: [ChartLegendEntry],
         hint: String,
         height: CGFloat = 164,
         @ViewBuilder plot: () -> Plot) {
        self.title = title
        self.legend = legend
        self.hint = hint
        self.height = height
        self.plot = plot()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).font(.headline)
                Spacer(minLength: 8)
                legendRow
            }
            plot
                .frame(height: height)
                .help(hint)
        }
        .cardSurface(padding: UsageCardMetrics.cardPadding)
    }

    private var legendRow: some View {
        HStack(spacing: 12) {
            ForEach(legend) { entry in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(entry.color)
                        .frame(width: 8, height: 8)
                    Text(entry.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 指标块

/// 顶部总览的单个指标：标题（带序列色点）/ 主值 / 比例条槽 / 说明，用量页与性能页共用同一组字号与间距。
/// 指标之间只用发丝分隔线，不再给每个指标套内嵌底色块，避免卡片里出现“框中框”。
/// `primary` 用于一个页面里唯一的主指标：数值放大并交给品牌钴蓝，其余指标保持中性。
///
/// 数字区预留主字号的高度，比例条槽（3pt）对所有指标一律保留，
/// 主次指标共用基线、间距和内边距，避免同排指标高低不齐。
struct StatTile: View {
    let title: String
    let value: String
    let caption: String
    let help: String
    var primary: Bool = false
    /// 标题前的色点：与图表序列同色，建立“指标 ↔ 图例”的对应；nil 不画。
    var accent: Color? = nil
    /// 0...1 的比例条（缓存命中率、失败率）；nil 时只占位不画。
    var meter: Double? = nil
    var meterTint: Color = UsagePalette.teal

    /// 主数值字体；同时充当所有指标数字区的高度标尺。
    private static let primaryValueFont = Font.system(size: 27, weight: .semibold, design: .rounded)
    /// 次数值字体。
    private static let secondaryValueFont = Font.system(size: 23, weight: .semibold, design: .rounded)
    /// 数值单位（ms / s / %）：小一档、次要色，基线与数值对齐。
    private static let unitFont = Font.system(.callout, design: .rounded).weight(.medium)
    /// 行间距对主/次指标一致，否则标题与说明的基线会各差 1pt。
    private static let lineSpacing: CGFloat = 4
    /// 内边距对主/次指标一致，否则标题起点上下差 2pt。
    private static let horizontalPadding: CGFloat = UsageCardMetrics.tilePadding
    private static let verticalPadding: CGFloat = 11

    private var valueFont: Font {
        primary ? Self.primaryValueFont : Self.secondaryValueFont
    }

    private var isMissing: Bool { value == "—" }

    private var valueColor: Color {
        if isMissing { return UsagePalette.missing }
        return primary ? UsagePalette.cobaltStrong : Color.primary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.lineSpacing) {
            titleRow
            numberSlot
            meterSlot
            // 说明行恒占一行高度（空说明用空格占位），同排指标不会因为某一块没有说明而高低不齐。
            Text(caption.isEmpty ? " " : caption)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, Self.verticalPadding)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private var titleRow: some View {
        HStack(spacing: 6) {
            if let accent = accent {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
        }
    }

    /// 数字区公共槽位：一个不可见的大号数字定出高度，实际数值按首行基线与它对齐。
    /// 槽位宽度仍由实际数值决定（`ZStack` 取两者较大值），长数值照常按可用宽度缩放。
    private var numberSlot: some View {
        ZStack(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
            Text("0")
                .font(Self.primaryValueFont)
                .monospacedDigit()
                .hidden()
                .accessibilityHidden(true)
            valueRow
        }
    }

    private var valueRow: some View {
        let parts = Self.split(value)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(parts.head)
                .font(valueFont)
                .foregroundStyle(valueColor)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let unit = parts.unit {
                Text(unit)
                    .font(Self.unitFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var meterSlot: some View {
        if let meter = meter, meter.isFinite {
            StatsMeterBar(fraction: meter, tint: meterTint)
        } else {
            Color.clear.frame(height: 3)
        }
    }

    /// 把「123 ms」「1.20 s」拆成数值与单位，「38.2%」拆出百分号；其余（含 k / M / B 后缀）原样。
    static func split(_ value: String) -> (head: String, unit: String?) {
        if let space = value.lastIndex(of: " ") {
            let head = String(value[..<space])
            let unit = String(value[value.index(after: space)...])
            if !head.isEmpty, !unit.isEmpty { return (head, unit) }
        }
        if value.count > 1, value.hasSuffix("%") {
            return (String(value.dropLast()), "%")
        }
        return (value, nil)
    }
}

/// 指标之间的发丝分隔线：同排指标之间用竖线，折行后的两排之间用横线。
/// 两种都向内缩进，不顶到卡片边缘。
struct MetricDivider: View {
    var vertical = true

    var body: some View {
        if vertical {
            Divider().padding(.vertical, 10)
        } else {
            Divider().padding(.horizontal, UsageCardMetrics.tilePadding)
        }
    }
}

/// 指标块内的 3pt 比例条：圆角底轨 + 圆角填充，比例夹在 0...1。
struct StatsMeterBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(UsagePalette.track)
                if clamped > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(3, geometry.size.width * CGFloat(clamped)))
                }
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// 明细表名称列下方的细比例条：按分段着色，整体不超过轨道，圆角裁切。
/// 比例以全表最大值为 1，所以同一张表里的条长可以横向比较。
struct ShareBar: View {
    struct Segment {
        let fraction: Double
        let color: Color
    }

    let segments: [Segment]

    var body: some View {
        let total = segments.reduce(0.0) { $0 + max($1.fraction, 0) }
        let normalizer = total > 1 ? total : 1
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(UsagePalette.track)
                HStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        Rectangle()
                            .fill(segment.color)
                            .frame(width: geometry.size.width * CGFloat(max(segment.fraction, 0) / normalizer))
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

// MARK: - 表格行 / 列头

/// 明细行悬停底色：只换背景不改变行高与列宽，保证表格逐列对齐。
struct HoverableTableRow<Content: View>: View {
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let content: Content

    @StateObject private var hover = HoverState()

    init(horizontalPadding: CGFloat = 0,
         verticalPadding: CGFloat = 0,
         @ViewBuilder content: () -> Content) {
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                hover.isHovered ? AppDesign.hover.opacity(0.55) : Color.clear,
                in: RoundedRectangle(cornerRadius: UsageCardMetrics.rowCornerRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: UsageCardMetrics.rowCornerRadius, style: .continuous))
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { hover.isHovered = hovering }
            }
    }
}

/// 明细表的数值单元：圆角等宽数字、右对齐、tooltip 给精确值。
///
/// 无值与零值分两档弱化：无值（「—」）最淡，表示没有数据；明确的零（`isZero`）用次要色，
/// 表示「有数据、结果为零」，两者一眼可分，也都不与有值的数字抢眼。
/// `tint` 只用于需要语义强调的列（例如较高的失败率），默认主文字色。
struct StatsNumberCell: View {
    let text: String
    let help: String
    var tint: Color? = nil
    var isZero: Bool = false

    private var foreground: Color {
        if text == "—" { return UsagePalette.missing }
        if isZero { return Color.secondary }
        return tint ?? Color.primary
    }

    var body: some View {
        Text(text)
            .font(.system(.callout, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(help)
    }
}

/// 可排序列头：保持文字/箭头的对齐规则不变，悬停时显示淡淡的双向箭头，
/// 当前排序列使用加粗的单向箭头，并把列名提到主文字色。箭头始终占同宽空间，显隐不会让文字横向跳动。
struct SortHeaderLabel: View {
    let title: String
    let leading: Bool
    let isActive: Bool
    let ascending: Bool

    @StateObject private var hover = HoverState()

    private var arrowName: String {
        if isActive { return ascending ? "chevron.up" : "chevron.down" }
        return "chevron.up.chevron.down"
    }

    private var arrowOpacity: Double {
        if isActive { return 1 }
        return hover.isHovered ? 0.35 : 0
    }

    var body: some View {
        HStack(spacing: 4) {
            if leading {
                text
                arrow
            } else {
                arrow
                text
            }
        }
        .frame(maxWidth: .infinity, alignment: leading ? .leading : .trailing)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: UsageCardMetrics.rowCornerRadius, style: .continuous)
                .fill(hover.isHovered ? AppDesign.hover.opacity(0.7) : Color.clear)
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
    }

    private var text: some View {
        Text(title)
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .allowsTightening(true)
    }

    private var arrow: some View {
        Image(systemName: arrowName)
            .font(.system(size: 8, weight: isActive ? .bold : .semibold))
            .foregroundStyle(isActive ? AppDesign.brand : Color.primary)
            .opacity(arrowOpacity)
            .frame(width: 12)
            .accessibilityHidden(true)
    }
}

// MARK: - 提示条

/// 统一的提示 / 警告横幅：连续圆角、0.5pt 同色细描边，图标着语义色、正文保持次要文字色，
/// 用量页与性能页共用同一套观感。
struct StatusBanner: View {
    enum Tone {
        case warning
        case info
    }

    let tone: Tone
    let systemImage: String
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(message)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tint.opacity(0.08),
            in: RoundedRectangle(cornerRadius: UsageCardMetrics.bannerCornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: UsageCardMetrics.bannerCornerRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }

    private var tint: Color {
        switch tone {
        case .warning: return AppDesign.warning
        case .info: return UsagePalette.slate
        }
    }
}

// MARK: - 空 / 错误状态

/// 用量 / 性能页的整页状态：直接铺在画布上的紧凑一块，不再套卡片，也没有装饰插画。
/// 空态是一枚淡色符号 + 一行标题（说明可省略）；错误态符号换成警告色。
/// 需要就地操作（例如重试）时通过 `actions` 追加。
enum UsagePageStateKind {
    case empty
    case error
}

struct UsagePageState<Actions: View>: View {
    let kind: UsagePageStateKind
    let title: String
    let detail: String
    let symbol: String
    private let actions: Actions

    init(kind: UsagePageStateKind,
         title: String,
         detail: String,
         symbol: String,
         @ViewBuilder actions: () -> Actions) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 8) {
            badge
            Text(title)
                .font(.callout.weight(.semibold))
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
            }
            actions
        }
        .padding(.horizontal, AppDesign.Space.page)
        .padding(.top, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
    }

    /// 符号徽章：空态是卡片色圆底 + 细描边，错误态是警告色 10% 底。
    @ViewBuilder
    private var badge: some View {
        switch kind {
        case .empty:
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 38, height: 38)
                .background(AppDesign.surface, in: Circle())
                .overlay(Circle().strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
                .accessibilityHidden(true)
        case .error:
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(AppDesign.warning)
                .frame(width: 38, height: 38)
                .background(AppDesign.warning.opacity(0.10), in: Circle())
                .accessibilityHidden(true)
        }
    }
}

extension UsagePageState where Actions == EmptyView {
    init(kind: UsagePageStateKind, title: String, detail: String, symbol: String) {
        self.init(kind: kind, title: title, detail: detail, symbol: symbol, actions: { EmptyView() })
    }
}

/// 表格行布局：按权重把可用宽度分给各列，并给每列一个最小宽度兜底。
/// 表头与数据行使用同一份规格（相同权重/最小宽度/间距），所以逐列严格对齐；
/// 名称列权重高、占剩余宽度的大头，数值列按各自权重铺开，避免全挤在右侧。
///
/// 分配规则：先按权重分（扣除列间距），低于最小宽度的列锁定为最小宽度，
/// 剩余空间在未锁定的列间按权重再分一轮；多轮后仍不够时保持最小宽度（由外层裁剪）。
struct TableRowLayout: Layout {
    var minWidths: [CGFloat]
    var weights: [CGFloat]
    var spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? 0
        let widths = resolvedWidths(total: total, count: subviews.count)
        var height: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let fit = subview.sizeThatFits(ProposedViewSize(width: widths[index], height: nil))
            height = max(height, fit.height)
        }
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = resolvedWidths(total: bounds.width, count: subviews.count)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: x, y: bounds.minY),
                          proposal: ProposedViewSize(width: widths[index], height: bounds.height))
            x += widths[index] + spacing
        }
    }

    /// 解出每列宽度。权重为 0 的列锁在最小宽度（定宽列）；对测试开放，便于直接断言列宽。
    func resolvedWidths(total: CGFloat, count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let available = max(0, total - spacing * CGFloat(count - 1))
        var widths = [CGFloat](repeating: 0, count: count)
        var locked = [Bool](repeating: false, count: count)
        let weightAt = { (index: Int) in index < self.weights.count ? self.weights[index] : 0 }
        let minAt = { (index: Int) in index < self.minWidths.count ? self.minWidths[index] : 0 }

        // 多轮：把分不到最小宽度的列锁到最小宽度，其余列重新按权重分配剩余空间。
        for _ in 0..<count {
            let used = (0..<count).reduce(CGFloat(0)) { $0 + (locked[$1] ? widths[$1] : 0) }
            let freeWeight = (0..<count).filter { !locked[$0] }.reduce(CGFloat(0)) { $0 + weightAt($1) }
            if freeWeight <= 0 { break }
            var changed = false
            for index in 0..<count where !locked[index] {
                let share = (available - used) * weightAt(index) / freeWeight
                if share < minAt(index) {
                    widths[index] = minAt(index)
                    locked[index] = true
                    changed = true
                }
            }
            if !changed {
                for index in 0..<count where !locked[index] {
                    widths[index] = (available - used) * weightAt(index) / freeWeight
                }
                break
            }
        }
        return widths
    }
}

extension TableRowLayout {
    /// 用量明细：名称列 3 份，四个数值列各 1 份。
    static let statsDetail = TableRowLayout(minWidths: [120, 96, 112, 112, 72],
                                            weights: [3, 1, 1, 1, 1],
                                            spacing: 12)

    /// 为建连和上传占比留出一列，保持原有的最小总宽度。
    static let performanceDetail = TableRowLayout(minWidths: [120, 62, 78, 80, 100, 112, 54],
                                                  weights: [3, 1, 1, 1, 1, 1, 0.75],
                                                  spacing: 9)
}
