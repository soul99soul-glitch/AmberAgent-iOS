import Foundation

typealias GenUIFields = [String: GenUIJSONValue]

/// Only grammar operators can construct calls. A path is read only in operand position.
private struct ExpressionParser {
    typealias Value = GenUIJSONValue
    var input: Substring
    let data: GenUIFields
    let computed: GenUIFields
    var operations = 0
    enum Invalid: Error { case expression }

    static let binary = [
        ("||", 1, "or"), ("&&", 2, "and"), ("==", 3, "eq"), ("!=", 3, "neq"),
        (">=", 4, "gte"), ("<=", 4, "lte"), (">", 4, "gt"), ("<", 4, "lt"),
        ("+", 5, "add"), ("-", 5, "sub"), ("*", 6, "mul"), ("/", 6, "div")
    ]

    mutating func whitespace() {
        input = input.drop(while: \.isWhitespace)
    }

    mutating func eat(_ token: Character) -> Bool {
        whitespace()
        guard input.first == token else { return false }
        input.removeFirst()
        return true
    }

    mutating func call(_ name: String, _ args: [Value]) throws -> Value {
        operations += 1
        guard operations <= 32 else { throw Invalid.expression }
        return .object(["fn": .string(name), "args": .array(args)])
    }

    mutating func expression(_ precedence: Int = 1, depth: Int = 0) throws -> Value {
        guard depth < 48 else { throw Invalid.expression }
        var left = try operand(depth + 1)
        whitespace()
        while let op = Self.binary.first(where: { input.hasPrefix($0.0) && $0.1 >= precedence }) {
            input.removeFirst(op.0.count)
            let right = try expression(op.1 + 1, depth: depth + 1)
            left = try call(op.2, [left, right])
            whitespace()
        }
        return left
    }

    mutating func operand(_ depth: Int) throws -> Value {
        whitespace()
        guard let first = input.first else { throw Invalid.expression }
        if eat("(") {
            let inner = try expression(depth: depth)
            guard eat(")") else { throw Invalid.expression }
            return inner
        }
        if first == "!" || first == "-" {
            input.removeFirst()
            let inner = try expression(7, depth: depth)
            return try first == "!" ? call("not", [inner]) : call("sub", [.int(0), inner])
        }
        if first == "'" || first == "\"" {
            input.removeFirst()
            var text = ""
            while let c = input.popFirst() {
                if c == first { return .string(text) }
                if c == "\\" {
                    guard let escaped = input.popFirst(), escaped == first || escaped == "\\" else { throw Invalid.expression }
                    text.append(escaped)
                } else { text.append(c) }
            }
            throw Invalid.expression
        }
        if first.isNumber || first == "." {
            let number = input.prefix { $0.isNumber || $0 == "." }
            guard let value = Double(number), value.isFinite else { throw Invalid.expression }
            input.removeFirst(number.count)
            return .double(value)
        }
        let path = input.hasPrefix("/data/") ? "/data/" : input.hasPrefix("/computed/") ? "/computed/" : ""
        input.removeFirst(path.count)
        let name = String(input.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || (!path.isEmpty && $0 == "-")) })
        guard !name.isEmpty else { throw Invalid.expression }
        input.removeFirst(name.count)
        if !path.isEmpty { return .object(["ref": .string(path + name)]) }
        if name == "true" || name == "false" { return .bool(name == "true") }
        if eat("(") {
            var args: [Value] = []
            if !eat(")") {
                repeat { args.append(try expression(depth: depth)) } while eat(",")
                guard eat(")") else { throw Invalid.expression }
            }
            return try call(name, args)
        }
        guard (data[name] != nil) != (computed[name] != nil) else { throw Invalid.expression }
        return .object(["ref": .string((data[name] != nil ? "/data/" : "/computed/") + name)])
    }
}

enum GenUIFormula {
    typealias Value = GenUIJSONValue
    struct Plan {
        let ast: Value
        var inputs = Set<String>()
        var dependencies = Set<String>()
    }

    static func compile(_ source: Value, data: GenUIFields, computed: GenUIFields) -> Plan? {
        var ast = source
        if case .string(let text) = source {
            var parser = ExpressionParser(input: text[...], data: data, computed: computed)
            guard let value = try? parser.expression(), parser.input.isEmpty else { return nil }
            ast = value
        }
        var plan = Plan(ast: ast)
        var count = 0
        func valid(_ value: Value, depth: Int) -> Bool {
            count += 1
            guard depth <= 6, count <= 32 else { return false }
            guard case .object(let object) = value else { return value.arrayValue == nil }
            if let ref = object["ref"]?.stringValue, object.count == 1 {
                let parts = ref.components(separatedBy: "/")
                guard parts.count == 3, parts[0].isEmpty, GenUICompiler.validID(parts[2]) else { return false }
                if parts[1] == "data" { plan.inputs.insert(parts[2]) }
                else if parts[1] == "computed" { plan.dependencies.insert(parts[2]) }
                else { return false }
                return true
            }
            guard object.count == 2, let name = object["fn"]?.stringValue,
                  let args = object["args"]?.arrayValue else { return false }
            switch name {
            case "add", "mul", "min", "max", "sum", "avg", "and", "or": guard !args.isEmpty else { return false }
            case "round": guard (1...2).contains(args.count) else { return false }
            case "count", "not": guard args.count == 1 else { return false }
            case "clamp", "if": guard args.count == 3 else { return false }
            case "eq", "neq", "sub", "div", "gt", "gte", "lt", "lte", "percent": guard args.count == 2 else { return false }
            default: return false
            }
            return args.allSatisfy { valid($0, depth: depth + 1) }
        }
        return valid(ast, depth: 1) ? plan : nil
    }

