import Foundation
import Testing
@testable import EZSwitch

/// 供应商图标在供应商页、工作区、编辑 / 模型 / 目录 sheet 与路由之间的一致性，
/// 以及目录页脚、路由 ID 文案的共用来源。都是纯值逻辑，不涉及视图渲染。
@Suite("Provider icon consistency")
struct ProviderIconConsistencyTests {

    // MARK: 首字来源

    @Test func monogramNameIsTheTrimmedProviderName() {
        #expect(ProviderGlyphLabel.monogramName("  Acme AI \n") == "Acme AI")
        #expect(ProviderGlyphLabel.monogramName("智谱") == "智谱")
    }

    @Test func blankProviderNameHasNoMonogram() {
        #expect(ProviderGlyphLabel.monogramName("") == nil)
        #expect(ProviderGlyphLabel.monogramName(" \t\n") == nil)
    }

    @Test func missingBundledBrandImageFallsBackToTheWebsiteGlyph() {
        #expect(ProviderGlyphStyle.usesOfflineAsset("openai"))
        #expect(!ProviderGlyphStyle.usesOfflineAsset("pypi"))
        #expect(!ProviderGlyphStyle.usesOfflineAsset(nil))
    }

    @Test func monogramPaletteKeepsWhiteTextReadable() {
        func luminance(_ color: UInt32) -> Double {
            let channels = [Double((color >> 16) & 0xFF), Double((color >> 8) & 0xFF), Double(color & 0xFF)]
                .map { value -> Double in
                    let channel = value / 255
                    return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
                }
            return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        }

        for color in AppDesign.monogramColors {
            let ratio = 1.05 / (luminance(color) + 0.05)
            #expect(ratio >= 4.5, "#\(String(color, radix: 16)) needs stronger contrast")
        }
    }

    @Test func headerGlyphFollowsProviderNameNotSheetTitle() {
        // 弹窗标题是“添加供应商”“编辑路由”这类操作名，不能成为首字。
        #expect(ProviderGlyphLabel.headerName(provider: "Acme", title: "添加供应商") == "Acme")
        // 新增供应商尚未输入名称：显式传空串，保持为空（中性图标），不退回标题。
        #expect(ProviderGlyphLabel.headerName(provider: "", title: "添加供应商") == "")
        // 只有没有传供应商名时才用标题（标题本身就是供应商名）。
        #expect(ProviderGlyphLabel.headerName(provider: nil, title: "Acme") == "Acme")
    }

    // MARK: 图标解析按完整配置

    @Test func sourceIsFirstRecordInConfigOrderPerProvider() {
        let shell = remote("Acme", "", chat: "https://api.acme-ai.net/v1")
        let model = remote("Acme", "m1", chat: "https://api.acme-ai.net/v1")
        let other = remote("Beta", "b1", chat: "https://api.beta-ai.net/v1")
        let catalog = ProviderIconCatalog(remotes: [shell, other, model])

        #expect(catalog.source(for: "Acme")?.id == shell.id)
        #expect(catalog.source(for: "Beta")?.id == other.id)
        #expect(catalog.source(for: "Missing") == nil)
    }

    @Test func everySurfaceOfOneProviderGetsTheSameSiteIcon() throws {
        let first = remote("Acme", "m1", chat: "https://api.acme-ai.net/v1")
        let second = remote("Acme", "m2", chat: "https://api.acme-ai.net/v1")
        let catalog = ProviderIconCatalog(remotes: [first, second])
        let representative = try #require(catalog.source(for: "Acme"))

        // 卡片、候选行、当前模型摘要都用代表记录；不同模型行不会各自一个 id。
        #expect(ProviderSiteIcon(representative) == ProviderSiteIcon(first))
        #expect(ProviderSiteIcon(representative) != ProviderSiteIcon(second))
        #expect(catalog.source(for: "Acme")?.id == first.id)
    }

    @Test func brandIsResolvedFromTheFullProviderNotAFilteredSubset() {
        // 同一供应商两条记录：一条指向 DeepSeek，一条指向未知 host。
        let known = remote("Gateway", "a", chat: "https://api.deepseek.com/v1")
        let unknown = remote("Gateway", "b", chat: "https://internal-gw.acme-ai.net/v1")

        // 完整记录：已知与未知混用，不猜。
        let full = ProviderIconCatalog(remotes: [known, unknown])
        #expect(full.brandKey(for: "Gateway") == nil)
        #expect(full.brandKey(for: "Gateway")
                == ProviderBrandResolver.resolve(provider: "Gateway", remotes: [known, unknown]).iconName)

