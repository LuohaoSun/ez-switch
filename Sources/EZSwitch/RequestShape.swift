import Foundation

/// 一次入站请求的形状摘要：只读取、不保留正文。
struct RequestShape: Codable, Equatable, Sendable {
    /// 原始请求体字节数（未解压）。
    var bodyBytes: Int
    /// messages / input / contents 的条目数；请求体无法解析时为 nil。
    var messageCount: Int? = nil
    /// 历史里出现的推理块个数；请求体无法解析时为 nil。
    var reasoningBlocks: Int? = nil
    /// 只记录图片操作和最终张数，不保存提示词、URL 或图片内容。
    var imageOperation: String? = nil
    var imageCount: Int? = nil

    /// Gemini 请求体超过该字节数就不再解析（多为内联图片），只记录字节数。
    static let geminiParseLimit = 2 * 1024 * 1024

    static func inspect(endpoint: EndpointKind, parsed: [String: Any]?, bodyBytes: Int) -> RequestShape {
        // 请求体解析失败时只保留字节数，计数未知（不猜 0）。
        guard let parsed else { return RequestShape(bodyBytes: bodyBytes) }
        switch endpoint {
        case .images: return RequestShape(bodyBytes: bodyBytes)
        case .chat:
            let messages = parsed["messages"] as? [Any]
            return RequestShape(bodyBytes: bodyBytes,
                                messageCount: messages?.count,
                                reasoningBlocks: messages?.reduce(0) { $0 + chatReasoningBlocks(in: $1) } ?? 0)
        case .responses:
            let input = parsed["input"] as? [Any]
            return RequestShape(bodyBytes: bodyBytes,
                                messageCount: input?.count,
                                reasoningBlocks: input?.reduce(0) { $0 + responsesReasoningBlocks(in: $1) } ?? 0)
        case .messages:
            let messages = parsed["messages"] as? [Any]
            return RequestShape(bodyBytes: bodyBytes,
                                messageCount: messages?.count,
                                reasoningBlocks: messages?.reduce(0) { $0 + anthropicReasoningBlocks(in: $1) } ?? 0)
        case .gemini:
            let contents = parsed["contents"] as? [Any]
            return RequestShape(bodyBytes: bodyBytes,
                                messageCount: contents?.count,
                                reasoningBlocks: contents?.reduce(0) { $0 + geminiReasoningBlocks(in: $1) } ?? 0)
        }
    }

    // MARK: - 各协议的历史推理块计数

    /// Chat：只看 assistant 历史。三个推理字段各算一块；content 里的 thinking/reasoning 块逐个算。
    private static func chatReasoningBlocks(in message: Any) -> Int {
        guard let message = message as? [String: Any],
              message["role"] as? String == "assistant" else { return 0 }
        var blocks = 0
        for key in ["reasoning_content", "reasoning", "thinking"] {
            if let text = message[key] as? String, !text.isEmpty { blocks += 1 }
        }
        return blocks + contentBlocks(in: message["content"], types: ["thinking", "reasoning"])
    }

    /// Responses：reasoning 项各算一块；message 的 reasoning_text/reasoning 内容块逐个算。
    private static func responsesReasoningBlocks(in item: Any) -> Int {
        guard let item = item as? [String: Any] else { return 0 }
        let type = item["type"] as? String
        if type == "reasoning" { return 1 }
        // 只认 assistant 侧；用户消息里出现同名字段属于脏数据，不计。
        guard item["role"] as? String == "assistant" else { return 0 }
        return contentBlocks(in: item["content"], types: ["reasoning_text", "reasoning"])
    }

    /// Anthropic：只看 assistant 历史里的 thinking / redacted_thinking 块。
    private static func anthropicReasoningBlocks(in message: Any) -> Int {
        guard let message = message as? [String: Any],
              message["role"] as? String == "assistant" else { return 0 }
        return contentBlocks(in: message["content"], types: ["thinking", "redacted_thinking"])
    }

    /// Gemini：parts 里 thought 为真或带 thoughtSignature 的 part 各算一块。
    private static func geminiReasoningBlocks(in content: Any) -> Int {
        guard let content = content as? [String: Any],
              let parts = content["parts"] as? [Any] else { return 0 }
        return parts.reduce(0) { total, part in
            guard let part = part as? [String: Any] else { return total }
            let thought = (part["thought"] as? Bool) == true
            let signature = (part["thoughtSignature"] as? String).map { !$0.isEmpty } ?? false
            return total + (thought || signature ? 1 : 0)
        }
    }

    /// content 数组里 type 命中的块数；content 不是数组时为 0。
    private static func contentBlocks(in content: Any?, types: Set<String>) -> Int {
        guard let blocks = content as? [Any] else { return 0 }
        return blocks.reduce(0) { total, block in
            guard let block = block as? [String: Any],
                  let type = block["type"] as? String else { return total }
            return total + (types.contains(type) ? 1 : 0)
        }
    }
}
