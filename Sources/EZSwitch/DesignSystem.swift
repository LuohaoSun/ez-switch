import SwiftUI
import AppKit

// MARK: - 设计令牌

/// 全应用共享的语义色、间距与圆角。
///
/// 冷灰画布、纸白表面与内嵌底色在暗色外观下切换为三档石墨色。
enum AppDesign {
    // MARK: 语义色

    /// 品牌强调：克制的中性蓝，只用于主操作、选中态与主指标数值。
    static let brand: Color = adaptiveColor(light: 0x265DDB, dark: 0x83AAFF)
    static let canvas: Color = adaptiveColor(light: 0xF3F5F9, dark: 0x17191E)
    static let surface: Color = adaptiveColor(light: 0xFFFFFF, dark: 0x22252C)
    /// 内嵌块：指标块、代码块、地址胶囊等卡片内部的次级表面。
    static let inset: Color = adaptiveColor(light: 0xF4F6FA, dark: 0x1B1E25)
    /// 悬停底色：表格行、可点击卡片的悬停反馈。
    static let hover: Color = adaptiveColor(light: 0xEAEFF7, dark: 0x303644)
    /// 分隔描边：输入框、胶囊与图表节点的 1pt 边界。卡片改用更淡的 `cardBorder`。
    static let border: Color = adaptiveColor(light: 0xD7DDE8, dark: 0x404652)
    /// 卡片描边：比 `border` 更淡，配合 0.5pt 描边与极轻投影，避免边框压过卡片内容。
    static let cardBorder: Color = adaptiveColor(light: 0xDDE3ED, dark: 0x383D49)
    static let success: Color = adaptiveColor(light: 0x107C60, dark: 0x56D4AD)
    static let warning: Color = adaptiveColor(light: 0x995800, dark: 0xE0A84E)
    static let danger: Color = adaptiveColor(light: 0xC43C33, dark: 0xF0736A)
    // Fixed sRGB backgrounds keep white initials legible in both appearances.
    static let monogramColors: [UInt32] = [
        0x365998, 0x48519C, 0x6B4997, 0x8C416F, 0x934555, 0x914C36,
        0x795821, 0x52662F, 0x246949, 0x186A6A, 0x246284, 0x505C72
    ]
    static func monogram(_ name: String) -> Color {
        let index = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % monogramColors.count }
        return Color(nsColor: NSColor(srgbRGB: monogramColors[index]))
    }

    /// 图表输入序列色。
    static let chartInput: Color = adaptiveColor(light: 0x396DE4, dark: 0x7BA3EE)
    /// 图表输出序列色。
    static let chartOutput: Color = adaptiveColor(light: 0x159C87, dark: 0x4CBFA2)

    /// 间距：页面外边距 / 卡片内边距 / 区块间距。
    enum Space {
        static let page: CGFloat = 24
        static let card: CGFloat = 16
        static let section: CGFloat = 16
    }

    /// 圆角：卡片 / 内嵌块 / 表格行。
    enum Radius {
        static let card: CGFloat = 16
        static let inset: CGFloat = 10
        static let row: CGFloat = 6
    }
}

/// 0xRRGGBB → 随系统外观解析的 sRGB 动态色。
private func adaptiveColor(light: UInt32, dark: UInt32) -> Color {
    let resolved = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(srgbRGB: isDark ? dark : light)
    }
    return Color(nsColor: resolved)
}

private extension NSColor {
    convenience init(srgbRGB rgb: UInt32) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                  green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - 统一卡片表面

/// 唯一的卡片生产实现。`cardSurface` 与 `ezsCardSurface` 都只是这个 modifier 的薄封装，
/// 避免两套表面各自维护半径、描边和阴影。
///
/// - `clipsContent`：只有需要把内容（例如原生表格的四角）裁进圆角的卡片才打开。
///   原生 `NSTableView` 放在裁剪容器里会失去部分绘制余量，所以默认关闭。
/// - `trailingInset`：给投影留出水平余量，保持既有页面宽度不回跳。
///
/// 外圈固定 0.5pt `cardBorder` 淡描边与 柔和投影，让卡片边界存在但不抢内容。
struct CardSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = AppDesign.Radius.card
    var padding: CGFloat = 0
    var clipsContent = false
    var trailingInset: CGFloat = 0

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .padding(padding)
            .modifier(CardSurfaceClip(shape: shape, enabled: clipsContent))
            .background {
                shape
                    .fill(AppDesign.surface)
                    .shadow(color: Color.black.opacity(0.045), radius: 6, y: 2)
            }
            .overlay(shape.strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
            .padding(.trailing, trailingInset)
    }
}

/// 仅在需要时裁剪内容；用一层小 modifier 避免 `AnyView`。
private struct CardSurfaceClip: ViewModifier {
    let shape: RoundedRectangle
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.clipShape(shape)
        } else {
            content
        }
    }
}

// MARK: - 页面级组件

/// 紧凑页面标题：标题 + 一句说明。需要主操作时由页面自己用 `HStack` 包住，
/// 这里不预留 actions 参数，避免每个页面都把按钮塞进标题组件。
struct AppPageHeader: View {
    let title: String
    var subtitle: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 21, weight: .bold, design: .rounded))
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// 数量胶囊：列表标题旁的轻量计数，不抢标题和主操作的注意力。
struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(AppDesign.inset, in: Capsule())
            .accessibilityLabel("\(count) 项")
    }
}

/// 页面级空 / 加载 / 错误状态：统一的符号基座、字型与留白。
/// 这里不接收操作按钮，需要就地操作的页面可以自己追加，或在列表内使用 `EmptyState`。
struct AppPageState: View {
    let title: String
    let detail: String
    let symbol: String
    var tone: Color = .secondary
    var bottomInset: CGFloat = 44

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(tone)
                .frame(width: 52, height: 52)
                .background(
                    AppDesign.inset,
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
                        .strokeBorder(AppDesign.border, lineWidth: 1)
                )
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
        .padding(.bottom, bottomInset)
        .accessibilityElement(children: .combine)
    }
}

/// 紧凑列表 / 时间线内的空状态：同一图标、字体和对齐方式，避免每个页面各自拼装。
struct AppInlineEmptyState: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}
