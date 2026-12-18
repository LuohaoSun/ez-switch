import Foundation

/// Images 的 model 在 JSON 顶层或独立的表单字段中。重写时仅替换该值对应的原始字节。
struct ImageEndpoint: Equatable, Sendable {
    let isEdit: Bool
    var suffix: String { isEdit ? "/images/edits" : "/images/generations" }

    enum ParseError: LocalizedError {
        case malformed, contentType, model

        var errorDescription: String? {
            switch self {
            case .malformed: return "图片请求的 JSON 或 multipart 格式无效"
            case .contentType: return "图片请求需要 application/json 或带有效 boundary 的 multipart/form-data"
            case .model: return "图片请求需要唯一且有效的 model 字段"
            }
        }
    }

    static func parse(path: String) -> ImageEndpoint? {
        let path = path.lowercased()
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#") else { return nil }
        if path.hasSuffix("/images/generations") { return Self(isEdit: false) }
        if path.hasSuffix("/images/edits") { return Self(isEdit: true) }
        return nil
    }

    private struct Field {
        let value: String
        let range: Range<Data.Index>
        let boundary: String?
    }

    func model(in body: Data, contentType: String?) throws -> String {
        try field(in: body, contentType: contentType).value
    }

    func rewrite(_ body: Data, contentType: String?, model: String) throws -> Data {
        let field = try field(in: body, contentType: contentType)
        try Self.validate(model, boundary: field.boundary)
        let replacement: Data
        if field.boundary != nil {
            replacement = Data(model.utf8)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            replacement = try encoder.encode(model)
        }
        var result = body
        result.replaceSubrange(field.range, with: replacement)
        return result
    }

