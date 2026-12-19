import Foundation
import Testing
@testable import EZSwitch

@MainActor struct ImagesEndpointConfigTests {
    private let base = "https://images.example.org/v1"

    private func remote() -> RemoteModel {
        RemoteModel(id: UUID(), name: "Pictures · draw", apiKey: "fixture-key", model: "draw",
                    extraHeaders: ["X-Test": "one"], apiEndpoints: .enabled([.images], baseURL: base))
    }

    @Test func legacyProvidersNeverEnableImagesImplicitly() throws {
        let json = #"{"chat":{"enabled":true,"baseURL":"https://api.example.org/v1"}}"#
        let old = try JSONDecoder().decode(APIEndpointSettings.self, from: Data(json.utf8))
        #expect(old.images == .disabled)
        #expect(APIEndpointSettings.all(baseURL: base).images == .disabled)
        #expect(!RemoteModel.legacyMigrationKinds.contains(.images))
        #expect(try !CoreHealth(data: Data(#"{"version":"2.0.7"}"#.utf8)).supportsImages)
        let health = try CoreHealth(data: Data(#"{"version":"2.0.8","capabilities":["images","providerCatalog"]}"#.utf8))
        #expect(health.supportsImages && health.supportsProviderCatalog)
    }

    @Test func independentImagesSettingsRoundTripAndValidate() throws {
        var settings = remote().apiEndpoints
        #expect(settings.enabledKinds == [.images])
        #expect(ConfigStore.validateEndpoints(settings) == nil)
        EndpointSettingsEditorLogic.setEndpointEnabled(false, .images, &settings)
        #expect(settings.enabledKinds.isEmpty && settings.images.baseURL == base)
        EndpointSettingsEditorLogic.setEndpointEnabled(true, .images, &settings)
        #expect(settings.enabledKinds == [.images])
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(APIEndpointSettings.self, from: data) == settings)
        for suffix in ["/images", "/images/generations/", "/images/edits"] {
            settings.images.baseURL = base + suffix
            #expect(ConfigStore.validateEndpoints(settings)?.contains("Images") == true)
        }
    }

    @Test func imagesOnlyCatalogUsesBearerAndVersionedModelsPath() throws {
        let item = remote()
        #expect(item.endpointSummary == "Images")
        #expect(item.endpointBaseURLs == [base])
        #expect(ProviderModelCatalog.catalogKind(for: item) == .images)
        let request = try ProviderModelCatalog.request(for: item)
        #expect(request.url?.absoluteString == base + "/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
        #expect(request.value(forHTTPHeaderField: "X-Test") == "one")
        let preset = try #require(ProviderPreset.all.first { $0.id == "openai" })
        #expect(preset.endpoints.images == EndpointSetting(enabled: true, baseURL: "https://api.openai.com/v1"))
    }

    @Test func savedCredentialsCannotMoveToNewImageOrigin() throws {
        let original = AppConfig(remotes: [remote()])
        var client = CoreConfigRedaction.redact(original)
        #expect(CoreConfigRedaction.containsPlaceholder(client.remotes[0]))
        #expect(try CoreConfigRedaction.restore(client, from: original) == original)
        client.remotes[0].apiEndpoints.images.baseURL = "https://elsewhere.example/v1"
        #expect(throws: CoreConfigError.self) {
            _ = try CoreConfigRedaction.restore(client, from: original)
        }
    }
}
