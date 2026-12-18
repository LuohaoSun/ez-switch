import Foundation

/// Counts final output images only. The response stream itself is never buffered here.
struct ImageOutputCounter {
    private let gemini: Bool
    private let streaming: Bool
    private var json = ImageJSONProjection()
    private var count = 0
    private var finished = false
    private var usage: UsageParser
    var tokens: UsageTokens { usage.snapshot }
    // The same output can arrive in a completion event and in a final summary.
    private var seen: [String: Int] = [:]

    private enum Field { case name, data, event, ignored }
    private var field = Field.name
    private var fieldName: [UInt8] = []
    private var eventName: [UInt8] = []
    private var previousCR = false

    init(gemini: Bool, streaming: Bool) {
        self.gemini = gemini
        self.streaming = streaming
        usage = UsageParser(source: gemini ? .gemini : .responses, streaming: streaming)
    }

    static func isGeminiImageRequest(_ parsed: [String: Any]?) -> Bool {
        guard let config = (parsed?["generationConfig"] ?? parsed?["generation_config"]) as? [String: Any],
              let modes = (config["responseModalities"] ?? config["response_modalities"]) as? [String] else { return false }
        return modes.contains { $0.uppercased() == "IMAGE" }
    }

    mutating func append(_ data: Data) {
        guard !finished else { return }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            if streaming {
                for byte in bytes { consumeSSE(byte) }
            } else {
                for byte in bytes { json.append(byte) }
            }
        }
    }

    mutating func finish() -> Int {
        if !finished {
            consumeDocument()
            seen.removeAll()
            finished = true
        }
        return count
    }

    // Parse SSE control fields separately so even a multi-megabyte data line is processed incrementally.
    private mutating func consumeSSE(_ byte: UInt8) {
        let skipLF = previousCR && byte == 10
        previousCR = byte == 13
        if skipLF { return }
        if byte == 10 || byte == 13 {
            if field == .name && fieldName.isEmpty { consumeDocument() }
            if field == .data { json.append(10) }
            fieldName.removeAll(keepingCapacity: true)
            field = .name
            return
        }
        switch field {
        case .name:
            if byte == 58 {
                switch String(decoding: fieldName, as: UTF8.self) {
                case "data": field = .data
                case "event": field = .event; eventName.removeAll(keepingCapacity: true)
                default: field = .ignored
                }
            } else if fieldName.count < 8 { fieldName.append(byte) }
            else { field = .ignored }
        case .event:
            if eventName.count < 128 { eventName.append(byte) }
        case .data: json.append(byte)
        case .ignored: break
        }
    }

    private mutating func consumeDocument() {
        defer { json = ImageJSONProjection(); eventName.removeAll(keepingCapacity: true) }
        guard let object = json.object else { return }
        if let root = object as? [String: Any] {
            consume(root, cumulative: streaming)
        } else if gemini, let array = object as? [[String: Any]] {
            for root in array { consume(root, cumulative: true) }
        }
    }

    private mutating func consume(_ root: [String: Any], cumulative: Bool) {
        guard root["error"] == nil else { return }
        usage.apply(root)
        let event = String(decoding: eventName, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let type = root["type"] as? String ?? ""
        guard ![event, type].contains(where: { $0.contains("partial") || $0.contains("preview") || $0.contains("failed") }) else { return }

        var outputs: [String] = []
        if gemini {
            for candidate in root["candidates"] as? [[String: Any]] ?? [] {
                guard let content = candidate["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]] else { continue }
                for part in parts where part["thought"] as? Bool != true {
                    let inline = part["inlineData"] ?? part["inline_data"]
                    let file = part["fileData"] ?? part["file_data"]
                    guard let blob = (inline ?? file) as? [String: Any],
                          let mime = (blob["mimeType"] ?? blob["mime_type"]) as? String,
                          mime.lowercased().hasPrefix("image/"),
                          let key = (inline != nil ? blob["data"] : blob["fileUri"] ?? blob["file_uri"]) as? String,
                          !key.isEmpty else { continue }
                    outputs.append(key)
                }
            }
        } else {
            let completed = [type, event].contains { $0.hasSuffix(".completed") || $0 == "completed" }
            if let items = root["data"] as? [[String: Any]] {
                for item in items {
                    if let key = Self.output(item) { outputs.append(key) }
                }
            } else if streaming && completed, let key = Self.output(root) {
                outputs.append(key)
            }
        }
        guard cumulative else { count = outputs.count; return }
        // Preserve multiplicity within a single response, but ignore retransmitted cumulative events.
        var occurrences: [String: Int] = [:]
        for key in outputs {
            occurrences[key, default: 0] += 1
            let n = occurrences[key, default: 0]
            if n > seen[key, default: 0], seen.count < 4096 || seen[key] != nil {
                seen[key] = n
                count += 1
            }
        }
    }

    private static func output(_ item: [String: Any]) -> String? {
        for name in ["b64_json", "url"] {
            if let key = item[name] as? String, !key.isEmpty { return key }
        }
        return nil
    }
}

/// Keep JSON structure, keys, MIME and event types. Replace string values (including images,
/// URLs, text and prompts) with nonempty fingerprints for counting. Limit applies to metadata only.
private struct ImageJSONProjection {
    private var bytes = Data()
    private var overflow = false
    private var inString = false
    private var escaped = false
    private var afterColon = false
    private var literal = false
    private var stringStart = 0
    private var key = ""
    private var hash: UInt64 = 0
    private var nonempty = false

    var object: Any? {
        guard !overflow, !inString, !bytes.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: bytes)
    }

    mutating func append(_ byte: UInt8) {
        guard !overflow else { return }
        if inString && (byte != 34 || escaped) {
            escaped = !escaped && byte == 92
            if literal {
                if bytes.count - stringStart < 128 { bytes.append(byte) }
            } else {
                hash = (hash ^ UInt64(byte)) &* 1099511628211
                if byte > 32 { nonempty = true }
            }
            return
        }
        if bytes.count >= 256 * 1024 { overflow = true; return }
        if inString {
            if !afterColon { key = String(decoding: bytes[stringStart...], as: UTF8.self) }
            if !literal && nonempty { bytes.append(contentsOf: String(hash, radix: 16).utf8) }
            inString = false
        } else if byte == 34 {
            inString = true
            stringStart = bytes.count + 1
            literal = !afterColon || key == "mimeType" || key == "mime_type" || key == "type"
            hash = 14695981039346656037
            nonempty = false
        } else if byte > 32 {
            afterColon = byte == 58
        }
        bytes.append(byte)
    }
}
