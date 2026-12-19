import Foundation
import Testing
@testable import EZSwitch

// 供应商主页（`RemoteModel.homepage`）的数据层测试：编码兼容、store 各写入口、磁盘规范化、
// Core 共享配置往返与 Core 端校验。
//
// 主页的合法性与规范化形式由 `ProviderHomepage.normalized` 决定（不在本文件重复定义）：期望值一律
// 由它现算，非法样例只取任何合理实现都必然拒绝的 scheme（javascript: / file:）。
// 只用合成数据，配置文件都在系统临时目录；“核心”是进程内的 `ConfigStore(configURL:)`，
// “镜像”是 `ConfigStore(remoteRequest:)`，两者用闭包环回（不开 socket、不读写用户配置）。

private let validRaw = "https://example.com"
private let otherRaw = "https://docs.example.org/start"
private let looseRaw = "HTTPS://Example.COM/"
private let invalidRaws = ["javascript:alert(1)", "file:///etc/passwd"]

private func remote(_ provider: String, _ model: String, key: String = "k",
                    homepage: String? = nil, id: UUID = UUID()) -> RemoteModel {
    RemoteModel(id: id, name: "\(provider) · \(model)", apiKey: key, model: model,
                extraHeaders: [:],
                apiEndpoints: .all(baseURL: "https://\(provider.lowercased()).example/v1"),
                homepage: homepage)
}

private func members(_ provider: String, in config: AppConfig) -> [RemoteModel] {
    config.remotes.filter { splitProviderModel($0.name).provider == provider }
}

/// 临时目录里的真实 `config.json` + 磁盘模式 `ConfigStore`（同时充当“核心”）。
@MainActor
private final class Fixture {
    let directory: URL
    let url: URL
    let store: ConfigStore

    init(remotes: [RemoteModel], fakes: [FakeModel] = []) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EZSwitchTests-homepage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: remotes, fakes: fakes)).write(to: url)
        store = ConfigStore(configURL: url)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    var diskData: Data { (try? Data(contentsOf: url)) ?? Data() }
    var diskConfig: AppConfig? { try? JSONDecoder().decode(AppConfig.self, from: diskData) }
}

/// Alpha（两个模型，带主页）+ Beta（一个模型，无主页）；唯一的路由指向 Beta，便于整体删除 Alpha。
@MainActor
private func makeAlphaBeta(alphaHomepage: String? = validRaw) throws -> Fixture {
    let beta = remote("Beta", "b1")
    let route = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main", remoteID: beta.id)
    return try Fixture(remotes: [remote("Alpha", "one", homepage: alphaHomepage),
                                 remote("Alpha", "two", homepage: alphaHomepage), beta],
                       fakes: [route])
}

@MainActor
@Suite("Provider homepage data layer")
struct ProviderHomepageStoreTests {
    // MARK: 契约（本文件其余测试依赖的 ProviderHomepage 行为）

    @Test
    func providerHomepageContract() throws {
        let normalized = try #require(ProviderHomepage.normalized(validRaw))
        // 规范化流水线（启动 / 重载 / Core 编辑）依赖幂等，否则每次重载都会判为已变更而反复写盘。
        #expect(ProviderHomepage.normalized(normalized) == normalized)
        _ = try #require(ProviderHomepage.normalized(looseRaw))
        for raw in invalidRaws { #expect(ProviderHomepage.normalized(raw) == nil) }

        #expect(ConfigStore.resolveHomepage("").value == nil)
        #expect(ConfigStore.resolveHomepage("  \n").error == nil)
        #expect(ConfigStore.resolveHomepage(validRaw).value == normalized)
        for raw in invalidRaws {
            let resolved = ConfigStore.resolveHomepage(raw)
            #expect(resolved.value == nil)
            #expect(resolved.error != nil)
            #expect(resolved.error?.contains(raw) == false)
        }
    }

    // MARK: 编码与向后兼容

    @Test
    func absentHomepageIsNilAndNotEncoded() throws {
        let plain = remote("Alpha", "one")
        #expect(plain.homepage == nil)
        let data = try JSONEncoder().encode(plain)
        #expect(!String(decoding: data, as: UTF8.self).contains("homepage"))
        #expect(try JSONDecoder().decode(RemoteModel.self, from: data) == plain)

        // 旧配置（连旧版单 baseURL 字段都还在）：无 homepage 键 → nil。
        let id = UUID().uuidString
        let legacy = #"{"id":"\#(id)","name":"Old · m","apiKey":"k","model":"m","baseURL":"https://old.example"}"#
        #expect(try JSONDecoder().decode(RemoteModel.self, from: Data(legacy.utf8)).homepage == nil)

        // 走旧字段迁移分支（会提前 return）的记录，homepage 照样被读到。
        let legacyWithHomepage = #"{"id":"\#(id)","name":"Old · m","apiKey":"k","model":"m","baseURL":"https://old.example","homepage":"\#(validRaw)"}"#
        #expect(try JSONDecoder().decode(RemoteModel.self, from: Data(legacyWithHomepage.utf8)).homepage == validRaw)
    }

    @Test
    func homepageRoundTripsThroughCodable() throws {
        let withHomepage = remote("Alpha", "one", homepage: validRaw)
        let data = try JSONEncoder().encode(withHomepage)
        #expect(String(decoding: data, as: UTF8.self).contains("\"homepage\""))
        #expect(try JSONDecoder().decode(RemoteModel.self, from: data) == withHomepage)

        let config = AppConfig(port: 8788, remotes: [withHomepage, remote("Beta", "b1")], fakes: [])
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded == config)
        #expect(decoded.remotes.map(\.homepage) == [validRaw, nil])
    }

