import Foundation

/// v2 has a single binding grammar for validation, nested arguments, outputs and conditions.
struct DesktopRecipeBindings {
    typealias Value = DesktopRecipeJSONValue
    let inputs: [String: Value]
    var outputs: [String: Value] = [:]

    private enum Component {
        case field(String), index(Int)
    }

    private struct Path {
        let reference: String
        let input: Bool
        let name: String
        var components: [Component] = []

        init(_ reference: String) throws {
            self.reference = reference
            var text = reference[...]
            let invalid = DesktopRuntimeError.message("绑定语法无效：\(reference)。")
            if text.hasPrefix("input.") { input = true; text = text.dropFirst(6) }
            else if text.hasPrefix("step.") { input = false; text = text.dropFirst(5) }
            else { throw invalid }
            name = String(text.prefix { $0 != "." && $0 != "[" })
            guard !name.isEmpty else { throw invalid }
            text = text.dropFirst(name.count)
            if !input {
                guard text.hasPrefix(".output") else { throw invalid }
                text = text.dropFirst(7)
            }
            while let delimiter = text.popFirst() {
                switch delimiter {
                case ".":
                    let key = text.prefix { $0 != "." && $0 != "[" }
                    guard let first = key.first, first.isLetter || first == "_",
                          key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw invalid }
                    components.append(.field(String(key)))
                    text = text.dropFirst(key.count)
                case "[":
                    let digits = text.prefix { $0.isNumber }
                    guard let index = Int(digits) else { throw invalid }
                    text = text.dropFirst(digits.count)
                    guard text.popFirst() == "]" else { throw invalid }
                    components.append(.index(index))
                default: throw invalid
                }
            }
        }
    }

    static func validate(_ value: Value, inputs: Set<String>, steps: Set<String>) throws {
        _ = try map(value) { path in
            guard (path.input ? inputs : steps).contains(path.name) else {
                throw DesktopRuntimeError.message("绑定引用了未声明输入或尚未执行的步骤：\(path.reference)。")
            }
            return .null
        }
    }

    static func validateCondition(_ condition: Value, inputs: Set<String>, steps: Set<String>) throws {
        switch condition {
        case .string(let text) where text.hasPrefix("${") && text.firstIndex(of: "}") == text.indices.last:
            break
        case .object(let field) where field.count == 1:
            if case .array(let pair) = field["eq"], pair.count == 2 { break }
            if case .string = field["nonEmpty"] { break }
            fallthrough
        default: throw DesktopRuntimeError.message("when 仅支持单个绑定、eq 双值比较或 nonEmpty。")
        }
        try validate(condition, inputs: inputs, steps: steps)
    }

    func matches(_ condition: Value) throws -> Bool {
        let resolved: Value
        do { resolved = try resolve(condition) }
        catch is Missing { return false }
        if case .object(let field) = condition, case .object(let values) = resolved {
            if field["eq"] != nil, case .array(let pair) = values["eq"], pair.count == 2 { return pair[0] == pair[1] }
            if let value = values["nonEmpty"] { return value.nonEmpty }
            return false
        }
        switch resolved {
        case .bool(let flag): return flag
        case .number(let number): return number != 0
        default: return resolved.nonEmpty
        }
    }

    private struct Missing: LocalizedError {
        let path: String
        var errorDescription: String? { "找不到 Recipe 绑定值：\(path)。" }
    }

    func resolve(_ value: Value) throws -> Value {
        try Self.map(value) { path in
            let missing = Missing(path: path.reference)
            guard var current = (path.input ? inputs : outputs)[path.name] else { throw missing }
            for component in path.components {
                switch (current, component) {
                case (.array(let items), .index(let index)) where items.indices.contains(index):
                    current = items[index]
                case (.object(let fields), .field(let key)):
                    guard let value = fields[key] else { throw missing }
                    current = value
                default: throw missing
                }
            }
            return current
        }
    }

    private static func map(_ value: Value, lookup: (Path) throws -> Value) throws -> Value {
        switch value {
        case .object(let fields): return .object(try fields.mapValues { try map($0, lookup: lookup) })
        case .array(let items): return .array(try items.map { try map($0, lookup: lookup) })
        case .string(let text):
            var rest = text[...]
            var result = ""
            while let start = rest.range(of: "${") {
                guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
                    throw DesktopRuntimeError.message("Recipe 绑定缺少结束符 }。")
                }
                let resolved = try lookup(Path(String(rest[start.upperBound..<end])))
                if start.lowerBound == text.startIndex && text.index(after: end) == text.endIndex {
                    return resolved
                }
                result += rest[..<start.lowerBound]
                result += resolved.textValue
                rest = rest[rest.index(after: end)...]
            }
            return .string(result + rest)
        default: return value
        }
    }
}

extension DesktopRecipeJSONValue {
    fileprivate var nonEmpty: Bool {
        switch self {
        case .null: false
        case .string(let text): !text.isEmpty
        case .array(let items): !items.isEmpty
        case .object(let fields): !fields.isEmpty
        default: true
        }
    }

    var textValue: String {
        if case .string(let text) = self { return text }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }
}
