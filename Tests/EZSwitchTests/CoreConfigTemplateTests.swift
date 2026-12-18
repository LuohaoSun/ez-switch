import Foundation
import Testing
@testable import EZSwitch

@MainActor struct CoreConfigTemplateTests {
    private func remote(_ model: String) -> RemoteModel {
        RemoteModel(id: UUID(), name: "Example · \(model)", apiKey: "fixture",
                    model: model, extraHeaders: ["X-Test": "fixture-header"],
                    apiEndpoints: .all(baseURL: "https://example.org/v1"))
    }

    @Test func templateMapIsOptionalAndSurvivesWireFormat() throws {
        let original = CoreConfigEdit(baseRevision: 1, config: AppConfig())
        let oldData = try JSONEncoder().encode(original)
        #expect(!String(decoding: oldData, as: UTF8.self).contains("templates"))
        #expect(try JSONDecoder().decode(CoreConfigEdit.self, from: oldData) == original)
        var mapped = original
        mapped.templates = [UUID(): UUID()]
        let data = try JSONEncoder().encode(mapped)
        #expect(try JSONDecoder().decode(CoreConfigEdit.self, from: data) == mapped)
    }

    @Test func replacingEveryRecordCanRetainConnectionWithoutReusingIDs() throws {
        for (prior, next) in [("", "first"), ("old", "new"), ("last", "")] {
            let source = remote(prior)
            let target = remote(next)
            let current = AppConfig(remotes: [source])
            let incoming = CoreConfigRedaction.redact(AppConfig(remotes: [target]))
            #expect(throws: CoreConfigError.self) { _ = try CoreConfigRedaction.restore(incoming, from: current) }
            let edit = CoreConfigEdit(baseRevision: 1, config: incoming, templates: [target.id: source.id])
            let plan = try CoreConfigPlanner.plan(edit, current: current, registry: .builtIn)
            #expect(plan.candidate.remotes == [target])
        }
    }

    @Test func rejectChangedConnectionsMovedSourcesAndInvalidMappings() throws {
        let source = remote("original")
        let current = AppConfig(remotes: [source])
        let target = CoreConfigRedaction.redact(remote("new"))
        let map = [target.id: source.id]
        func reject(_ records: [RemoteModel], _ templates: [UUID: UUID]) {
            let config = AppConfig(remotes: records)
            #expect(throws: CoreConfigError.self) {
                _ = try CoreConfigRedaction.restore(config, from: current, templates: templates)
            }
        }
        let changes: [(inout RemoteModel) -> Void] = [
            { $0.name = "Another · new" },
            { $0.apiEndpoints.chat.baseURL = "https://other.example.org/v1" },
            { $0.apiEndpoints.chat.baseURL = "https://example.org/v2" },
            { $0.source = RemoteSource(rawValue: "different") },
            { $0.extraHeaders = [:] },
            { $0.apiKey = "different" },
            { $0.homepage = "https://example.org" }
        ]
        for change in changes {
            var changed = target
            change(&changed)
            reject([changed], map)
        }
        var moved = CoreConfigRedaction.redact(source)
        moved.name = "Moved · original"
        reject([target, moved], map)
        reject([target], [UUID(): source.id])
        reject([target], [target.id: UUID()])
        reject([target], [target.id: target.id])
        reject([CoreConfigRedaction.redact(source)], [source.id: source.id])
    }
}
