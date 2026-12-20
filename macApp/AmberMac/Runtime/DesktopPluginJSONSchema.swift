import Foundation

/// Bounded JSON Schema validator for macOS plugin tool contracts (`input_schema` & `output_schema`).
/// Supports structural keywords (`type`, `properties`, `required`, `items`, `additionalProperties`,
/// `enum`, `description`) and constraint/metadata keywords (`minItems`, `maxItems`, `minLength`,
/// `maxLength`, `minimum`, `maximum`, `default`). Rejects unknown keywords with clear path + message.
struct DesktopPluginJSONSchema: Codable, Equatable, Sendable {
    private let value: DesktopRecipeJSONValue

    init(_ value: DesktopRecipeJSONValue) throws {
        let issues = Self.schemaIssues(in: value, at: "$")
        guard issues.isEmpty else {
            throw DesktopPluginJSONSchemaError.invalidSchema(issues[0])
        }
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let value = try DesktopRecipeJSONValue(from: decoder)
        try self.init(value)
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }

    static func decode(_ data: Data) throws -> DesktopPluginJSONSchema {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as DesktopPluginJSONSchemaError {
            throw error
        } catch {
            throw DesktopPluginJSONSchemaError.invalidJSON(error.localizedDescription)
        }
    }

    static func decode(jsonString: String) throws -> DesktopPluginJSONSchema {
        try decode(Data(jsonString.utf8))
    }

    var canonicalJSONString: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? String(decoding: encoder.encode(self), as: UTF8.self)
    }

    var inputSchemaIssues: [DesktopPluginJSONSchemaIssue] {
        var issues: [DesktopPluginJSONSchemaIssue] = []
        let node = Node(value)
        let types = node.types
        let isObject = types?.contains("object") == true || (types == nil && node.properties != nil)
        if !isObject {
            issues.append(DesktopPluginJSONSchemaIssue(path: "$", message: "input_schema 根节点必须是 object。"))
        }
        if let types, types.contains(where: { $0 != "object" }) {
            issues.append(DesktopPluginJSONSchemaIssue(path: "$.type", message: "input_schema 根节点只能允许 object。"))
        }
        if let properties = node.properties, let required = node.required {
            for name in required where properties[name] == nil {
                issues.append(DesktopPluginJSONSchemaIssue(path: "$.required", message: "required 字段「\(name)」未在 properties 中声明。"))
            }
        }
        return issues
    }

    func validateValue(_ candidate: DesktopRecipeJSONValue) -> [DesktopPluginJSONSchemaIssue] {
        validateValue(candidate, against: value, at: "$")
    }

    func validateJSONData(_ data: Data) -> [DesktopPluginJSONSchemaIssue] {
        guard let candidate = try? JSONDecoder().decode(DesktopRecipeJSONValue.self, from: data) else {
            return [DesktopPluginJSONSchemaIssue(path: "$", message: "输入参数不是合法 JSON。")]
        }
        return validateValue(candidate)
    }
}

struct DesktopPluginJSONSchemaIssue: Equatable, Sendable, CustomStringConvertible {
    let path: String
    let message: String

    var description: String { "\(path)：\(message)" }
}

enum DesktopPluginJSONSchemaError: LocalizedError, Equatable, Sendable {
    case invalidJSON(String)
    case invalidSchema(DesktopPluginJSONSchemaIssue)

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let message):
            return "JSON Schema 不是合法 JSON：\(message)"
        case .invalidSchema(let issue):
            return "JSON Schema 无效（\(issue)）"
        }
    }
}

private extension DesktopPluginJSONSchema {
    struct Node {
        let object: [String: DesktopRecipeJSONValue]

        init(_ value: DesktopRecipeJSONValue) {
            if case .object(let object) = value {
                self.object = object
            } else {
                self.object = [:]
            }
        }

        var types: [String]? {
            guard let raw = object["type"] else { return nil }
            switch raw {
            case .string(let type): return [type]
            case .array(let values):
                let strings = values.compactMap { value -> String? in
                    guard case .string(let type) = value else { return nil }
                    return type
                }
                return strings.count == values.count ? strings : nil
            default: return nil
            }
        }

        var properties: [String: DesktopRecipeJSONValue]? {
            guard case .object(let properties) = object["properties"] else { return nil }
            return properties
        }

        var required: [String]? {
            guard case .array(let values) = object["required"] else { return nil }
            let names = values.compactMap { value -> String? in
                guard case .string(let name) = value else { return nil }
                return name
            }
            return names.count == values.count ? names : nil
        }

