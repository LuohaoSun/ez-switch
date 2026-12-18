import Foundation
import Testing
@testable import EZSwitch

struct ImageOutputCounterTests {
    private func check(_ text: String, gemini: Bool = false, stream: Bool = false, count: Int) {
        let data = Data(text.utf8)
        for stride in [1, 2, 7, 31, data.count] {
            var counter = ImageOutputCounter(gemini: gemini, streaming: stream)
            var start = 0
            while start < data.count {
                let end = min(start + stride, data.count)
                counter.append(data[start..<end])
                start = end
            }
            #expect(counter.finish() == count)
            #expect(counter.finish() == count)
        }
    }

    @Test func openAIJSONCountsOnePerOutputAndIgnoresUnrelatedFields() {
        check(#"{"created":42,"data":[{"b64_json":"YWJjZA==","revised_prompt":"say \"url\""},{"url":"https:\/\/example.org\/out.png"},{"url":"a","b64_json":"b"},{"url":""},{"b64_json":null},{"url":false}],"input":{"url":"ignore"}}"#, count: 3)
        check(#"{"data":[{"url":"one"},{"url":"one"}]}"#, count: 2)
        check(#"{"data":[{"url":"unfinished"}]"#, count: 0)
        check(#"{"error":{"message":"failed"},"data":[{"url":"one"}]}"#, count: 0)
    }

    @Test func geminiImagesOnly() {
        let response = #"{"candidates":[{"content":{"parts":[{"inlineData":{"data":"YQ==","mimeType":"image/png"}},{"inline_data":{"mime_type":"IMAGE/jpeg","data":"Yg=="}},{"inlineData":{"mimeType":"audio/mp3","data":"Yw=="}},{"fileData":{"fileUri":"gs://bucket/out","mimeType":"image/webp"}},{"thought":true,"inlineData":{"mimeType":"image/png","data":"ZA=="}}]}},{"content":{"parts":[{"file_data":{"mime_type":"image/png","file_uri":"gs://out"}},{"text":"图片"}]}}]}"#
        check(response, gemini: true, count: 4)
        check("[\(response),\(response)]", gemini: true, count: 4)
        check("data: \(response)\n\ndata: \(response)\n\n", gemini: true, stream: true, count: 4)
        check(response, count: 0)
    }

    @Test func completedSSEOnlyIncludingFinalUnterminatedEvent() {
        let stream = [
            ": keepalive", "", "event: image_generation.partial_image", #"data: {"b64_json":"preview"}"#, "",
            #"data: {"type":"image_edit.partial_image","b64_json":"preview2"}"#, "",
            "event: image_generation.completed", "data: {", #"data: "b64_json":"a"}"#, "",
            #"data:{"type":"image_generation.completed","b64_json":"a"}"#, "",
            #"data:{"type":"image_edit.completed","b64_json":"b"}"#, "",
            #"data:{"data":[{"b64_json":"a"},{"b64_json":"b"},{"url":"new"}]}"#, "",
            "data: [DONE]"
        ].joined(separator: "\r\n")
        check(stream, stream: true, count: 3)
        check(#"data: {"type":"image_edit.completed","url":"https://example.org/out.png"}"#, stream: true, count: 1)
    }

    @Test func base64CanExceedMetadataBudget() {
        for stream in [false, true] {
            var counter = ImageOutputCounter(gemini: false, streaming: stream)
            if stream { counter.append(Data("data: ".utf8)) }
            counter.append(Data("{\"data\":[{\"b64_json\":\"".utf8))
            let block = Data(repeating: 65, count: 8192)
            for _ in 0..<160 { counter.append(block) }
            counter.append(Data("\"},{\"url\":\"second\"}],\"usage\":{\"input_tokens\":18,\"output_tokens\":1200}}".utf8))
            #expect(counter.finish() == 2)
            #expect(counter.tokens.input == 18 && counter.tokens.output == 1200)
        }
    }

    @Test func geminiResponseModalities() {
        #expect(ImageOutputCounter.isGeminiImageRequest(["generationConfig": ["responseModalities": ["TEXT", "IMAGE"]]]))
        #expect(ImageOutputCounter.isGeminiImageRequest(["generation_config": ["response_modalities": ["image"]]]))
        #expect(!ImageOutputCounter.isGeminiImageRequest(["generationConfig": ["responseModalities": ["TEXT"]]]))
        #expect(!ImageOutputCounter.isGeminiImageRequest(nil))
    }
}