    private static func validate(_ model: String, boundary: String?) throws {
        guard !model.isEmpty, model == model.trimmingCharacters(in: .whitespacesAndNewlines),
              model.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw ParseError.model }
        if let boundary, model.hasPrefix("--" + boundary) { throw ParseError.model }
    }

    private func field(in body: Data, contentType: String?) throws -> Field {
        let (type, parameters) = try Self.parameters(contentType ?? "application/json")
        let field: Field
        switch type {
        case "application/json":
            guard (parameters["charset"] ?? "utf-8").lowercased() == "utf-8" else { throw ParseError.contentType }
            field = try Self.jsonField(body)
        case "multipart/form-data":
            guard let boundary = parameters["boundary"], (1...70).contains(boundary.utf8.count),
                  !boundary.hasSuffix(" "), boundary.utf8.allSatisfy({ byte in
                      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                          || "'()+_,-./:=? ".utf8.contains(byte)
                  }) else { throw ParseError.contentType }
            field = try Self.multipartField(body, boundary: boundary)
        default: throw ParseError.contentType
        }
        try Self.validate(field.value, boundary: field.boundary)
        return field
    }

    // Foundation 解码字典会合并重复键。验证完整 JSON 后再定位顶层键，连转义拼出的 model 也只允许一次。
    private static func jsonField(_ body: Data) throws -> Field {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw ParseError.malformed }
        guard let model = object["model"] as? String else { throw ParseError.model }
        var range: Range<Int>?
        try body.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var i = 0, depth = 0
            var previous: UInt8 = 0
            var awaitingModel = false
            while i < bytes.count {
                let c = bytes[i]
                i += 1
                switch c {
                case 9, 10, 13, 32: continue
                case 123, 91: depth += 1
                case 125, 93:
                    guard previous != 44 else { throw ParseError.malformed }
                    depth -= 1
                case 34:
                    let start = i - 1
                    while i < bytes.count && bytes[i] != 34 { i += bytes[i] == 92 ? 2 : 1 }
                    guard i < bytes.count else { throw ParseError.malformed }
                    i += 1
                    guard depth == 1 else { break }
                    let token = (body.startIndex + start)..<(body.startIndex + i)
                    if previous == 123 || previous == 44 {
                        guard let key = try? JSONDecoder().decode(String.self, from: body[token]) else { throw ParseError.malformed }
                        guard key.lowercased() != "model" || (key == "model" && range == nil) else { throw ParseError.model }
                        awaitingModel = key == "model"
                    } else if awaitingModel {
                        guard previous == 58, range == nil else { throw ParseError.model }
                        range = token
                        awaitingModel = false
                    }
                default: break
                }
                if awaitingModel && c != 34 && c != 58 { throw ParseError.model }
                previous = c
            }
        }
        guard let range else { throw ParseError.model }
        return Field(value: model, range: range, boundary: nil)
    }

    private static let tokenChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")

    /// 按 MIME 参数语法读取 quoted-string，文件名里的分号、引号不应被当成字段分隔符。
    private static func parameters(_ raw: String) throws -> (String, [String: String]) {
        guard !raw.contains(where: \.isNewline), !raw.utf8.contains(0) else { throw ParseError.malformed }
        let scanner = Scanner(string: raw)
        scanner.charactersToBeSkipped = nil
        func trim() { _ = scanner.scanCharacters(from: .whitespaces) }
        guard let head = scanner.scanUpToString(";") else { throw ParseError.malformed }
        var fields: [String: String] = [:]
        while !scanner.isAtEnd {
            guard scanner.scanString(";") != nil else { throw ParseError.malformed }
            trim()
            guard let name = scanner.scanCharacters(from: tokenChars)?.lowercased(), fields[name] == nil,
                  !name.hasPrefix("name*"), !name.hasPrefix("boundary*") else { throw ParseError.malformed }
            trim()
            guard scanner.scanString("=") != nil else { throw ParseError.malformed }
            trim()
            if scanner.scanString("\"") != nil {
                var value = ""
                while scanner.scanString("\"") == nil {
                    _ = scanner.scanString("\\")
                    guard let ch = scanner.scanCharacter() else { throw ParseError.malformed }
                    value.append(ch)
                }
                fields[name] = value
            } else {
                guard let value = scanner.scanCharacters(from: tokenChars) else { throw ParseError.malformed }
                fields[name] = value
            }
            trim()
        }
        return (head.trimmingCharacters(in: .whitespaces).lowercased(), fields)
    }

    private static func isModelPart(_ data: Data) throws -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { throw ParseError.malformed }
        var headers: [String: String] = [:]
        for line in text.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].unicodeScalars.allSatisfy(tokenChars.contains),
                  !line.contains(where: \.isNewline), !line.utf8.contains(0) else { throw ParseError.malformed }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw ParseError.malformed }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let disposition = headers["content-disposition"],
              headers["content-type"]?.lowercased().hasPrefix("multipart/") != true else { throw ParseError.malformed }
        let (type, params) = try parameters(disposition)
        guard type == "form-data", let name = params["name"], !name.isEmpty else { throw ParseError.malformed }
        guard name.lowercased() == "model" else { return false }
        guard name == "model", !params.keys.contains(where: { $0.hasPrefix("filename") }),
              headers["content-transfer-encoding"] == nil, headers["content-encoding"] == nil else { throw ParseError.model }
        return true
    }

    private static func multipartField(_ body: Data, boundary: String) throws -> Field {
        let delimiter = Data(("--" + boundary).utf8)
        let newline = Data("\r\n".utf8)
        let marker = newline + delimiter
        let separator = newline + newline
        let close = Data("--".utf8)
        guard body.starts(with: delimiter) else { throw ParseError.malformed }
        var cursor = body.startIndex + delimiter.count
        var field: Field?
        while !body[cursor...].starts(with: close) {
            guard body[cursor...].starts(with: newline) else { throw ParseError.malformed }
            cursor += newline.count
            let limit = min(body.endIndex, cursor + 16_384)
            guard let end = body.range(of: separator, in: cursor..<limit) else { throw ParseError.malformed }
            let isModel = try isModelPart(body[cursor..<end.lowerBound])
            let start = end.upperBound
            var search = start
            while true {
                guard let next = body.range(of: marker, in: search..<body.endIndex) else { throw ParseError.malformed }
                let tail = body[next.upperBound...]
                if tail.starts(with: newline) || tail.starts(with: close) {
                    if isModel {
                        let range = start..<next.lowerBound
                        guard field == nil, let value = String(data: body[range], encoding: .utf8) else { throw ParseError.model }
                        field = Field(value: value, range: range, boundary: boundary)
                    }
                    cursor = next.upperBound
                    break
                }
                search = next.upperBound
            }
        }
        cursor += close.count
        guard cursor == body.endIndex || body[cursor...].elementsEqual(newline) else { throw ParseError.malformed }
        guard let field else { throw ParseError.model }
        return field
    }
}