        var items: DesktopRecipeJSONValue? { object["items"] }
        var additionalProperties: DesktopRecipeJSONValue? { object["additionalProperties"] }
        var rejectsAdditionalProperties: Bool {
            if case .bool(false)? = additionalProperties { return true }
            return false
        }
        var enumValues: [DesktopRecipeJSONValue]? {
            guard case .array(let values) = object["enum"] else { return nil }
            return values
        }

        var minItems: Int? { Self.nonNegativeInt(object["minItems"]) }
        var maxItems: Int? { Self.nonNegativeInt(object["maxItems"]) }
        var minLength: Int? { Self.nonNegativeInt(object["minLength"]) }
        var maxLength: Int? { Self.nonNegativeInt(object["maxLength"]) }
        var minimum: Double? { Self.finiteNumber(object["minimum"]) }
        var maximum: Double? { Self.finiteNumber(object["maximum"]) }

        static func nonNegativeInt(_ value: DesktopRecipeJSONValue?) -> Int? {
            guard case .number(let n)? = value,
                  n.isFinite,
                  n >= 0,
                  n.rounded(.towardZero) == n,
                  n <= Double(Int.max) else { return nil }
            return Int(n)
        }

        static func finiteNumber(_ value: DesktopRecipeJSONValue?) -> Double? {
            guard case .number(let n)? = value, n.isFinite else { return nil }
            return n
        }
    }

    static let supportedTypes: Set<String> = [
        "string", "number", "integer", "boolean", "object", "array", "null",
    ]

    static let allowedKeywords: Set<String> = [
        "type", "properties", "required", "items", "additionalProperties",
        "enum", "description",
        "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum",
        "default",
    ]

