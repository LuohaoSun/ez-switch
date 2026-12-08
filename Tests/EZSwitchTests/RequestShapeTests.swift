import Foundation
import Testing
@testable import EZSwitch

@Suite("Request shape")
struct RequestShapeTests {

    /// 把 JSON 文本转成 `JSONSerialization` 的字典形态，贴近 RouterServer 的真实入参。
    private func json(_ string: String) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: Data(string.utf8))) as! [String: Any]
    }

    // MARK: - Chat

    @Test
    func chatCountsEachReasoningFieldOnceOnAssistantMessages() {
        let body = json("""
        {"messages":[
          {"role":"assistant","reasoning_content":"a","reasoning":"b","thinking":"c"},
          {"role":"user","reasoning_content":"ignored"}
        ]}
        """)
        let shape = RequestShape.inspect(endpoint: .chat, parsed: body, bodyBytes: 100)
        #expect(shape.bodyBytes == 100)
        #expect(shape.messageCount == 2)
        // 同一 assistant 的三个字段各算一块；非 assistant 一律不计。
        #expect(shape.reasoningBlocks == 3)
    }

    @Test
    func chatCountsThinkingContentBlocks() {
        let body = json("""
        {"messages":[
          {"role":"assistant","content":[
            {"type":"thinking","thinking":"x"},
            {"type":"reasoning"},
            {"type":"text","text":"hi"}
          ]}
        ]}
        """)
        let shape = RequestShape.inspect(endpoint: .chat, parsed: body, bodyBytes: 10)
        #expect(shape.messageCount == 1)
        // thinking 与 reasoning 两种块各算一块；text 块不计。
        #expect(shape.reasoningBlocks == 2)
    }

    @Test
    func chatWithoutReasoningIsZeroAndMissingMessagesIsNil() {
        let plain = json(#"{"messages":[{"role":"assistant","content":"hi"}]}"#)
        let plainShape = RequestShape.inspect(endpoint: .chat, parsed: plain, bodyBytes: 5)
        #expect(plainShape.messageCount == 1)
        #expect(plainShape.reasoningBlocks == 0)

        let missing = RequestShape.inspect(endpoint: .chat, parsed: json(#"{"model":"x"}"#), bodyBytes: 5)
        #expect(missing.messageCount == nil)
        #expect(missing.reasoningBlocks == 0)
    }

    // MARK: - Responses

    @Test
    func responsesCountsReasoningItemsAndReasoningTextBlocks() {
        let body = json("""
        {"input":[
          {"type":"reasoning","summary":[]},
          {"type":"message","role":"assistant","content":[
            {"type":"reasoning_text","text":"a"},
            {"type":"reasoning","text":"b"},
            {"type":"output_text","text":"c"}
          ]},
          {"type":"message","role":"user","content":[{"type":"reasoning_text"}]}
        ]}
        """)
        let shape = RequestShape.inspect(endpoint: .responses, parsed: body, bodyBytes: 42)
        #expect(shape.messageCount == 3)
        // reasoning 项 1 块 + assistant message 的 reasoning_text/reasoning 各 1 块；
        // 末位 user message 的 reasoning_text 属于脏数据，不计。
        #expect(shape.reasoningBlocks == 3)
    }

    // MARK: - Anthropic Messages

    @Test
    func messagesCountsThinkingAndRedactedThinkingBlocks() {
        let body = json("""
        {"messages":[
          {"role":"assistant","content":[
            {"type":"thinking","thinking":"x"},
            {"type":"redacted_thinking","data":"y"},
            {"type":"text","text":"z"}
          ]},
          {"role":"user","content":[{"type":"thinking"}]}
        ]}
        """)
        let shape = RequestShape.inspect(endpoint: .messages, parsed: body, bodyBytes: 30)
        #expect(shape.messageCount == 2)
        #expect(shape.reasoningBlocks == 2)
    }

    // MARK: - Gemini

    @Test
    func geminiCountsThoughtPartsAndSignatures() {
        let body = json("""
        {"contents":[
          {"role":"model","parts":[
            {"thought":true,"text":"x"},
            {"thoughtSignature":"sig","text":"y"},
            {"text":"z"}
          ]},
          {"role":"user","parts":[{"text":"q"}]}
        ]}
        """)
        let shape = RequestShape.inspect(endpoint: .gemini, parsed: body, bodyBytes: 64)
        #expect(shape.messageCount == 2)
        #expect(shape.reasoningBlocks == 2)
    }

    // MARK: - 无法解析

    @Test
    func unparsedBodyKeepsBytesAndLeavesCountsNil() {
        let shape = RequestShape.inspect(endpoint: .chat, parsed: nil, bodyBytes: 1234)
        #expect(shape.bodyBytes == 1234)
        #expect(shape.messageCount == nil)
        #expect(shape.reasoningBlocks == nil)
    }
}
