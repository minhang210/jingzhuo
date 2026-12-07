import Foundation

// 小工具核心逻辑（无 UI 依赖，供窗口与测试共用）。
// 并入自 Python 版「本地小工具」的四个工具：UUID、时间戳、随机字符串、JSON 格式化。
enum ToolsCore {
    // MARK: - UUID

    // 生成 count 个 UUIDv4，每行一个；hyphenated 控制是否保留横杠。count 无效时返回 nil。
    static func uuids(count: Int, hyphenated: Bool) -> String? {
        guard count > 0, count <= 1000 else { return nil }
        var lines: [String] = []
        lines.reserveCapacity(count)
        for _ in 0..<count {
            let value = UUID().uuidString
            lines.append(hyphenated ? value : value.replacingOccurrences(of: "-", with: ""))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 时间戳

    static func timestampText(at date: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince1970)
        let milliseconds = Int((date.timeIntervalSince1970 * 1000).rounded())
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "zh_CN")
        return "本地时间：\(formatter.string(from: date))\nUnix 秒级：\(seconds)\nUnix 毫秒级：\(milliseconds)"
    }

    // MARK: - 随机字符串

    enum RandomCharset: String, CaseIterable {
        case lettersDigits = "字母 + 数字"
        case letters = "仅字母"
        case digits = "仅数字"
        case lettersDigitsSymbols = "字母 + 数字 + 符号"

        var characters: String {
            let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
            let digits = "0123456789"
            switch self {
            case .lettersDigits: return letters + digits
            case .letters: return letters
            case .digits: return digits
            case .lettersDigitsSymbols: return letters + digits + "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"
            }
        }
    }

    // 生成 count 条长度 length 的随机字符串，每行一条；使用系统随机源。参数无效时返回 nil。
    static func randomStrings(length: Int, count: Int, charset: RandomCharset) -> String? {
        guard length > 0, length <= 1024, count > 0, count <= 1000 else { return nil }
        let pool = Array(charset.characters.utf8)
        // 拒绝采样：丢弃会因取模造成偏置的取值，保证均匀分布。
        let limit = (256 / pool.count) * pool.count
        var rng = SystemRandomNumberGenerator()
        var lines: [String] = []
        lines.reserveCapacity(count)
        for _ in 0..<count {
            var chars: [UInt8] = []
            chars.reserveCapacity(length)
            for _ in 0..<length {
                while true {
                    let roll = rng.next() % 256
                    if roll < limit {
                        chars.append(pool[Int(roll % UInt64(pool.count))])
                        break
                    }
                }
            }
            lines.append(String(decoding: chars, as: UTF8.self))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - JSON

    enum JSONOutcome: Equatable {
        case formatted(String)
        case compacted(String)
        case invalid(String)
    }

    // pretty 为 true 时以 2 空格缩进格式化，否则压缩；保持中文原样输出。
    // 顶层片段（数字、字符串、布尔）按 JSON 文本形式返回。
    static func processJSON(_ raw: String, pretty: Bool) -> JSONOutcome {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .invalid("请输入 JSON 内容。") }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return .invalid("JSON 格式有误，无法解析。")
        }
        let isContainer = object is NSDictionary || object is NSArray
        if !isContainer {
            // 顶层片段无法直接经 JSONSerialization 写回，按文本规则呈现。
            let fragment = fragmentText(object)
            return pretty ? .formatted(fragment) : .compacted(fragment)
        }
        var writing: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
        if pretty { writing.insert(.prettyPrinted) }
        guard let output = try? JSONSerialization.data(withJSONObject: object, options: writing) else {
            return .invalid("JSON 序列化失败。")
        }
        var result = String(decoding: output, as: UTF8.self)
        if pretty {
            // JSONSerialization 输出 " : " 分隔；转换为 Python 风格的 ": "。
            // 字符串值内部的引号必带反斜杠转义，负向后顾可排除误替换。
            if let regex = try? NSRegularExpression(pattern: "(?<!\\\\)\" : ") {
                result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "\": ")
            }
        }
        return pretty ? .formatted(result) : .compacted(result)
    }

    // MARK: - 辅助

    private static func fragmentText(_ object: Any) -> String {
        if let string = object as? String {
            let escaped = string.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\t", with: "\\t")
            return "\"\(escaped)\""
        }
        if object is NSNull { return "null" }
        if let number = object as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            // 去掉 JSONSerialization 对整数的 .0 尾巴。
            let value = number.doubleValue
            if value == value.rounded() && abs(value) < 1e15 {
                return String(Int64(value))
            }
            return "\(value)"
        }
        return "\(object)"
    }
}
