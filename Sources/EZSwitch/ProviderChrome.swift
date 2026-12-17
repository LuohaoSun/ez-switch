import SwiftUI

// 供应商 / 路由页面共用的小部件：品牌图标基座、悬停填充、sheet 标题区。
// 颜色、圆角、间距全部取自 `AppDesign`；不使用 `@State`（见 ProviderPresetPicker 的说明），
// 悬停态由各区域自己持有的 `ObservableObject` 提供，避免一处悬停让整页重算。

// MARK: - 品牌图标

/// 供应商品牌图标：命中 catalog 品牌用离线图标，否则退回中性 `server.rack`。
/// 基座是单层中性内嵌底 + 淡描边，不使用彩色基座；`size` 是基座边长。
struct ProviderBrandTile: View {
    /// `ProviderBrandResolver` 解析出的品牌 key；nil 表示无法可靠识别。
    let brandKey: String?
    let label: String
    var size: CGFloat = 28

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size >= 36 ? AppDesign.Radius.inset : AppDesign.Radius.row + 2,
                         style: .continuous)
    }

    var body: some View {
        ProviderGlyph(brandKey: brandKey, label: label, size: size * 0.6)
            .frame(width: size, height: size)
            .background(AppDesign.inset, in: shape)
            .overlay(shape.strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// 无基座的品牌图标，用于行内小尺寸位置（路由当前模型摘要等）。
struct ProviderGlyph: View {
    let brandKey: String?
    let label: String
    var size: CGFloat = 14

    var body: some View {
        Group {
            if let brandKey {
                ProviderPresetIcon(brandKey: brandKey, label: label)
            } else {
                Image(systemName: "server.rack")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .padding(size * 0.1)
            }
        }
        .frame(width: size, height: size)
    }
}

extension ProviderBrandResolver {
    /// 一次性解析多个供应商的品牌 key，供候选行与当前模型摘要按供应商名查表。
    static func brandKeys(for groups: [RemoteGroup]) -> [String: String] {
        var result: [String: String] = [:]
        for group in groups {
            if let key = resolve(group).iconName { result[group.provider] = key }
        }
        return result
    }
}

// MARK: - 悬停

/// 单个悬停区域的状态。每个区域各持一份（`StateObject`），悬停变化只重绘该区域。
@MainActor
final class ProviderHoverState: ObservableObject {
    @Published var isHovering = false
}

/// 悬停时在内容背后铺一层中性 `hover` 底色。
/// 底色向外溢出 `outsetX / outsetY`（只影响绘制，不改变布局与既有几何），
/// 因此标题栏内容的对齐不受影响。底色过渡 0.12s，“减少动态效果”时直接切换。
struct ProviderHoverFill: ViewModifier {
    var cornerRadius: CGFloat = AppDesign.Radius.inset
    var outsetX: CGFloat = 6
    var outsetY: CGFloat = 3
    @StateObject private var hover = ProviderHoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(hover.isHovering ? AppDesign.hover : Color.clear)
                    .padding(.horizontal, -outsetX)
                    .padding(.vertical, -outsetY)
            }
            .onHover { hover.isHovering = $0 }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: hover.isHovering)
    }
}

extension View {
    /// 悬停底色；见 `ProviderHoverFill`。
    func providerHoverFill(cornerRadius: CGFloat = AppDesign.Radius.inset,
                           outsetX: CGFloat = 6, outsetY: CGFloat = 3) -> some View {
        modifier(ProviderHoverFill(cornerRadius: cornerRadius, outsetX: outsetX, outsetY: outsetY))
    }
}

// MARK: - 编辑 sheet 版式

/// 供应商 / 模型 / 路由编辑 sheet 共用的尺寸与留白，标题区、状态条与页脚同一水平边距。
enum ProviderSheetLayout {
    /// 标题区、状态条、页脚的水平留白。
    static let inset: CGFloat = 20
    /// 含协议、凭据、请求头的表单宽度（供应商、新增供应商）。
    static let formWidth: CGFloat = 540
    /// 只有一两个字段的表单宽度（模型 ID、路由 ID）。
    static let compactWidth: CGFloat = 440
}

/// 编辑 sheet 的标题区：图标 + 标题 + 一行说明。
/// 供应商场景用品牌图标；路由等非供应商场景传 `symbol`，用同尺寸的 SF Symbol 基座。
struct ProviderSheetHeader: View {
    let title: String
    var subtitle: String?
    var brandKey: String?
    /// 没有供应商可展示品牌时（例如新增供应商）隐藏图标基座。
    var showsBrand = true
    /// 非 nil 时用 SF Symbol 基座代替品牌图标。
    var symbol: String?

    var body: some View {
        HStack(spacing: 10) {
            if let symbol {
                ProviderSymbolTile(symbol: symbol, size: 32)
            } else if showsBrand {
                ProviderBrandTile(brandKey: brandKey, label: title, size: 32)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ProviderSheetLayout.inset)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// 与 `ProviderBrandTile` 同一基座规格的 SF Symbol 图标。
struct ProviderSymbolTile: View {
    let symbol: String
    var size: CGFloat = 32

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size >= 36 ? AppDesign.Radius.inset : AppDesign.Radius.row + 2,
                         style: .continuous)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(AppDesign.inset, in: shape)
            .overlay(shape.strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// 编辑 sheet 页脚：分隔线 + 左侧辅助操作 + 右侧主次按钮。
/// 取消 / 保存按钮的快捷键仍由调用方通过 `keyboardShortcut` 与 `providerPrimaryAction()` 指定。
struct ProviderSheetFooter<Leading: View, Trailing: View>: View {
    private let leading: Leading
    private let trailing: Trailing

    init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                leading
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, ProviderSheetLayout.inset)
            .padding(.vertical, 12)
        }
    }
}

extension ProviderSheetFooter where Leading == EmptyView {
    /// 没有左侧辅助操作的页脚。
    init(@ViewBuilder trailing: () -> Trailing) {
        self.init(leading: { EmptyView() }, trailing: trailing)
    }
}

/// 表单与页脚之间的 sheet 级提示（校验失败、保存失败、风险提示），整行可选中复制。
struct ProviderSheetMessage: View {
    enum Tone {
        case error
        case warning
    }

    let text: String
    var tone: Tone = .error

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: tone == .error ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
        }
        .font(.caption)
        .foregroundStyle(tone == .error ? AppDesign.danger : AppDesign.warning)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ProviderSheetLayout.inset)
        .padding(.vertical, 6)
    }
}

/// 表单分区脚注里的一条说明：普通说明用次要色，风险提示用警告色，字段错误用危险色。
struct ProviderFormNote: View {
    enum Tone {
        case plain
        case warning
        case danger
    }

    let text: String
    var tone: Tone = .plain

    init(_ text: String, tone: Tone = .plain) {
        self.text = text
        self.tone = tone
    }

    private var color: Color {
        switch tone {
        case .plain: return Color.secondary
        case .warning: return AppDesign.warning
        case .danger: return AppDesign.danger
        }
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// 编辑 sheet 的表单外观：原生 grouped，透出 sheet 画布。
    func providerSheetForm() -> some View {
        formStyle(.grouped).scrollContentBackground(.hidden)
    }

    /// 页脚主操作：Return 触发、品牌色实心按钮。
    func providerPrimaryAction() -> some View {
        keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(AppDesign.brand)
    }

    /// 编辑 sheet 固定尺寸与画布底色。
    func providerSheetFrame(width: CGFloat, height: CGFloat) -> some View {
        frame(width: width, height: height).background(AppDesign.canvas)
    }
}