    @Test
    func groupHomepageFollowsMembers() {
        let shell = remote("Alpha", "", homepage: nil)
        let model = remote("Alpha", "one", homepage: validRaw)
        #expect(RemoteGroup(provider: "Alpha", remotes: [shell, model]).homepage == validRaw)
        #expect(RemoteGroup(provider: "Alpha", remotes: [model, shell]).homepage == validRaw)
        #expect(RemoteGroup(provider: "Alpha", remotes: [shell]).homepage == nil)
    }

    // MARK: updateProvider

    @Test
    func updateProviderNilKeepsHomepageAcrossOtherEdits() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let home = try #require(ProviderHomepage.normalized(validRaw))
        #expect(members("Alpha", in: store.config).map(\.homepage) == [home, home])

        #expect(store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: "rotated",
                                     extraHeaders: nil) == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [home, home])
        #expect(members("Alpha", in: store.config).map(\.apiKey) == ["rotated", "rotated"])
    }

    @Test
    func updateProviderSetsNormalizedHomepageOnEveryMember() throws {
        let fixture = try makeAlphaBeta(alphaHomepage: nil)
        let store = fixture.store
        let other = try #require(ProviderHomepage.normalized(otherRaw))

        #expect(store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                     extraHeaders: nil, homepage: otherRaw) == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [other, other])
        #expect(members("Beta", in: store.config).map(\.homepage) == [nil])
        #expect(store.groupedRemotes().first { $0.provider == "Alpha" }?.homepage == other)
        #expect(store.groupedRemotes().first { $0.provider == "Beta" }?.homepage == nil)
        #expect(fixture.diskConfig?.remotes.compactMap(\.homepage) == [other, other])

        // 未规范化的写法也落成规范化形式。
        let loose = try #require(ProviderHomepage.normalized(looseRaw))
        #expect(store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                     extraHeaders: nil, homepage: looseRaw) == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [loose, loose])
    }

    @Test
    func renameKeepsHomepageAndCanChangeItAtTheSameTime() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let home = try #require(ProviderHomepage.normalized(validRaw))
        let other = try #require(ProviderHomepage.normalized(otherRaw))

        #expect(store.updateProvider("Alpha", name: "Alpha Prime", apiEndpoints: nil, apiKey: nil,
                                     extraHeaders: nil) == nil)
        #expect(members("Alpha", in: store.config).isEmpty)
        #expect(members("Alpha Prime", in: store.config).map(\.homepage) == [home, home])

        #expect(store.updateProvider("Alpha Prime", name: "Alpha Two", apiEndpoints: nil, apiKey: nil,
                                     extraHeaders: nil, homepage: otherRaw) == nil)
        #expect(members("Alpha Two", in: store.config).map(\.homepage) == [other, other])
        #expect(fixture.diskConfig?.remotes.compactMap(\.homepage) == [other, other])
    }

    @Test
    func emptyOrBlankHomepageClears() throws {
        for blank in ["", "   ", "\n\t"] {
            let fixture = try makeAlphaBeta()
            #expect(fixture.store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                                 extraHeaders: nil, homepage: blank) == nil)
            #expect(members("Alpha", in: fixture.store.config).map(\.homepage) == [nil, nil])
            #expect(fixture.store.groupedRemotes().first { $0.provider == "Alpha" }?.homepage == nil)
            let text = String(decoding: fixture.diskData, as: UTF8.self)
            #expect(!text.contains("homepage"), "清空后不应留下 homepage 键")
        }
    }

    @Test
    func invalidHomepageIsRejectedWithoutAnyChange() throws {
        for bad in invalidRaws {
            let fixture = try makeAlphaBeta()
            let store = fixture.store
            let before = store.config
            let disk = fixture.diskData

            let error = store.updateProvider("Alpha", name: "Renamed", apiEndpoints: nil, apiKey: "changed",
                                             extraHeaders: nil, homepage: bad)
            #expect(error != nil)
            #expect(error?.contains(bad) == false)
            #expect(store.config == before, "校验失败必须整体不生效（改名 / 密钥也不应应用）")
            #expect(fixture.diskData == disk)
        }
    }

    // MARK: 新增

    @Test
    func addProviderAppliesHomepageToEveryNewRecord() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let endpoints = APIEndpointSettings.all(baseURL: "https://gamma.example/v1")
        let home = try #require(ProviderHomepage.normalized(validRaw))

        #expect(store.addProvider(name: "Gamma", modelIDs: ["g1", "g2"], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints, homepage: validRaw) == nil)
        #expect(members("Gamma", in: store.config).map(\.homepage) == [home, home])

        // 无模型的空壳也带主页。
        #expect(store.addProvider(name: "Delta", modelIDs: [], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints, homepage: validRaw) == nil)
        #expect(members("Delta", in: store.config).map(\.homepage) == [home])
        #expect(store.groupedRemotes().first { $0.provider == "Delta" }?.homepage == home)

        // 不传 / 空串 = 不设置。
        #expect(store.addProvider(name: "Eps", modelIDs: ["e1"], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints) == nil)
        #expect(store.addProvider(name: "Zeta", modelIDs: ["z1"], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints, homepage: "") == nil)
        #expect(members("Eps", in: store.config).map(\.homepage) == [nil])
        #expect(members("Zeta", in: store.config).map(\.homepage) == [nil])
    }

    @Test
    func addProviderRejectsInvalidHomepageAndAddsNothing() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let before = store.config
        let endpoints = APIEndpointSettings.all(baseURL: "https://gamma.example/v1")
        for bad in invalidRaws {
            #expect(store.addProvider(name: "Gamma", modelIDs: ["g1"], apiKey: "k", extraHeaders: [:],
                                      apiEndpoints: endpoints, homepage: bad) != nil)
            #expect(store.addProvider(name: "Gamma", modelIDs: [], apiKey: "k", extraHeaders: [:],
                                      apiEndpoints: endpoints, homepage: bad) != nil)
        }
        #expect(store.config == before)
    }

    @Test
    func addRemoteValidatesAndNormalizesHomepage() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let loose = try #require(ProviderHomepage.normalized(looseRaw))
        let before = store.config

        #expect(store.addRemote(remote("Bad", "m", homepage: invalidRaws[0])) != nil)
        #expect(store.config == before)

        #expect(store.addRemote(remote("Good", "m", homepage: looseRaw)) == nil)
        #expect(members("Good", in: store.config).map(\.homepage) == [loose])
        #expect(store.addRemote(remote("Blank", "m", homepage: "  ")) == nil)
        #expect(members("Blank", in: store.config).map(\.homepage) == [nil])
    }

    @Test
    func addModelInheritsHomepageAndShellHandoffKeepsIt() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let home = try #require(ProviderHomepage.normalized(validRaw))

        #expect(store.addModel(provider: "Alpha", model: "three") == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [home, home, home])

        let endpoints = APIEndpointSettings.all(baseURL: "https://shell.example/v1")
        #expect(store.addProvider(name: "Shell", modelIDs: [], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints, homepage: validRaw) == nil)
        #expect(store.addModel(provider: "Shell", model: "s1") == nil)
        let shellMembers = members("Shell", in: store.config)
        #expect(shellMembers.map(\.model) == ["s1"], "空壳应被首个真实模型取代")
        #expect(shellMembers.map(\.homepage) == [home])
    }

    // MARK: 编辑 / 删除 / 目录刷新

    @Test
    func updateModelAndRemovingOneModelKeepHomepage() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let home = try #require(ProviderHomepage.normalized(validRaw))
        let first = try #require(members("Alpha", in: store.config).first)

        #expect(store.updateModel(id: first.id, model: "renamed") == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [home, home])

        store.removeRemote(id: first.id)
        let rest = members("Alpha", in: store.config)
        #expect(rest.count == 1)
        #expect(rest.map(\.homepage) == [home])
        #expect(store.groupedRemotes().first { $0.provider == "Alpha" }?.homepage == home)
    }

    @Test
    func removingProviderClearsHomepageAndNameReuseDoesNotInheritIt() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store

        store.removeProvider("Alpha")
        #expect(members("Alpha", in: store.config).isEmpty)
        #expect(store.groupedRemotes().first { $0.provider == "Alpha" } == nil)
        #expect(!String(decoding: fixture.diskData, as: UTF8.self).contains(validRaw))

        let endpoints = APIEndpointSettings.all(baseURL: "https://alpha.example/v1")
        #expect(store.addProvider(name: "Alpha", modelIDs: ["one"], apiKey: "k", extraHeaders: [:],
                                  apiEndpoints: endpoints) == nil)
        #expect(members("Alpha", in: store.config).map(\.homepage) == [nil])

        // 删到最后一个模型同样等于删除供应商。
        let single = try Fixture(remotes: [remote("Solo", "only", homepage: validRaw)])
        let only = try #require(single.store.config.remotes.first)
        single.store.removeRemote(id: only.id)
        #expect(single.store.config.remotes.isEmpty)
        #expect(!String(decoding: single.diskData, as: UTF8.self).contains(validRaw))
    }

    @Test
    func catalogRefreshKeepsHomepage() throws {
        let fixture = try makeAlphaBeta()
        let store = fixture.store
        let home = try #require(ProviderHomepage.normalized(validRaw))

        // 新增 three、移除 one。
        #expect(store.applyModelCatalogSelection(provider: "Alpha", choices: ["one", "two", "three"],
                                                 selected: ["two", "three"]) == nil)
        let afterFirst = members("Alpha", in: store.config)
        #expect(Set(afterFirst.map(\.model)) == ["two", "three"])
        #expect(afterFirst.map(\.homepage) == [home, home])

        // 现有模型全部被替换：先新增（模板尚在）再清理，主页不丢。
        #expect(store.applyModelCatalogSelection(provider: "Alpha", choices: ["two", "three", "four"],
                                                 selected: ["four"]) == nil)
        let afterSecond = members("Alpha", in: store.config)
        #expect(afterSecond.map(\.model) == ["four"])
        #expect(afterSecond.map(\.homepage) == [home])
        #expect(fixture.diskConfig?.remotes.contains { $0.model == "four" && $0.homepage == home } == true)
    }

    // MARK: 磁盘

    @Test
    func homepagePersistsAcrossReload() throws {
        let fixture = try makeAlphaBeta(alphaHomepage: nil)
        let other = try #require(ProviderHomepage.normalized(otherRaw))
        #expect(fixture.store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                             extraHeaders: nil, homepage: otherRaw) == nil)
        fixture.store.flushPendingConfigWrites()

        let reloaded = ConfigStore(configURL: fixture.url)
        #expect(reloaded.config == fixture.store.config)
        #expect(members("Alpha", in: reloaded.config).map(\.homepage) == [other, other])
    }

    @Test
    func loadNormalizesUnifiesAndDropsInvalidHomepages() throws {
        let home = try #require(ProviderHomepage.normalized(validRaw))
        let loose = try #require(ProviderHomepage.normalized(looseRaw))
        let fixture = try Fixture(remotes: [
            // Alpha：首个合法值（第二条）赢，非法与不一致都被统一。
            remote("Alpha", "one", homepage: invalidRaws[0]),
            remote("Alpha", "two", homepage: validRaw),
            remote("Alpha", "three", homepage: otherRaw),
            remote("Alpha", "four"),
            // Beta：只有非法值 → 清空。
            remote("Beta", "b1", homepage: invalidRaws[1]),
            // Gamma：未规范化的写法 → 规范化。
            remote("Gamma", "g1", homepage: looseRaw),
            // Delta：空串 → 清空。
            remote("Delta", "d1", homepage: ""),
        ])
        let config = fixture.store.config
        #expect(members("Alpha", in: config).map(\.homepage) == [home, home, home, home])
        #expect(members("Beta", in: config).map(\.homepage) == [nil])
        #expect(members("Gamma", in: config).map(\.homepage) == [loose])
        #expect(members("Delta", in: config).map(\.homepage) == [nil])

        // 已写回磁盘：非法值不会残留，再次加载是不动点。
        let disk = try #require(fixture.diskConfig)
        #expect(disk == config)
        let text = String(decoding: fixture.diskData, as: UTF8.self)
        #expect(!text.contains("javascript"))
        #expect(!text.contains("file:///"))
        #expect(ConfigStore.normalizeHomepages(config).1 == false)
        #expect(ConfigStore(configURL: fixture.url).config == config)
    }

    // MARK: Core 共享配置

    @Test
    func coreSnapshotCarriesHomepageIntact() throws {
        let fixture = try makeAlphaBeta()
        let home = try #require(ProviderHomepage.normalized(validRaw))
        let snapshot = fixture.store.coreSnapshot()
        #expect(members("Alpha", in: snapshot.config).map(\.homepage) == [home, home])
        #expect(members("Beta", in: snapshot.config).map(\.homepage) == [nil])

        let decoded = try JSONDecoder().decode(CoreConfigSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded == snapshot)
        #expect(members("Alpha", in: decoded.config).map(\.homepage) == [home, home])
    }

    @Test
    func coreEditRoundTripsSetsRenamesAndClears() throws {
        let fixture = try makeAlphaBeta(alphaHomepage: nil)
        let core = fixture.store
        let other = try #require(ProviderHomepage.normalized(otherRaw))
        let loose = try #require(ProviderHomepage.normalized(looseRaw))

        // 设置：未规范化的写法由 Core 规范化；应答快照与磁盘都带主页。
        let setSnapshot = try core.applyCoreEdit(coreEdit(core) { config in
            for i in config.remotes.indices where splitProviderModel(config.remotes[i].name).provider == "Alpha" {
                config.remotes[i].homepage = looseRaw
            }
        })
        #expect(members("Alpha", in: core.config).map(\.homepage) == [loose, loose])
        #expect(members("Alpha", in: setSnapshot.config).map(\.homepage) == [loose, loose])
        #expect(fixture.diskConfig?.remotes.compactMap(\.homepage) == [loose, loose])

        // 仅改名：未改动的主页随记录往返不丢。
        _ = try core.applyCoreEdit(coreEdit(core) { config in
            for i in config.remotes.indices where splitProviderModel(config.remotes[i].name).provider == "Alpha" {
                config.remotes[i].name = "Alpha Prime · \(config.remotes[i].model)"
            }
        })
        #expect(members("Alpha Prime", in: core.config).map(\.homepage) == [loose, loose])

        // 改名同时换主页。
        _ = try core.applyCoreEdit(coreEdit(core) { config in
            for i in config.remotes.indices
            where splitProviderModel(config.remotes[i].name).provider == "Alpha Prime" {
                config.remotes[i].name = "Alpha Two · \(config.remotes[i].model)"
                config.remotes[i].homepage = otherRaw
            }
        })
        #expect(members("Alpha Two", in: core.config).map(\.homepage) == [other, other])

        // 空串清空。
        _ = try core.applyCoreEdit(coreEdit(core) { config in
            for i in config.remotes.indices
            where splitProviderModel(config.remotes[i].name).provider == "Alpha Two" {
                config.remotes[i].homepage = ""
            }
        })
        #expect(members("Alpha Two", in: core.config).map(\.homepage) == [nil, nil])
        #expect(!String(decoding: fixture.diskData, as: UTF8.self).contains("homepage"))
    }

    @Test
    func coreEditDeletingProviderClearsHomepage() throws {
        let fixture = try makeAlphaBeta()
        let core = fixture.store
        _ = try core.applyCoreEdit(coreEdit(core) { config in
            config.remotes.removeAll { splitProviderModel($0.name).provider == "Alpha" }
        })
        #expect(members("Alpha", in: core.config).isEmpty)
        #expect(!String(decoding: fixture.diskData, as: UTF8.self).contains(validRaw))
    }

    @Test
    func coreRejectsInvalidHomepage() throws {
        for bad in invalidRaws {
            let fixture = try makeAlphaBeta()
            let core = fixture.store
            // 改动已有记录，或新增一条记录，两条路径都必须拦住。
            expectRejected(core, try coreEdit(core) { config in
                for i in config.remotes.indices where splitProviderModel(config.remotes[i].name).provider == "Beta" {
                    config.remotes[i].homepage = bad
                }
            })
            expectRejected(core, try coreEdit(core) { config in
                config.remotes.append(remote("Gamma", "g1", homepage: bad))
            })
        }
    }

    @Test
    func coreRejectsHomepageThatDiffersWithinOneProvider() throws {
        let fixture = try makeAlphaBeta()
        let core = fixture.store
        // 两个都合法但互不相同。
        expectRejected(core, try coreEdit(core) { config in
            setHomepage(&config, provider: "Alpha", model: "one", validRaw)
            setHomepage(&config, provider: "Alpha", model: "two", otherRaw)
        })
        // 只改一个成员。
        expectRejected(core, try coreEdit(core) { config in
            setHomepage(&config, provider: "Alpha", model: "one", otherRaw)
        })
        // 新增同供应商成员却不带主页。
        expectRejected(core, try coreEdit(core) { config in
            config.remotes.append(remote("Alpha", "three", key: CoreConfigRedaction.placeholder))
        })
        // 同供应商新成员带相同主页则放行。
        let home = try #require(ProviderHomepage.normalized(validRaw))
        _ = try core.applyCoreEdit(coreEdit(core) { config in
            config.remotes.append(remote("Alpha", "three", key: CoreConfigRedaction.placeholder,
                                         homepage: validRaw))
        })
        #expect(members("Alpha", in: core.config).map(\.homepage) == [home, home, home])
    }

    // MARK: 前端镜像 ⇄ Core

    @Test
    func mirrorEditsReachCoreAndStayInSync() async throws {
        let fixture = try makeAlphaBeta(alphaHomepage: nil)
        let (core, mirror) = (fixture.store, makeMirror(of: fixture))
        let other = try #require(ProviderHomepage.normalized(otherRaw))

        #expect(mirror.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                      extraHeaders: nil, homepage: otherRaw) == nil)
        await mirror.awaitCoreWrites()
        #expect(members("Alpha", in: core.config).map(\.homepage) == [other, other])
        #expect(mirror.config == core.coreSnapshot().config)

        // 新增模型继承；目录刷新（新增 + 移除）不丢。
        #expect(mirror.addModel(provider: "Alpha", model: "three") == nil)
        #expect(mirror.applyModelCatalogSelection(provider: "Alpha", choices: ["one", "two", "three"],
                                                  selected: ["two", "three"]) == nil)
        await mirror.awaitCoreWrites()
        let alpha = members("Alpha", in: core.config)
        #expect(Set(alpha.map(\.model)) == ["two", "three"])
        #expect(alpha.map(\.homepage) == [other, other])
        #expect(alpha.allSatisfy { $0.apiKey == "k" }, "占位符仍由 Core 还原真实密钥")

        // 重命名。
        #expect(mirror.updateProvider("Alpha", name: "Alpha Prime", apiEndpoints: nil, apiKey: nil,
                                      extraHeaders: nil) == nil)
        await mirror.awaitCoreWrites()
        #expect(members("Alpha Prime", in: core.config).map(\.homepage) == [other, other])

        // 清空，再删除。
        #expect(mirror.updateProvider("Alpha Prime", name: "Alpha Prime", apiEndpoints: nil, apiKey: nil,
                                      extraHeaders: nil, homepage: "") == nil)
        await mirror.awaitCoreWrites()
        #expect(members("Alpha Prime", in: core.config).map(\.homepage) == [nil, nil])
        #expect(mirror.updateProvider("Alpha Prime", name: "Alpha Prime", apiEndpoints: nil, apiKey: nil,
                                      extraHeaders: nil, homepage: validRaw) == nil)
        mirror.removeProvider("Alpha Prime")
        await mirror.awaitCoreWrites()
        #expect(members("Alpha Prime", in: core.config).isEmpty)
        #expect(!String(decoding: fixture.diskData, as: UTF8.self).contains("homepage"))
        #expect(mirror.configSaveError == nil)
        #expect(mirror.config == core.coreSnapshot().config)
    }

    @Test
    func mirrorRejectsInvalidHomepageLocallyWithoutTouchingCore() async throws {
        let fixture = try makeAlphaBeta()
        let (core, mirror) = (fixture.store, makeMirror(of: fixture))
        let mirrorBefore = mirror.config
        let coreBefore = core.config
        let revision = core.coreRevision

        for bad in invalidRaws {
            #expect(mirror.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil,
                                          extraHeaders: nil, homepage: bad) != nil)
        }
        await mirror.awaitCoreWrites()
        #expect(mirror.config == mirrorBefore)
        #expect(core.config == coreBefore)
        #expect(core.coreRevision == revision)
    }

    @Test
    func addModelRefusesAProviderWhoseHomepagesDisagree() throws {
        let fixture = try makeAlphaBeta()
        // 核心自身会统一主页，不一致只可能来自外来快照；镜像对未改动记录不做主页校验，但写入入口要拦。
        var snapshot = fixture.store.coreSnapshot()
        let index = try #require(snapshot.config.remotes.firstIndex { $0.model == "one" })
        snapshot.config.remotes[index].homepage = otherRaw
        let mirror = makeMirror(of: fixture, accepting: snapshot)
        let before = mirror.config

        #expect(mirror.addModel(provider: "Alpha", model: "three") != nil)
        #expect(mirror.config == before)
    }
}