    static func schemaIssues(
        in value: DesktopRecipeJSONValue,
        at path: String
    ) -> [DesktopPluginJSONSchemaIssue] {
        guard case .object(let object) = value else {
            return [DesktopPluginJSONSchemaIssue(path: path, message: "Schema 节点必须是 JSON object。")]
        }
        var issues: [DesktopPluginJSONSchemaIssue] = []
        let node = Node(value)

        if let rawType = object["type"] {
            switch rawType {
            case .string(let type):
                if !supportedTypes.contains(type) {
                    issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).type", message: "不支持的 type「\(type)」。"))
                }
            case .array(let types):
                var parsed: [String] = []
                for (index, type) in types.enumerated() {
                    guard case .string(let name) = type else {
                        issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).type[\(index)]", message: "type 数组只能包含字符串。"))
                        continue
                    }
                    parsed.append(name)
                    if !supportedTypes.contains(name) {
                        issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).type[\(index)]", message: "不支持的 type「\(name)」。"))
                    }
                }
                if types.isEmpty || Set(parsed).count != parsed.count {
                    issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).type", message: "type 数组不能为空且不能重复。"))
                }
            default:
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).type", message: "type 必须是字符串或字符串数组。"))
            }
        }

        if let rawProperties = object["properties"] {
            guard case .object(let properties) = rawProperties else {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).properties", message: "properties 必须是 JSON object。"))
                return issues
            }
            for (name, child) in properties.sorted(by: { $0.key < $1.key }) {
                issues += schemaIssues(in: child, at: "\(path).properties.\(name)")
            }
        }

        if let rawRequired = object["required"] {
            guard case .array(let required) = rawRequired else {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).required", message: "required 必须是字符串数组。"))
                return issues
            }
            var names: [String] = []
            for (index, name) in required.enumerated() {
                guard case .string(let name) = name else {
                    issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).required[\(index)]", message: "required 只能包含字符串。"))
                    continue
                }
                names.append(name)
            }
            if Set(names).count != names.count {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).required", message: "required 不能包含重复字段。"))
            }
        }

        if let rawItems = object["items"] {
            if case .object = rawItems {
                issues += schemaIssues(in: rawItems, at: "\(path).items")
            } else {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).items", message: "items 必须是 Schema object。"))
            }
        }

        if let rawAdditional = object["additionalProperties"] {
            switch rawAdditional {
            case .bool:
                break
            default:
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).additionalProperties", message: "additionalProperties 必须是 boolean。"))
            }
        }

        if let rawEnum = object["enum"] {
            guard case .array(let values) = rawEnum else {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).enum", message: "enum 必须是非空数组。"))
                return issues
            }
            if values.isEmpty {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).enum", message: "enum 不能是空数组。"))
            }
        }

        if let rawDescription = object["description"] {
            if case .string = rawDescription {
                // valid
            } else {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).description", message: "description 必须是字符串。"))
            }
        }

        for key in ["minItems", "maxItems", "minLength", "maxLength"] {
            if let raw = object[key], Node.nonNegativeInt(raw) == nil {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).\(key)", message: "\(key) 必须是非负整数。"))
            }
        }
        if let minItems = node.minItems, let maxItems = node.maxItems, maxItems < minItems {
            issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).maxItems", message: "maxItems 不能小于 minItems。"))
        }
        if let minLength = node.minLength, let maxLength = node.maxLength, maxLength < minLength {
            issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).maxLength", message: "maxLength 不能小于 minLength。"))
        }

        for key in ["minimum", "maximum"] {
            if let raw = object[key], Node.finiteNumber(raw) == nil {
                issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).\(key)", message: "\(key) 必须是有限数字。"))
            }
        }
        if let minimum = node.minimum, let maximum = node.maximum, maximum < minimum {
            issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).maximum", message: "maximum 不能小于 minimum。"))
        }

        for key in object.keys.sorted() where !allowedKeywords.contains(key) {
            issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).\(key)", message: "不支持的 JSON Schema 关键字。"))
        }

        if let types = node.types, !types.contains("object"), object["properties"] != nil {
            issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).properties", message: "带 properties 的节点必须允许 object。"))
        }

        return issues
    }

    func validateValue(
        _ candidate: DesktopRecipeJSONValue,
        against schemaValue: DesktopRecipeJSONValue,
        at path: String
    ) -> [DesktopPluginJSONSchemaIssue] {
        let node = Node(schemaValue)
        var issues: [DesktopPluginJSONSchemaIssue] = []

        if let enumValues = node.enumValues, !enumValues.contains(candidate) {
            issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "值不在 enum 允许范围内。"))
        }

        if let types = node.types, !types.contains(where: { matches(candidate, type: $0) }) {
            issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "值类型不符合 type「\(types.joined(separator: "、"))」。"))
            return issues
        }

        switch candidate {
        case .string(let text):
            if let minLength = node.minLength, text.count < minLength {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "字符串长度 \(text.count) 小于 minLength(\(minLength))。"))
            }
            if let maxLength = node.maxLength, text.count > maxLength {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "字符串长度 \(text.count) 超过 maxLength(\(maxLength))。"))
            }

        case .number(let number):
            if let minimum = node.minimum, number < minimum {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "数值 \(number) 小于 minimum(\(minimum))。"))
            }
            if let maximum = node.maximum, number > maximum {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "数值 \(number) 超过 maximum(\(maximum))。"))
            }

        case .object(let object):
            if let required = node.required {
                for name in required where object[name] == nil {
                    issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).\(name)", message: "缺少必填字段。"))
                }
            }
            let properties = node.properties ?? [:]
            for (name, child) in object.sorted(by: { $0.key < $1.key }) {
                if let childSchema = properties[name] {
                    issues += validateValue(child, against: childSchema, at: "\(path).\(name)")
                } else if node.rejectsAdditionalProperties {
                    issues.append(DesktopPluginJSONSchemaIssue(path: "\(path).\(name)", message: "不允许额外字段。"))
                }
            }

        case .array(let items):
            if let minItems = node.minItems, items.count < minItems {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "数组元素数量 \(items.count) 小于 minItems(\(minItems))。"))
            }
            if let maxItems = node.maxItems, items.count > maxItems {
                issues.append(DesktopPluginJSONSchemaIssue(path: path, message: "数组元素数量 \(items.count) 超过 maxItems(\(maxItems))。"))
            }
            if let itemSchema = node.items {
                for (index, item) in items.enumerated() {
                    issues += validateValue(item, against: itemSchema, at: "\(path)[\(index)]")
                }
            }

        case .bool, .null:
            break
        }

        return issues
    }

    func matches(_ value: DesktopRecipeJSONValue, type: String) -> Bool {
        switch (value, type) {
        case (.string, "string"), (.bool, "boolean"), (.object, "object"), (.array, "array"), (.null, "null"):
            return true
        case (.number(let number), "number"):
            return number.isFinite
        case (.number(let number), "integer"):
            return number.isFinite && number.rounded(.towardZero) == number
        default:
            return false
        }
    }
}
