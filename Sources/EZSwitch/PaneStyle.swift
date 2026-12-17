import SwiftUI
import AppKit

// MARK: - 令牌

/// 通用页、扩展页与离线等待页共用的版式常量。
enum PaneMetrics {
    /// 内容列最大宽度；窗口更宽时居中，标题与分组共用同一列。
    static let columnWidth: CGFloat = 760
    /// 分组之间的间距（含分组标题与脚注）。
    static let groupSpacing: CGFloat = 20
    /// 分组内每一行的水平内边距，沿用卡片内边距令牌。
    static let rowInset: CGFloat = AppDesign.Space.card
    static let rowMinHeight: CGFloat = 44
    /// 行首图标列宽与它和标题之间的间距；说明文字用二者之和与标题对齐。
    static let symbolWidth: CGFloat = 22
    static let symbolSpacing: CGFloat = 12
    static var symbolIndent: CGFloat { symbolWidth + symbolSpacing }
}

enum PanePalette {
    static let canvas = AppDesign.canvas
    static let cobalt = AppDesign.brand
    static let well = AppDesign.inset
    /// 设置行首图标：中性灰，不与品牌色的主操作 / 选中态抢注意力。
    static let icon = Color.secondary
}


extension View {
    /// 分组内自由内容（提示词、提示条、按钮行）的统一内边距，与 `PaneRow` 对齐。
    func panePadding(vertical: CGFloat = 12) -> some View {
        padding(.horizontal, PaneMetrics.rowInset)
            .padding(.vertical, vertical)
    }
}

// MARK: - 页面骨架

/// 滚动页面：标题固定在顶部，内容是居中的单列，画布与强调色在这里统一设置。
/// 本身不持有任何视图状态。
struct PanePage<Content: View>: View {
    let title: String
    let subtitle: String
    private let content: Content

    init(title: String, subtitle: String = "", @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PaneMetrics.groupSpacing) {
                content
            }
            .frame(maxWidth: PaneMetrics.columnWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, AppDesign.Space.page)
            .padding(.top, 2)
            .padding(.bottom, AppDesign.Space.page)
        }
        .background(PanePalette.canvas)
        .safeAreaInset(edge: .top, spacing: 0) {
            AppPageHeader(title: title, subtitle: subtitle)
                .frame(maxWidth: PaneMetrics.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppDesign.Space.page)
                .padding(.top, AppDesign.Space.page)
                .padding(.bottom, AppDesign.Space.section)
                .background(PanePalette.canvas)
        }
        .tint(PanePalette.cobalt)
    }
}

// MARK: - 分组

/// 一组设置：小号灰色标题 + 白色（深色为石墨）分组卡 + 可选脚注。
/// 卡片表面只走 `ezsCardSurface`，不另起第二套实现。
struct PaneGroup<Content: View>: View {
    let title: String?
    let footer: String?
    private let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .ezsCardSurface()
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// 分组内的行：行首图标（可选）、标题 + 弱化说明、行尾控件。
struct PaneRow<Trailing: View>: View {
    let title: String
    let detail: String?
    let detailColor: Color
    let symbol: String?
    private let trailing: Trailing

    init(_ title: String,
         detail: String? = nil,
         detailColor: Color = Color.secondary,
         symbol: String? = nil,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.detailColor = detailColor
        self.symbol = symbol
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: PaneMetrics.symbolSpacing) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(PanePalette.icon)
                    .frame(width: PaneMetrics.symbolWidth)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(detailColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, PaneMetrics.rowInset)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: PaneMetrics.rowMinHeight, alignment: .leading)
    }
}

extension PaneRow where Trailing == EmptyView {
    init(_ title: String, detail: String? = nil, detailColor: Color = Color.secondary, symbol: String? = nil) {
        self.init(title, detail: detail, detailColor: detailColor, symbol: symbol) { EmptyView() }
    }
}

/// 行间分隔：原生 `Divider`，左右缩进与行内容对齐。
struct PaneDivider: View {
    var body: some View {
        Divider().padding(.horizontal, PaneMetrics.rowInset)
    }
}

/// 一格标题 + 数值：版本与计数共用，数值等宽数字，未知值（“—”）自动变灰。
struct PaneValueCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(value == CoreVersionText.unknown ? Color.secondary : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .textSelection(.enabled)
        }
        .padding(.horizontal, PaneMetrics.rowInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 图标与提示

/// 方形图标底座：语义色 10% 透明度 + 同色符号；尺寸 ≥ 52 时使用卡片圆角，其余用内嵌块圆角。
struct PaneSymbolTile: View {
    let systemName: String
    var tint: Color = PanePalette.cobalt
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                tint.opacity(0.10),
                in: RoundedRectangle(cornerRadius: size >= 52 ? AppDesign.Radius.card : AppDesign.Radius.inset,
                                     style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// 行内提示条：警告 / 错误 / 中性三档，文字可选中复制。
struct PaneNote: View {
    enum Tone {
        case warning
        case danger
        case neutral
    }

    let text: String
    var tone: Tone = .warning
    var symbol: String?

    private var color: Color {
        switch tone {
        case .warning: return AppDesign.warning
        case .danger: return AppDesign.danger
        case .neutral: return Color.secondary
        }
    }

    private var symbolName: String {
        if let symbol { return symbol }
        switch tone {
        case .warning, .danger: return "exclamationmark.triangle.fill"
        case .neutral: return "info.circle"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbolName)
                .accessibilityHidden(true)
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(color)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tone == .neutral ? PanePalette.well : color.opacity(0.10),
            in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
        )
    }
}