    static func truth(_ value: Value) -> Bool {
        switch value {
        case .null, .bool(false), .string(""): false
        default: value.doubleValue != 0
        }
    }

    static func condition(_ source: Value?, data: GenUIFields, computed: GenUIFields) -> Bool? {
        guard let source, let plan = compile(source, data: data, computed: computed) else { return nil }
        return evaluate(plan.ast, data, computed).map(truth)
    }

    static func run(data: GenUIFields, computed: GenUIFields, previous: GenUINativeEvaluation? = nil,
                    changed: [String]? = nil) -> GenUINativeEvaluation {
        var result = previous ?? GenUINativeEvaluation()
        result.affectedComputedKeys = []
        let plans = computed.compactMapValues { compile($0, data: data, computed: computed) }
        var dependents: [String:[String]] = [:]
        var inDegree: [String:Int] = [:]
        for key in computed.keys.sorted() {
            let sources = (plans[key]?.dependencies ?? []).filter { computed[$0] != nil }
            inDegree[key] = sources.count
            for source in sources { dependents[source, default: []].append(key) }
        }
        var affected = Set<String>()
        func record(_ key: String, _ value: Value?) {
            result.values[key] = value
            result.errors[key] = value == nil ? GenUINativeSurface.formulaErrorText : nil
            result.affectedComputedKeys.append(key)
            affected.insert(key)
        }
        var ready = inDegree.keys.filter { inDegree[$0] == 0 }.sorted()
        var cursor = 0
        while cursor < ready.count {
            let key = ready[cursor]
            cursor += 1
            inDegree.removeValue(forKey: key)
            for dependent in dependents[key] ?? [] {
                inDegree[dependent, default: 0] -= 1
                if inDegree[dependent] == 0 { ready.append(dependent) }
            }
            guard let plan = plans[key] else { record(key, nil); continue }
            if previous != nil, let changed, plan.inputs.isDisjoint(with: changed),
               plan.dependencies.isDisjoint(with: affected) { continue }
            record(key, evaluate(plan.ast, data, result.values))
        }
        // Only cycles and nodes downstream of a cycle are left.
        for key in inDegree.keys.sorted() { record(key, nil) }
        return result
    }

    private static func number(_ x: Double) -> Value? {
        guard x.isFinite, abs(x) <= 9_007_199_254_740_991 else { return nil }
        return Int(exactly: x).map(Value.int) ?? .double(x)
    }

    private static func evaluate(_ ast: Value, _ data: GenUIFields, _ computed: GenUIFields) -> Value? {
        guard let obj = ast.objectValue else {
            if let x = ast.doubleValue { return number(x) }
            return ast
        }
        if let ref = obj["ref"]?.stringValue {
            return ref.hasPrefix("/data/") ? data[String(ref.dropFirst(6))] : computed[String(ref.dropFirst(10))]
        }
        guard let fn = obj["fn"]?.stringValue, let args = obj["args"]?.arrayValue else { return nil }
        if fn == "if" {
            guard let test = evaluate(args[0], data, computed) else { return nil }
            return evaluate(args[truth(test) ? 1 : 2], data, computed)
        }
        let values = args.compactMap { evaluate($0, data, computed) }
        guard values.count == args.count else { return nil }
        let a = values[0]
        switch fn {
        case "and": return .bool(values.allSatisfy(truth))
        case "or": return .bool(values.contains(where: truth))
        case "not": return .bool(!truth(a))
        case "eq", "neq":
            let equal = a == values[1] || (a.doubleValue != nil && a.doubleValue == values[1].doubleValue)
            return .bool(equal == (fn == "eq"))
        case "count": return (a.stringValue?.utf16.count ?? a.arrayValue?.count ?? a.objectValue?.count).map(Value.int)
        default: break
        }
        let items = (fn == "sum" || fn == "avg") && values.count == 1 ? a.arrayValue ?? values : values
        let nums = items.compactMap(\.doubleValue)
        guard nums.count == items.count else { return nil }
        if fn == "sum" || fn == "avg" { return number(nums.reduce(0,+) / (fn == "sum" ? 1 : Double(nums.count))) }
        let x = nums[0], y = nums.count > 1 ? nums[1] : 0
        switch fn {
        case "gt": return .bool(x > y)
        case "gte": return .bool(x >= y)
        case "lt": return .bool(x < y)
        case "lte": return .bool(x <= y)
        case "add": return number(nums.reduce(0,+))
        case "sub": return number(x - y)
        case "mul": return number(nums.reduce(1,*))
        case "div": return number(x / y)
        case "max": return nums.max().flatMap(number)
        case "min": return nums.min().flatMap(number)
        case "round":
            let factor = pow(10.0, min(6, max(0, y.rounded(.towardZero))))
            return number((x * factor).rounded(.toNearestOrEven) / factor)
        case "clamp": return y <= nums[2] ? number(min(nums[2], max(x, y))) : nil
        case "percent": return number(y == 0 ? 0 : x / y * 100)
        default: return nil
        }
    }
}
