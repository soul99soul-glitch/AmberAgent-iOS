import Foundation

typealias GenUIObject = [String: GenUIJSONValue]

extension GenUIJSONValue {
    var truth: Bool {
        switch self {
        case .null: false
        case .bool(let b): b
        case .string(let s): !s.isEmpty
        case .int(let i): i != 0
        case .double(let d): d != 0
        default: true
        }
    }
}

enum GenUIFormula {
    typealias Value = GenUIJSONValue
    enum Invalid: Error { case expression }
    static let operators = ["add","sub","mul","div","min","max","round","count","if","eq",
                            "neq","gt","gte","lt","lte","and","or","not","sum","avg","clamp","percent"]

    static func identifier(_ key: String) -> Bool {
        key.utf8.count <= 48 && !["__proto__", "prototype", "constructor"].contains(key)
            && key.range(of: #"^[A-Za-z][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil
    }

    struct Parser {
        var input: Substring
        let data: GenUIObject
        let computed: GenUIObject
        var budget = 32
        static let infixOps: [(String, String, Int)] = [
            ("||","or",1), ("&&","and",2), ("==","eq",3), ("!=","neq",3),
            (">=","gte",4), ("<=","lte",4), (">","gt",4), ("<","lt",4),
            ("+","add",5), ("-","sub",5), ("*","mul",6), ("/","div",6)
        ]
        mutating func spaces() {
            while input.first?.isWhitespace == true { input.removeFirst() }
        }
        mutating func take(_ token: String) -> Bool {
            spaces()
            guard input.hasPrefix(token) else { return false }
            input.removeFirst(token.count)
            return true
        }
        mutating func call(_ name: String, _ args: [Value]) throws -> Value {
            budget -= 1
            guard budget >= 0 else { throw Invalid.expression }
            return .object(["fn": .string(name), "args": .array(args)])
        }
        mutating func expression(_ precedence: Int = 1, _ depth: Int = 0) throws -> Value {
            guard depth <= 32 else { throw Invalid.expression }
            var lhs = try atom(depth)
            spaces()
            while let op = Self.infixOps.first(where: { input.hasPrefix($0.0) }), op.2 >= precedence {
                input.removeFirst(op.0.count)
                let rhs = try expression(op.2 + 1, depth + 1)
                lhs = try call(op.1, [lhs, rhs])
                spaces()
            }
            return lhs
        }
        mutating func atom(_ depth: Int) throws -> Value {
            spaces()
            guard let c = input.first else { throw Invalid.expression }
            if take("(") {
                let result = try expression(1, depth + 1)
                guard take(")") else { throw Invalid.expression }
                return result
            }
            if take("-") || take("!") {
                let arg = try expression(7, depth + 1)
                return try c == "-" ? call("sub", [.int(0), arg]) : call("not", [arg])
            }
            if c == "'" || c == "\"" {
                input.removeFirst()
                var result = ""
                while let next = input.popFirst() {
                    if next == c { return .string(result) }
                    if next == "\\" {
                        guard let escape = input.popFirst() else { throw Invalid.expression }
                        result.append(escape == "n" ? "\n" : escape == "t" ? "\t" : escape)
                    } else { result.append(next) }
                }
                throw Invalid.expression
            }
            if c.isNumber || c == "." {
                let digits = input.prefix { $0.isNumber || $0 == "." }
                guard let number = Double(digits), number.isFinite else { throw Invalid.expression }
                input.removeFirst(digits.count)
                return .double(number)
            }
            let path = take("/data/") ? "/data/" : take("/computed/") ? "/computed/" : nil
            let name = String(input.prefix { $0.isLetter || $0.isNumber || $0 == "_" || (path != nil && $0 == "-") })
            guard identifier(name) else { throw Invalid.expression }
            input.removeFirst(name.count)
            if let path { return .object(["ref": .string(path + name)]) }
            if name == "true" || name == "false" { return .bool(name == "true") }
            if take("(") {
                var args: [Value] = []
                repeat { args.append(try expression(1, depth + 1)) } while take(",")
                guard take(")") else { throw Invalid.expression }
                return try call(name, args)
            }
            guard (data[name] != nil) != (computed[name] != nil) else { throw Invalid.expression }
            return .object(["ref": .string((data[name] == nil ? "/computed/" : "/data/") + name)])
        }
    }

    struct Plan {
        var tree: Value
        var fields = Set<String>()
        var dependencies = Set<String>()
        var operations = 0

        init(_ source: Value, data: GenUIObject, computed: GenUIObject) throws {
            tree = source
            if let expression = source.stringValue {
                var parser = Parser(input: expression[...], data: data, computed: computed)
                tree = try parser.expression()
                guard parser.input.isEmpty else { throw Invalid.expression }
                // Keep a literal string unambiguous when the compiled snapshot is decoded again.
                if tree.stringValue != nil { tree = try parser.call("if", [.bool(true), tree, tree]) }
            }
            try analyze(tree, depth: 1)
        }

        mutating func analyze(_ value: Value, depth: Int) throws {
            operations += 1
            guard depth <= 6, operations <= 32, value != .null else { throw Invalid.expression }
            guard let obj = value.objectValue else {
                if value.arrayValue != nil { throw Invalid.expression }
                return
            }
            if let ref = obj["ref"]?.stringValue, obj.count == 1 {
                let key = String(ref.split(separator: "/").last ?? "")
                guard identifier(key) else { throw Invalid.expression }
                if ref == "/data/" + key { fields.insert(key) }
                else if ref == "/computed/" + key { dependencies.insert(key) }
                else { throw Invalid.expression }
                return
            }
            guard obj.count == 2, let fn = obj["fn"]?.stringValue,
                  operators.contains(fn), let args = obj["args"]?.arrayValue else { throw Invalid.expression }
            let valid: Bool
            switch fn {
            case "if", "clamp": valid = args.count == 3
            case "count", "not": valid = args.count == 1
            case "round": valid = (1...2).contains(args.count)
            case "add","mul","sum","avg","min","max","and","or": valid = !args.isEmpty
            default: valid = args.count == 2
            }
            guard valid else { throw Invalid.expression }
            for arg in args { try analyze(arg, depth: depth + 1) }
        }

        func evaluate(_ data: GenUIObject, _ computed: GenUIObject) throws -> Value {
            func number(_ n: Double) throws -> Value {
                guard n.isFinite, abs(n) <= 9_007_199_254_740_991 else { throw Invalid.expression }
                return Int(exactly: n).map(Value.int) ?? .double(n)
            }
            func run(_ v: Value) throws -> Value {
                guard let obj = v.objectValue else {
                    if let n = v.doubleValue { return try number(n) }
                    return v
                }
                if let path = obj["ref"]?.stringValue {
                    let result = path.hasPrefix("/data/") ? data[String(path.dropFirst(6))] : computed[String(path.dropFirst(10))]
                    guard let result else { throw Invalid.expression }
                    return result
                }
                guard let fn = obj["fn"]?.stringValue, let args = obj["args"]?.arrayValue else { throw Invalid.expression }
                if fn == "if" { return try run(run(args[0]).truth ? args[1] : args[2]) }
                let a = try args.map(run)
                switch fn {
                case "count":
                    if let s = a[0].stringValue { return .int(s.utf16.count) }
                    guard let count = a[0].arrayValue?.count ?? a[0].objectValue?.count else { throw Invalid.expression }
                    return .int(count)
                case "eq", "neq":
                    let equal = a[0] == a[1] || (a[0].doubleValue != nil && a[0].doubleValue == a[1].doubleValue)
                    return .bool(equal == (fn == "eq"))
                case "and": return .bool(a.allSatisfy(\.truth))
                case "or": return .bool(a.contains(where: \.truth))
                case "not": return .bool(!a[0].truth)
                default: break
                }
                let values = fn == "sum" || fn == "avg" ? a.flatMap { $0.arrayValue ?? [$0] } : a
                let x = try values.map { value -> Double in
                    guard let n = value.doubleValue else { throw Invalid.expression }
                    return n
                }
                switch fn {
                case "gt": return .bool(x[0] > x[1])
                case "gte": return .bool(x[0] >= x[1])
                case "lt": return .bool(x[0] < x[1])
                case "lte": return .bool(x[0] <= x[1])
                case "add", "sum", "mul", "avg":
                    var total = fn == "mul" ? 1.0 : 0.0
                    for n in x {
                        total = fn == "mul" ? total * n : total + n
                        _ = try number(total)
                    }
                    return try number(fn == "avg" ? total / Double(x.count) : total)
                case "sub": return try number(x[0] - x[1])
                case "div": return try number(x[0] / x[1])
                case "percent": return try number(x[1] == 0 ? 0 : 100 * x[0] / x[1])
                case "clamp" where x[1] <= x[2]: return try number(min(x[2], max(x[0], x[1])))
                case "min": return try number(x.min() ?? 0)
                case "max": return try number(x.max() ?? 0)
                case "round":
                    let scale = pow(10.0, x.count == 1 ? 0 : min(6, max(0, x[1])).rounded(.towardZero))
                    return try number((x[0] * scale).rounded(.toNearestOrEven) / scale)
                default: throw Invalid.expression
                }
            }
            return try run(tree)
        }
    }

    static func evaluate(_ data: GenUIObject, _ computed: GenUIObject, previous: GenUINativeEvaluation? = nil,
                         changed: [String]? = nil) -> GenUINativeEvaluation {
        var result = previous ?? GenUINativeEvaluation()
        let plans = computed.compactMapValues { try? Plan($0, data: data, computed: computed) }
        var affected = Set<String>()
        let changes = Set(changed ?? [])
        var incoming = [String:Int]()
        var dependents = [String:[String]]()
        var ready = [String]()
        for key in computed.keys {
            let dependencies = plans[key]?.dependencies.filter { computed[$0] != nil } ?? []
            incoming[key] = dependencies.count
            if dependencies.isEmpty { ready.append(key) }
            for dependency in dependencies { dependents[dependency, default: []].append(key) }
        }
        func fail(_ key: String) {
            result.values[key] = nil
            result.errors[key] = GenUINativeSurface.formulaErrorText
            affected.insert(key)
        }
        while let key = ready.popLast() {
            for dependent in dependents[key] ?? [] {
                incoming[dependent, default: 0] -= 1
                if incoming[dependent] == 0 { ready.append(dependent) }
            }
            guard let plan = plans[key] else { fail(key); continue }
            if previous != nil, changed != nil, plan.fields.isDisjoint(with: changes),
               plan.dependencies.isDisjoint(with: affected) { continue }
            guard let value = try? plan.evaluate(data, result.values) else { fail(key); continue }
            result.values[key] = value
            result.errors[key] = nil
            affected.insert(key)
        }
        for (key, count) in incoming where count > 0 { fail(key) }
        result.affectedComputedKeys = affected.sorted()
        return result
    }

    static func condition(_ source: Value?, data: GenUIObject, values: GenUIObject) -> Bool? {
        guard let source, let plan = try? Plan(source, data: data, computed: values) else { return nil }
        return try? plan.evaluate(data, values).truth
    }
}
