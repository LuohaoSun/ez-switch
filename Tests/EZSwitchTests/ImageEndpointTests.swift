import Foundation
import Testing
@testable import EZSwitch

struct ImageEndpointTests {
    private let endpoint = ImageEndpoint(isEdit: true)
    private let type = "Multipart/Form-Data; boundary=\"Case+123\""

    @Test func routes() {
        #expect(ImageEndpoint.parse(path: "/v1/images/generations")?.isEdit == false)
        #expect(ImageEndpoint.parse(path: "/images/generations")?.suffix == "/images/generations")
        #expect(ImageEndpoint.parse(path: "/prefix/v1/images/edits") == endpoint)
        #expect(endpoint.suffix == "/images/edits")
        for path in ["/images/variations", "/v1/images/edits/", "/ximages/edits", "/?next=/images/edits"] {
            #expect(ImageEndpoint.parse(path: path) == nil)
        }
    }

    @Test func jsonKeepsPromptNestedFieldsAndNumbersByteForByte() throws {
        let json = #"{ "prompt":"escaped \"model\":\"demo\"", "x":[{"model":"demo"}], "mo\u0064el" : "de\u006do", "n":1.2345e+99 }"#
        let data = Data(json.utf8)
        #expect(try endpoint.model(in: data, contentType: "application/json; charset=UTF-8") == "demo")
        let output = try endpoint.rewrite(data, contentType: nil, model: "v/真实\"模型")
        let expected = json.replacingOccurrences(of: #""de\u006do""#, with: #""v/真实\"模型""#)
        #expect(output == Data(expected.utf8))
        #expect(try endpoint.model(in: output, contentType: nil) == "v/真实\"模型")
    }

    @Test func malformedOrAmbiguousJSON() {
        for json in [#"{"model":"x","mo\u0064el":"x"}"#, #"{"model":null,"model":"y"}"#,
                     #"{"model":"x","Model":"y"}"#, #"{"model":"x",}"#, #"{"model":42}"#,
                     #"{"model":"x\n"}"#, #"{"model":""}"#, #"{"data":{"model":"x"}}"#, "[]", "{"] {
            #expect(throws: ImageEndpoint.ParseError.self) {
                _ = try endpoint.model(in: Data(json.utf8), contentType: "application/json")
            }
        }
    }

    private func part(_ disposition: String, _ data: Data, headers: String = "") -> Data {
        Data("--Case+123\r\nContent-Disposition: form-data; \(disposition)\r\n\(headers)\r\n".utf8)
            + data + Data("\r\n".utf8)
    }

    private var close: Data { Data("--Case+123--\r\n".utf8) }
    private func modelPart(_ id: String) -> Data { part("name=\"model\"", Data(id.utf8)) }

    @Test func multipleImagesAndMaskAreNeverDecodedOrRewritten() throws {
        let bytes = Data([0, 255, 128, 13, 10]) + Data("demo\r\n--Case+123not-a-delimiter\r\n".utf8)
        let file = part(#"name="image[]"; filename="test;\"demo.png""#, bytes, headers: "Content-Type: image/png\r\n")
        let mask = part(#"name="mask"; filename="mask.png""#, bytes)
        let prompt = part("name=prompt", Data("demo".utf8))
        let original = file + file + modelPart("demo") + mask + prompt + close
        let expected = file + file + modelPart("real/image-1") + mask + prompt + close
        #expect(try endpoint.model(in: original, contentType: type) == "demo")
        let rewritten = try endpoint.rewrite(original, contentType: type, model: "real/image-1")
        #expect(rewritten == expected)
        #expect(try endpoint.model(in: rewritten, contentType: "multipart/form-data; boundary=Case+123") == "real/image-1")
    }

    @Test func invalidFormOrInjectedModel() {
        let m = modelPart("demo")
        for body in [m, close, m + m + close, m + close + m, modelPart("x\r\ny") + close,
                     part("name=model; name=other", Data("x".utf8)) + close,
                     part("name=model; filename=x", Data("x".utf8)) + close,
                     part("name=model", Data([255])) + close,
                     part("name=model", Data("x".utf8), headers: "Content-Disposition: form-data; name=model\r\n") + close] {
            #expect(throws: ImageEndpoint.ParseError.self) { _ = try endpoint.model(in: body, contentType: type) }
        }
        for contentType in ["text/plain", "multipart/form-data", type + "; boundary=foo", type + "\r\nInjected: x",
                            "multipart/form-data; boundary=\"Case+123", "multipart/form-data; boundary=case+123"] {
            #expect(throws: ImageEndpoint.ParseError.self) { _ = try endpoint.model(in: m + close, contentType: contentType) }
        }
        for id in ["", " ", "x\0", "x\r\n--Case+123", "--Case+123--"] {
            #expect(throws: ImageEndpoint.ParseError.self) { _ = try endpoint.rewrite(m + close, contentType: type, model: id) }
        }
    }
}