        // 搜索过滤后的子集会改判成 DeepSeek；页面不得用子集解析，否则与工作区不一致。
        #expect(ProviderBrandResolver.resolve(provider: "Gateway", remotes: [known]).iconName == "deepseek")
    }

    @Test func knownAndCustomProvidersAreResolvedIndependently() {
        let deepseek = remote("我的网关", "a", chat: "https://api.deepseek.com/v1")
        let custom = remote("本地", "b", chat: "https://gw.acme-ai.net/v1")
        let catalog = ProviderIconCatalog(remotes: [deepseek, custom])

        #expect(catalog.brandKey(for: "我的网关") == "deepseek")
        #expect(catalog.brandKey(for: "本地") == nil)
        #expect(catalog.brandKeys.count == 1)
    }

    @Test func providersAreSplitByDisplayNameSeparator() {
        let catalog = ProviderIconCatalog(remotes: [
            remote("A", "x", chat: "https://a.acme-ai.net/v1"),
            remote("B", "x", chat: "https://b.acme-ai.net/v1"),
        ])
        #expect(Set(catalog.sources.keys) == ["A", "B"])
    }

    // MARK: 目录文案

    @Test func catalogSummaryShowsReturnedAndSelectedCounts() {
        #expect(ProviderCatalogCopy.summary(returned: 12, selected: 3) == "已返回 12 个 · 已选择 3 个")
        #expect(ProviderCatalogCopy.summary(returned: 0, selected: 0) == "已返回 0 个 · 已选择 0 个")
    }

    @Test func fetchAndSaveTitlesAreShared() {
        #expect(ProviderCatalogCopy.fetchTitle == "获取模型列表")
        #expect(ProviderCatalogCopy.refetchTitle == "重新获取")
        #expect(ProviderCatalogCopy.saveTitle == "保存")
        #expect(ProviderCatalogCopy.fetching.hasPrefix("正在"))
    }

    // MARK: 路由 ID 文案

    @Test func routeAndModelActionsUseTheirRespectiveIDs() {
        #expect(RouteCopy.copyID == "复制路由 ID")
        #expect(RouteCopy.editID == "编辑路由 ID")
        #expect(ProviderModelCopy.copyID == "复制模型 ID")
        #expect(ProviderModelCopy.fieldTitle == "模型 ID")
        #expect(ProviderModelCopy.pendingCount(2) == "2 个模型待配置凭据")
    }

    @Test func routeIDValidationUsesRouteIDWording() {
        #expect(RouteCopy.validationError("  ", others: []) == "路由 ID 不能为空")
        #expect(RouteCopy.validationError(" gpt-x ", others: ["gpt-x"]) == "路由 ID gpt-x 已存在")
        #expect(RouteCopy.validationError("gpt-y", others: ["gpt-x"]) == nil)
        #expect(!RouteCopy.emptyError.contains("模型 ID"))
        #expect(RouteCopy.fieldTitle == "路由 ID")
    }

    @Test func routeDeleteConfirmationIsIdenticalForBothEntries() {
        // 路由工作区与路由编辑 sheet 都只经由 `RouteCopy` 生成标题与说明。
        #expect(RouteCopy.deleteTitle == "删除路由？")
        let message = RouteCopy.deleteMessage(routeID: " gpt-x ")
        #expect(message == "客户端将无法再使用路由 ID gpt-x。供应商模型会保留。")
        #expect(RouteCopy.deleteMessage(routeID: nil) == "客户端将无法再使用这个路由 ID。供应商模型会保留。")
        #expect(RouteCopy.deleteMessage(routeID: "  ") == RouteCopy.deleteMessage(routeID: nil))
    }

    @Test func deletingProviderModelExplainsRouteImpact() {
        #expect(ModelDeleteCopy.title == "删除供应商模型？")
        let affected = ModelDeleteCopy.message(provider: "Acme", model: "chat-v2", affectedRouteCount: 2)
        #expect(affected.contains("Acme · chat-v2"))
        #expect(affected.contains("2 条路由"))
        #expect(affected.contains("没有其他候选模型的路由将不再可用"))

        let unused = ModelDeleteCopy.message(provider: "Acme", model: "chat-v2", affectedRouteCount: 0)
        #expect(unused == "该模型当前未被任何路由使用。")
    }

    // MARK: helpers

    private func remote(_ provider: String, _ model: String, chat: String) -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "k", model: model,
                    extraHeaders: [:],
                    apiEndpoints: APIEndpointSettings(
                        chat: EndpointSetting(enabled: true, baseURL: chat),
                        responses: .disabled, messages: .disabled))
    }
}
