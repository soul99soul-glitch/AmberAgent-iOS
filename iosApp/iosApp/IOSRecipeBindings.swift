import Foundation

struct IOSRecipeInputType: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case string, number, boolean, object, array }
    let kind: Kind
    let defaultValue: IOSRecipeJSONValue?
    private let structured: Bool
    var rawValue: String { kind.rawValue }
    var isLegacy: Bool { !structured && kind != .array && kind != .object }
    static let string = Self(.string)
    static let number = Self(.number)
    static let boolean = Self(.boolean)
    static let object = Self(.object)
    static let array = Self(.array)

    private init(_ kind: Kind) {
        self.kind = kind
        defaultValue = nil
        structured = false
    }

    func accepts(_ value: IOSRecipeJSONValue) -> Bool {
        switch (kind, value) {
        case (.string, .string), (.boolean, .bool), (.number, .number), (.object, .object), (.array, .array): true
        default: false
        }
    }

    enum Key: String, CodingKey { case type, fallback = "default" }

    init(from decoder: Decoder) throws {
        if let scalar = try? decoder.singleValueContainer().decode(Kind.self) {
            kind = scalar
            defaultValue = nil
            structured = false
        } else {
            let fields = try decoder.container(keyedBy: Key.self)
            kind = try fields.decode(Kind.self, forKey: .type)
            defaultValue = fields.contains(.fallback) ? try fields.decode(IOSRecipeJSONValue.self, forKey: .fallback) : nil
            structured = true
            if let defaultValue, !accepts(defaultValue) {
                throw DecodingError.dataCorruptedError(forKey: .fallback, in: fields, debugDescription: "默认值类型不匹配")
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        if structured {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(kind, forKey: .type)
            try fields.encodeIfPresent(defaultValue, forKey: .fallback)
        } else {
            var scalar = encoder.singleValueContainer()
            try scalar.encode(kind)
        }
    }

    static func normalized(_ inputs: [String: IOSRecipeJSONValue], types: [String: Self]) throws -> [String: IOSRecipeJSONValue] {
        let resolved = types.compactMapValues(\.defaultValue).merging(inputs) { _, explicit in explicit }
        for (name, type) in types {
            guard let value = resolved[name] else {
                throw IOSRecipeRunError.inputInvalid(message: "缺少声明输入「\(name)」。")
            }
            guard type.accepts(value) else {
                throw IOSRecipeRunError.inputInvalid(message: "输入「\(name)」类型必须是 \(type.rawValue)。")
            }
        }
        let extra = Set(inputs.keys).subtracting(types.keys)
        if !extra.isEmpty {
            throw IOSRecipeRunError.inputInvalid(message: "未声明的输入：\(extra.sorted().joined(separator: ", "))。")
        }
        return resolved
    }
}

extension IOSRecipeValue {
    var json: IOSRecipeJSONValue {
        switch self {
        case .literal(let value): value
        case .binding(let binding): .string(binding.text)
        }
    }
}

struct IOSRecipeBindings {
    typealias Value = IOSRecipeJSONValue
    let inputs: [String: Value]
    let steps: [String: String]
    private let validating: Bool

    init(inputs: [String: Value], steps: [String: String]) {
        self.inputs = inputs
        self.steps = steps
        validating = false
    }

    init(validating declarations: [String: IOSRecipeInputType], prior: Set<String>) {
        inputs = declarations.mapValues { _ in .null }
        steps = Dictionary(uniqueKeysWithValues: prior.map { ($0, "null") })
        validating = true
    }

    enum Issue: LocalizedError {
        case invalid(String), missing(String)
        var errorDescription: String? {
            switch self {
            case .invalid(let text): "无效绑定或条件：\(text)"
            case .missing(let path): "路径不存在：\(path)"
            }
        }
    }

    func resolve(_ value: Value) throws -> Value {
        switch value {
        case .array(let items): return .array(try items.map(resolve))
        case .object(let fields): return .object(try fields.mapValues(resolve))
        case .string(let text):
            var rest = text[...]
            var result = ""
            while let marker = rest.range(of: "${") {
                let tail = rest[marker.upperBound...]
                guard let end = tail.firstIndex(of: "}") else { throw Issue.invalid(text) }
                let bound = try lookup(String(tail[..<end]))
                let next = tail.index(after: end)
                if marker.lowerBound == text.startIndex, next == text.endIndex { return bound }
                result.append(contentsOf: rest[..<marker.lowerBound])
                if case .string(let string) = bound { result += string }
                else {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    result += String(decoding: try encoder.encode(bound), as: UTF8.self)
                }
                rest = tail[next...]
            }
            return .string(result + String(rest))
        default: return value
        }
    }

    private func lookup(_ path: String) throws -> Value {
        var rest = path[...]
        func field() throws -> String {
            let key = String(rest.prefix { $0 != "." && $0 != "[" })
            guard IOSRecipeNames.isValidOutputField(key) else { throw Issue.invalid(path) }
            rest = rest.dropFirst(key.count)
            return key
        }
        var value: Value
        if rest.hasPrefix("input.") {
            rest = rest.dropFirst(6)
            guard let input = inputs[try field()] else { throw Issue.invalid(path) }
            value = input
        } else if rest.hasPrefix("step.") {
            rest = rest.dropFirst(5)
            guard let raw = steps[try field()], rest.hasPrefix(".output") else { throw Issue.invalid(path) }
            rest = rest.dropFirst(7)
            value = (try? JSONDecoder().decode(Value.self, from: Data(raw.utf8))) ?? .string(raw)
        } else { throw Issue.invalid(path) }
        while let first = rest.first {
            rest = rest.dropFirst()
            if first == "." {
                let key = try field()
                if validating { continue }
                guard case .object(let fields) = value, let next = fields[key] else { throw Issue.missing(path) }
                value = next
            } else if first == "[" {
                let digits = rest.prefix { $0.isASCII && $0.isNumber }
                rest = rest.dropFirst(digits.count)
                guard let index = Int(digits), rest.first == "]" else { throw Issue.invalid(path) }
                rest = rest.dropFirst()
                if validating { continue }
                guard case .array(let items) = value, items.indices.contains(index) else { throw Issue.missing(path) }
                value = items[index]
            } else { throw Issue.invalid(path) }
        }
        return value
    }

    func matches(_ condition: Value) throws -> Bool {
        do {
            switch condition {
            case .object(let fields) where fields.count == 1:
                if case .array(let pair) = fields["eq"], pair.count == 2 {
                    return try resolve(pair[0]) == resolve(pair[1])
                }
                if let item = fields["nonEmpty"] { return try !resolve(item).isEmptyValue }
            case .string(let text) where text.hasPrefix("${") && text.hasSuffix("}"):
                let value = try lookup(String(text.dropFirst(2).dropLast()))
                return !value.isEmptyValue && value != .bool(false) && value != .number(0)
            default: break
            }
            throw Issue.invalid("when")
        } catch Issue.missing { return false }
    }
}

private extension IOSRecipeJSONValue {
    var isEmptyValue: Bool {
        switch self {
        case .null: true
        case .array(let items): items.isEmpty
        case .object(let fields): fields.isEmpty
        case .string(let text): text.isEmpty
        default: false
        }
    }
}