// MARK: - 夹具：Core 编辑与镜像

private func setHomepage(_ config: inout AppConfig, provider: String, model: String, _ value: String?) {
    for i in config.remotes.indices
    where splitProviderModel(config.remotes[i].name).provider == provider && config.remotes[i].model == model {
        config.remotes[i].homepage = value
    }
}

@MainActor
private func coreEdit(_ core: ConfigStore, _ mutate: (inout AppConfig) -> Void) throws -> Data {
    let snapshot = core.coreSnapshot()
    var config = snapshot.config
    mutate(&config)
    return try JSONEncoder().encode(CoreConfigEdit(baseRevision: snapshot.revision, config: config))
}

/// 断言核心以 422 / invalid_config 拒绝了这次编辑，且配置、revision、磁盘文件都没有变化。
@MainActor
private func expectRejected(_ core: ConfigStore, _ body: Data,
                            sourceLocation: SourceLocation = #_sourceLocation) {
    let config = core.config
    let revision = core.coreRevision
    do {
        _ = try core.applyCoreEdit(body)
        Issue.record("edit was unexpectedly accepted", sourceLocation: sourceLocation)
    } catch let error as CoreConfigError {
        #expect(error.httpStatus == 422, sourceLocation: sourceLocation)
        #expect(error.code == "invalid_config", sourceLocation: sourceLocation)
        #expect(core.config == config, sourceLocation: sourceLocation)
        #expect(core.coreRevision == revision, sourceLocation: sourceLocation)
        #expect(CoreConfigErrorBody.message(from: error.responseBody) != nil, sourceLocation: sourceLocation)
    } catch {
        Issue.record("unexpected error: \(error)", sourceLocation: sourceLocation)
    }
}

/// 连接到 `fixture.store`（核心）的前端镜像：PUT 直接交给核心的 `applyCoreEdit`，不经 HTTP。
@MainActor
private func makeMirror(of fixture: Fixture, accepting snapshot: CoreConfigSnapshot? = nil) -> ConfigStore {
    let core = fixture.store
    let request: CoreConfigRequest = { path, method, body in
        try await MainActor.run { () throws -> Data in
            guard path == CoreConfigSync.path, method == "PUT", let body else { throw URLError(.badURL) }
            return try JSONEncoder().encode(core.applyCoreEdit(body))
        }
    }
    let anchor = fixture.directory.appendingPathComponent("mirror-anchor", isDirectory: true)
        .appendingPathComponent("config.json")
    let mirror = ConfigStore(remoteRequest: request,
                             usageStore: UsageStore(remoteRequest: { _, _, _ in Data() }),
                             configURL: anchor)
    mirror.acceptCoreSnapshot(snapshot ?? core.coreSnapshot(), port: 39999)
    return mirror
}
