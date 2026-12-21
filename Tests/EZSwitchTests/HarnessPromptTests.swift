import Foundation
import Testing
@testable import EZSwitch

@Suite("Harness prompt")
struct HarnessPromptTests {
    @Test(arguments: HarnessTarget.allCases)
    func agentAddsProviderAndVerifiesIt(target: HarnessTarget) {
        let endpoint = "http://127.0.0.1:8799" + target.endpointPath
        let prompt = HarnessPrompt.make(harness: target, endpoint: endpoint, modelIDs: ["ultra", "main", "sub"])
        #expect(prompt.contains("修改本机 \(target.displayName) 的配置，将 EZ Switch 添加为模型供应商"))
        #expect(prompt.contains("保留其他供应商"))
        #expect(prompt.contains("验证接入"))
        #expect(prompt.contains(endpoint))
        #expect(prompt.contains("ez-switch-local"))
        #expect(prompt.contains("路由 ID 有 ultra、main、sub"))
        #expect(!prompt.contains("只回复文本"))
        #expect(!prompt.contains("不要创建或修改文件"))
        switch target {
        case .codex:
            #expect(target.requiredEndpoint == .responses)
            #expect(prompt.contains("wire_api = \"responses\""))
            #expect(prompt.contains("base_url = \"http://127.0.0.1:8799/v1\""))
        case .claudeCode:
            #expect(target.requiredEndpoint == .messages)
            #expect(prompt.contains("ANTHROPIC_BASE_URL=http://127.0.0.1:8799 "))
            #expect(prompt.contains("ANTHROPIC_AUTH_TOKEN=ez-switch-local"))
            #expect(!prompt.contains("ANTHROPIC_MODEL"))
        case .opencode:
            #expect(prompt.contains("@ai-sdk/openai-compatible"))
            #expect(prompt.contains("baseURL = \"http://127.0.0.1:8799/v1\""))
        }
    }

    @Test(arguments: HarnessTarget.allCases)
    func discoversRoutesWhenListIsEmpty(target: HarnessTarget) {
        let endpoint = "http://127.0.0.1:8799" + target.endpointPath
        let prompt = HarnessPrompt.make(harness: target, endpoint: endpoint, modelIDs: [])
        #expect(prompt.contains("http://127.0.0.1:8799/v1/models"))
        #expect(!prompt.contains("<model-id>"))
    }

    @Test(arguments: HarnessTarget.allCases)
    func leavesModelChoiceToUser(target: HarnessTarget) {
        for ids in [["ultra", "main"], ["ultra", "sub"], ["main"], []] {
            let prompt = HarnessPrompt.make(harness: target, endpoint: "http://localhost" + target.endpointPath, modelIDs: ids)
            #expect(!prompt.contains("优先使用"))
            #expect(prompt.contains("保持现有默认供应商和默认模型不变"))
            #expect(prompt.contains("先问我选哪个路由 ID"))
            #expect(prompt.contains("main") == ids.contains("main"))
        }
    }
}
