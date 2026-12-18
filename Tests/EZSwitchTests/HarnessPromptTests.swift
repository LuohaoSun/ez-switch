import Foundation
import Testing
@testable import EZSwitch

@Suite("Harness prompt")
struct HarnessPromptTests {
    @Test
    func promptsUseCompatibleProtocolAndDefaultModel() {
        #expect(HarnessTarget.codex.requiredEndpoint == .responses)
        #expect(HarnessTarget.claudeCode.requiredEndpoint == .messages)
        #expect(HarnessTarget.codex.endpointPath == "/v1")
        #expect(HarnessTarget.opencode.endpointPath == "/v1")
        #expect(HarnessTarget.claudeCode.endpointPath.isEmpty)
        let codex = HarnessPrompt.make(harness: .codex, endpoint: "http://localhost/v1", modelIDs: ["ultra", "main"])
        #expect(codex.contains("默认模型为 main"))
        #expect(codex.contains("wire_api = \"responses\""))
        let claude = HarnessPrompt.make(harness: .claudeCode, endpoint: "http://localhost", modelIDs: ["ultra"])
        #expect(claude.contains("默认模型为 ultra"))
        #expect(claude.contains("ANTHROPIC_BASE_URL"))
        #expect(claude.contains("ANTHROPIC_AUTH_TOKEN"))
    }

    @Test
    func promptContainsDynamicEndpointAndModel() {
        let prompt = HarnessPrompt.make(
            harness: .codex,
            endpoint: "http://127.0.0.1:8799/v1",
            modelIDs: ["main", "ultra", "sub"]
        )

        #expect(prompt.contains("Codex 的配置示例和手动接入步骤"))
        #expect(prompt.contains("- 端点：http://127.0.0.1:8799/v1"))
        #expect(prompt.contains("- 密钥：任意占位符（例如 ez-switch-local）"))
        #expect(prompt.contains("- 模型：main、ultra、sub"))
        #expect(prompt.contains("不要创建或修改文件"))
        #expect(!prompt.contains("请修改"))
        #expect(!prompt.contains("当前 harness"))
        #expect(!prompt.contains("EZ Switch"))
    }

    @Test
    func promptUsesPlaceholderWhenNoModelIsAvailable() {
        let prompt = HarnessPrompt.make(
            harness: .claudeCode,
            endpoint: "http://127.0.0.1:8788",
            modelIDs: []
        )

        #expect(prompt.contains("Claude Code 的配置示例和手动接入步骤"))
        #expect(prompt.contains("- 模型：<model-id>"))
        #expect(prompt.contains("不要创建或修改文件"))
        #expect(!prompt.contains("请修改"))
    }

    @Test
    func promptNamesOpenCodeDirectly() {
        let modelIDs = ["ultra", "main", "sub"]
        let prompt = HarnessPrompt.make(
            harness: .opencode,
            endpoint: "http://127.0.0.1:8788/v1",
            modelIDs: modelIDs
        )

        #expect(prompt.contains("OpenCode 的配置示例和手动接入步骤"))
        #expect(prompt.contains("EZ Switch 供应商"))
        #expect(prompt.contains("- 模型：ultra、main、sub"))
        for modelID in modelIDs {
            #expect(prompt.contains(modelID))
        }
        #expect(prompt.contains("http://127.0.0.1:8788/v1"))
        #expect(prompt.contains("保留现有供应商"))
    }

    @Test(arguments: HarnessTarget.allCases)
    func templatesOnlyRequestText(target: HarnessTarget) {
        let prompt = HarnessPrompt.make(harness: target, endpoint: "http://localhost", modelIDs: [])
        #expect(prompt.contains("<model-id>"))
        #expect(prompt.contains("只回复文本，不要执行命令，不要创建或修改文件"))
        #expect(!prompt.contains("先备份再修改"))
    }
}
