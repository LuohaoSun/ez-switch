import Foundation

/// 目录查询只接受已保存记录的标识。调用者不能指定目的地址、请求头或凭据。
@MainActor final class ProviderCatalogAPI {
    nonisolated static let path = "/api/v1/providers/catalog"
    nonisolated static let capability = "providerCatalog"

    private struct Query: Codable {
        let id: UUID
        let interactive: Bool
    }

    nonisolated static func fetch(id: UUID, request: CoreConfigRequest) async throws -> [String] {
        try await fetch(id: id, interactive: false, request: request)
    }

    nonisolated static func fetch(id: UUID, interactive: Bool, request: CoreConfigRequest) async throws -> [String] {
        let body = try JSONEncoder().encode(Query(id: id, interactive: interactive))
        let data = try await request(path, "POST", body)
        return try JSONDecoder().decode([String].self, from: data)
    }

    typealias Load = @Sendable (RemoteModel, ExtensionSettings, ExtensionRegistry) async throws -> [String]
    private let load: Load
    private struct Key: Hashable {
        let provider: String
        let revision: UInt64
        let interactive: Bool
    }
    private var running: [Key: Task<[String], Error>] = [:]

    init(load: @escaping Load = { try await ProviderModelCatalog.fetch(for: $0, settings: $1, registry: $2) }) {
        self.load = load
    }

    func handle(body: Data, store: ConfigStore) async throws -> Data {
        guard let query = try? JSONDecoder().decode(Query.self, from: body) else { throw CoreConfigError.malformedBody }
        guard let remote = store.config.remotes.first(where: { $0.id == query.id }) else {
            throw CoreConfigError.invalid("供应商记录已变更，请重新打开模型列表。")
        }
        let provider = splitProviderModel(remote.name).provider
        for item in store.config.remotes where splitProviderModel(item.name).provider == provider {
            guard item.source == remote.source, item.apiEndpoints == remote.apiEndpoints,
                  item.apiKey == remote.apiKey, item.extraHeaders == remote.extraHeaders,
                  item.homepage == remote.homepage else {
                throw CoreConfigError.invalid("该供应商的连接配置不一致，请先在供应商设置中统一。")
            }
        }
        let key = Key(provider: provider, revision: store.coreRevision, interactive: query.interactive)
        let ids: [String]
        do {
            if let task = running[key] {
                ids = try await task.value
            } else {
                // 同一配置下的并发订阅者共用一次上游查询。超时覆盖所有分页。
                let settings = store.config.extensions, registry = store.registry
                let task = Task.detached { [load] in
                    try await withThrowingTaskGroup(of: [String].self) { group in
                        defer { group.cancelAll() }
                        group.addTask { try await load(remote, settings, registry) }
                        group.addTask {
                            try await Task.sleep(for: .seconds(query.interactive ? 20 : 3))
                            throw URLError(.timedOut)
                        }
                        guard let result = try await group.next() else { throw CancellationError() }
                        return result
                    }
                }
                running[key] = task
                defer { running[key] = nil }
                ids = try await task.value
            }
        } catch let error as ProviderModelCatalog.CatalogError {
            throw CoreConfigError.invalid(error.localizedDescription)
        } catch let error as URLError where error.code == .timedOut {
            throw CoreConfigError.invalid("获取模型列表超时，请稍后重试。")
        } catch {
            // 网络异常可能带有完整 URL 和鉴权参数，不回传原始错误。
            throw CoreConfigError.invalid("获取模型列表失败，请检查连接配置后重试。")
        }
        guard store.config.remotes.contains(remote) else {
            throw CoreConfigError.invalid("供应商记录已变更，请重新获取模型列表。")
        }
        return try JSONEncoder().encode(ids)
    }
}
