import SwiftUI

// 供应商 / 路由页面共用的小部件：品牌图标基座、悬停填充、sheet 标题区。
// 颜色、圆角、间距全部取自 `AppDesign`；不使用 `@State`（见 ProviderPresetPicker 的说明），
// 悬停态由各区域自己持有的 `ObservableObject` 提供，避免一处悬停让整页重算。

// MARK: - 品牌图标

/// 供应商品牌图标：命中 catalog 品牌用离线图标，否则显示网站图标或首字母。
/// 基座是单层中性内嵌底 + 淡描边，不使用彩色基座；`size` 是基座边长。
struct ProviderBrandTile: View {
    /// `ProviderBrandResolver` 解析出的品牌 key；nil 表示无法可靠识别。
    let brandKey: String?
    let label: String
    var size: CGFloat = 28
    var source: RemoteModel?

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size >= 36 ? AppDesign.Radius.inset : AppDesign.Radius.row + 2,
                         style: .continuous)
    }

    var body: some View {
        ProviderGlyph(brandKey: brandKey, label: label, size: size * 0.6, source: source)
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
    var source: RemoteModel?

    var body: some View {
        Group {
            if let brandKey, ProviderGlyphStyle.usesOfflineAsset(brandKey) {
                ProviderPresetIcon(brandKey: brandKey, label: label)
            } else if let name = ProviderGlyphLabel.monogramName(label) {
                // 首字只取自供应商名（见 `ProviderGlyphLabel`）；站点图标加载前 / 失败时都显示同一个首字。
                ProviderSiteGlyph(label: name, source: source.map(ProviderSiteIcon.init))
            } else {
                // 还没有供应商名（新增供应商尚未输入）：中性图标，不拿弹窗标题凑首字。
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

enum ProviderGlyphStyle {
    static func usesOfflineAsset(_ brandKey: String?) -> Bool {
        guard let brandKey else { return false }
        return ProviderPresetIconStore.image(named: brandKey) != nil
    }
}

/// 首字母图标的文字来源。唯一合法来源是供应商名：标题区的弹窗标题（“添加供应商”“编辑路由”等）
/// 不得进入这里，否则同一供应商在不同 sheet 里首字会不一样。
enum ProviderGlyphLabel {
    /// 去首尾空白后的供应商名；空白 / 空串为 nil，调用方改用中性图标。
    static func monogramName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 标题区图标用的供应商名：显式传入的 `provider` 优先；只有没传时才退回标题
    /// （标题本身就是供应商名的调用方）。
    static func headerName(provider: String?, title: String) -> String {
        provider ?? title
    }
}

// MARK: - 图标解析（全局唯一入口）

/// 供应商 → 品牌 key / 站点图标来源，供应商页、供应商与路由工作区、编辑 / 模型 / 目录 sheet、路由候选共用。
///
/// 始终以**完整（未按搜索词过滤）**的该供应商记录解析：
/// - 品牌：`ProviderBrandResolver.resolve(provider:remotes:)`，过滤后的子集可能出现“混用 / 冲突”而改判；
/// - 站点图标：取配置顺序中的首条记录作为代表（含空壳），所有页面、所有模型行得到同一个
///   `ProviderSiteIcon`（id + origins），图标缓存与加载状态因此处处一致。
struct ProviderIconCatalog {
    private(set) var brandKeys: [String: String] = [:]
    private(set) var sources: [String: RemoteModel] = [:]

    /// `remotes` 应是完整配置里的全部记录；传入某个供应商的完整记录也只会得到该供应商。
    init(remotes: [RemoteModel]) {
        var order: [String] = []
        var buckets: [String: [RemoteModel]] = [:]
        for remote in remotes {
            let provider = splitProviderModel(remote.name).provider
            if buckets[provider] == nil { order.append(provider) }
            buckets[provider, default: []].append(remote)
        }
        for provider in order {
            let members = buckets[provider] ?? []
            sources[provider] = members.first
            if let key = ProviderBrandResolver.resolve(provider: provider, remotes: members).iconName {
                brandKeys[provider] = key
            }
        }
    }

    /// 命中 catalog 的品牌 key；无法可靠识别时为 nil。
    func brandKey(for provider: String) -> String? { brandKeys[provider] }

    /// 站点图标的代表记录（`ProviderBrandTile.source` / `ProviderGlyph.source`）；没有该供应商时为 nil。
    func source(for provider: String) -> RemoteModel? { sources[provider] }
}

// MARK: - 共用文案

/// 供应商侧使用真实的模型 ID，客户端请求时使用 RouteCopy 中的路由 ID。
enum ProviderModelCopy {
    static let fieldTitle = "模型 ID"
    static let copyID = "复制模型 ID"
    static let emptyError = "模型 ID 不能为空"
    static let pendingCredentials = "待配置凭据"
    static let baseURLHint = "为启用的协议填写完整的 Base URL 前缀，核心会自动追加接口路径。"
    static func pendingCount(_ count: Int) -> String { "\(count) 个模型\(pendingCredentials)" }
}

/// 新增和编辑供应商、获取模型列表时共用的按钮与计数文案。
enum ProviderCatalogCopy {
    static let fetchTitle = "获取模型列表"
    static let refetchTitle = "重新获取"
    static let saveTitle = "保存"
    static let fetching = "正在获取模型列表…"

    /// 页脚计数：本次返回的总数与当前勾选数。
    static func summary(returned: Int, selected: Int) -> String {
        "已返回 \(returned) 个 · 已选择 \(selected) 个"
    }
}

/// 路由 ID（客户端请求时使用的固定模型 ID）的字段名、校验与删除确认文案。
/// 路由工作区的删除确认与路由编辑 sheet 的删除确认共用，避免同一操作两套说法。
enum RouteCopy {
    static let fieldTitle = "路由 ID"
    static let copyID = "复制路由 ID"
    static let editID = "编辑路由 ID"
    static let sheetSubtitle = "客户端请求时使用的路由 ID"
    static let emptyError = "路由 ID 不能为空"
    static let deleteTitle = "删除路由？"

    static func duplicateError(_ id: String) -> String { "路由 ID \(id) 已存在" }

    /// 空白 / 与其他路由重复时的错误；nil = 可用。`others` 不含正在编辑的那条。
    static func validationError(_ raw: String, others: [String]) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty { return emptyError }
        if others.contains(id) { return duplicateError(id) }
        return nil
    }

    static func deleteMessage(routeID: String?) -> String {
        let id = routeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target = id.isEmpty ? "这个路由 ID" : "路由 ID \(id)"
        return "客户端将无法再使用\(target)。供应商模型会保留。"
    }
}

enum ModelDeleteCopy {
    static let title = "删除供应商模型？"

    static func message(for remote: RemoteModel, routes: [FakeModel]) -> String {
        message(provider: splitProviderModel(remote.name).provider, model: remote.model,
                affectedRouteCount: routes.filter { $0.orderedRemoteIDs.contains(remote.id) }.count)
    }

    static func message(provider: String, model: String, affectedRouteCount: Int) -> String {
        let identity = "\(provider) · \(model)"
        guard affectedRouteCount > 0 else {
            return "该模型当前未被任何路由使用。"
        }
        let routes = affectedRouteCount == 1 ? "1 条路由" : "\(affectedRouteCount) 条路由"
        return "删除“\(identity)”后，它会从 \(routes) 的候选列表中移除；没有其他候选模型的路由将不再可用。"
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
    /// 供应商名：图标首字的唯一来源，不随 `title` 变化（标题可能是“添加供应商”这类操作名）。
    /// 为 nil 时才退回 `title`，仅限标题本身就是供应商名的调用。
    var provider: String?
    /// 站点图标的代表记录（见 `ProviderIconCatalog.source(for:)`）；品牌命中时不使用。
    var source: RemoteModel?
    /// 没有供应商可展示品牌时（例如新增供应商）隐藏图标基座。
    var showsBrand = true
    /// 非 nil 时用 SF Symbol 基座代替品牌图标。
    var symbol: String?

    var body: some View {
        HStack(spacing: 10) {
            if let symbol {
                ProviderSymbolTile(symbol: symbol, size: 32)
            } else if showsBrand {
                ProviderBrandTile(brandKey: brandKey,
                                  label: ProviderGlyphLabel.headerName(provider: provider, title: title),
                                  size: 32, source: source)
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

/// 模型目录的勾选列表：新增供应商的选择阶段与已有供应商的“获取模型列表”sheet 共用同一版式
/// （卡片底、与页脚同一水平边距、与页脚之间固定留白）。
struct ProviderModelChoiceList: View {
    let models: [String]
    @Binding var selection: Set<String>

    var body: some View {
        List(models, id: \.self) { model in
            ModelSelectionToggle(model: model, selection: $selection)
        }
        .scrollContentBackground(.hidden)
        .ezsCardSurface(cornerRadius: AppDesign.Radius.inset)
        .padding(.horizontal, ProviderSheetLayout.inset)
        .padding(.bottom, 12)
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
