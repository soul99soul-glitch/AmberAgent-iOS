import Foundation

/// Check keys before Codable folds duplicates. JSONDecoder still validates the entire grammar.
enum GenUIWire {
    static func object(_ raw: String) -> GenUIFields? {
        guard raw.utf8.count <= 65536 else { return nil }
        let bytes = Array(raw.utf8)
        var scopes: [Set<String>] = []
        var i = 0
        while i < bytes.count {
            switch bytes[i] {
            case 123, 91:
                guard scopes.count < 24 else { return nil }
                scopes.append([])
            case 125, 93:
                guard scopes.popLast() != nil else { return nil }
            case 34:
                let start = i
                i += 1
                while i < bytes.count && bytes[i] != 34 {
                    if bytes[i] == 92 { i += 1 }
                    i += 1
                }
                guard i < bytes.count else { return nil }
                var next = i + 1
                while next < bytes.count && [9,10,13,32].contains(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58 {
                    guard !scopes.isEmpty,
                          let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start...i])),
                          !["__proto__", "prototype", "constructor"].contains(key),
                          scopes[scopes.count - 1].insert(key).inserted else { return nil }
                }
            default: break
            }
            i += 1
        }
        return try? JSONDecoder().decode(GenUIFields.self, from: Data(bytes))
    }

    static func encode(_ fields: GenUIFields) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return (try? encoder.encode(fields)).map { String(decoding: $0, as: UTF8.self) }
    }

    // Only commit complete array entries and complete top-level properties.
    static func snapshotPrefix(_ raw: String) -> GenUIFields? {
        guard raw.utf8.count <= 65536 else { return nil }
        var stack = [Character]()
        var quoted = false, escape = false
        var boundary: (String.Index, String)?
        for i in raw.indices {
            let c = raw[i]
            if quoted {
                if escape { escape = false }
                else if c == "\\" { escape = true }
                else if c == "\"" { quoted = false }
                continue
            }
            switch c {
            case "\"": quoted = true
            case "[", "{": stack.append(c)
            case "]", "}":
                guard let last = stack.popLast(), (last == "[") == (c == "]") else { return nil }
                if stack.isEmpty { return object(raw) }
                if stack == ["{", "["] || stack == ["{"] {
                    boundary = (raw.index(after: i), stack.count == 2 ? "]}" : "}")
                }
            case "," where stack == ["{"]: boundary = (i, "}")
            default: break
            }
            guard stack.count <= 24 else { return nil }
        }
        guard let (end, suffix) = boundary else { return nil }
        return object(String(raw[..<end]) + suffix)
    }
}

/// The shared v2 reducer owns patch ordering, rollback, graph and permission checks.
/// Use compatible base types while crossing that boundary. Restore only host-recorded
/// extensions of accepted nodes and formulas, never model-supplied type overrides.
struct GenUICompiler {
    typealias Value = GenUIJSONValue
    static let types = ["Card","Stack","Grid","Text","Metric","ChartBasic","CompareTable","Timeline",
                        "Picker","Checklist","Toggle","Slider","Input","Date","Tabs","ActionBar",
                        "Callout","BadgeRow","Progress","Accordion","FilterChips","Stepper","MediaImage"]
    static let tones = ["neutral","accent","positive","warning","danger"]
    static let emphasis = ["hero","title","body","caption"]
    static let variants = ["inline","surface","tinted","outline"]
    static let kinds = ["line","bar","area","donut","radar","sparkline"]
    static let icons = [
        "spark":"sparkles","check":"checkmark.circle","warning":"exclamationmark.triangle","info":"info.circle",
        "trend_up":"chart.line.uptrend.xyaxis","trend_down":"chart.line.downtrend.xyaxis","calendar":"calendar",
        "clock":"clock","wallet":"wallet.bifold","heart":"heart","star":"star","flame":"flame","bolt":"bolt",
        "map":"map","book":"book","list":"list.bullet","sliders":"slider.horizontal.3","chart":"chart.bar",
        "shield":"shield","tag":"tag"
    ]
    static func validID(_ id: String) -> Bool {
        id.utf8.count <= 48 && !["__proto__", "prototype", "constructor"].contains(id)
            && id.range(of: #"^[A-Za-z][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil
    }
    private var formulas = [Value]()
    private var extensions = [GenUIFields]()
    private var runtime: [String]?
    private(set) var diagnostics = [String]()

    private mutating func formula(_ value: Value) -> Value {
        formulas.append(value)
        return .int(formulas.count - 1)
    }

    private mutating func runtimes(_ value: Value) -> Value {
        guard let array = value.arrayValue, array.count == value.stringArrayValue.count else { return value }
        var names: [String] = []
        for raw in value.stringArrayValue {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard GenUILiveSandbox.runtimes.contains(name) else { return value }
            if !names.contains(name) { names.append(name) }
        }
        runtime = names
        return .array(names.filter { $0 != "vchart" }.map(Value.string))
    }

    private mutating func dimensions(_ object: inout GenUIFields, live: Bool) {
        if let value = object["initialHeight"] {
            let range = live ? 96...720 : 80...1200
            if let h = value.intValue {
                if !range.contains(h) { diagnostics.append("clamped_initialHeight") }
                object["initialHeight"] = .int(min(range.upperBound, max(range.lowerBound,h)))
            } else { object["initialHeight"] = nil; diagnostics.append("defaulted_initialHeight") }
        }
        if let value = object["aspectRatio"], !(0.25...4).contains(value.doubleValue ?? 0) {
            object["aspectRatio"] = nil
            diagnostics.append("defaulted_aspectRatio")
        }
    }

    private mutating func node(_ original: GenUIFields, id: String) -> GenUIFields? {
        var n = original
        n["_extension"] = nil
        let type = n["type"]?.stringValue ?? ""
        let choices = ["tone": Self.tones, "emphasis": Self.emphasis, "variant": Self.variants, "icon": Array(Self.icons.keys)]
        for (key, allowed) in choices where n[key] != nil && !allowed.contains(n[key]?.stringValue ?? "") {
            n[key] = nil
            diagnostics.append("defaulted_" + key)
        }
        dimensions(&n, live: false)
        if type == "Grid", let cols = n["columns"] {
            let count = cols.intValue ?? 2
            if !(1...3).contains(count) || cols.intValue == nil { diagnostics.append("clamped_columns") }
            n["columns"] = .int(min(3,max(1,count)))
        }
        if !Self.types.contains(type) {
            guard id != "root", n["bind"] == nil, n["action"] == nil, n["options"] == nil,
                  let text = (n["text"] ?? n["label"])?.stringValue, !text.isEmpty else { return nil }
            diagnostics.append("defaulted_type")
            return ["type": .string("Text"), "text": .string(text)]
        }
        var extra: GenUIFields = [:]
        if let bind = n["bind"]?.stringValue {
            let key = bind.components(separatedBy: "/").last ?? ""
            guard Self.validID(key), [key,"/data/"+key,"/computed/"+key].contains(bind) else { return nil }
            if bind.hasPrefix("/computed/"), ["FilterChips","Stepper","Picker","Checklist","Toggle","Slider","Input","Date"].contains(type) { return nil }
        }
        if ["Card","Stack","Grid","Accordion","ActionBar"].contains(type), n["bind"] != nil {
            n["bind"] = nil
            diagnostics.append("defaulted_bind")
        }
        if let children = n["children"]?.arrayValue {
            let ids = children.compactMap(\.stringValue).filter(Self.validID)
            if ids.count != children.count { diagnostics.append("pruned_child") }
            n["children"] = .array(ids.map(Value.string))
        }
        if ["Picker","Checklist","FilterChips"].contains(type) {
            var ids = Set<String>()
            guard let options = n["options"]?.arrayValue, !options.isEmpty else { return nil }
            for opt in options {
                guard let item = opt.objectValue, let key = item["id"]?.stringValue, !key.isEmpty,
                      ids.insert(key).inserted, item["label"]?.stringValue?.isEmpty == false else { return nil }
            }
        }
        if ["Metric","ChartBasic","CompareTable","Timeline","Picker","Checklist","Toggle","Slider","Input","Date","Stepper","Progress","FilterChips"].contains(type),
           n["bind"]?.stringValue == nil { return nil }
        switch type {
        case "ChartBasic":
            let kind = n["kind"]?.stringValue ?? "bar"
            if Self.kinds.contains(kind) { extra["kind"] = .string(kind) }
            else { diagnostics.append("defaulted_kind") }
            n["kind"] = .string("bar")
        case "Callout","Accordion":
            guard type != "Accordion" || n["title"]?.stringValue?.isEmpty == false else { return nil }
            n["type"] = .string("Card")
            if type == "Callout" {
                extra["bind"] = n.removeValue(forKey: "bind")
                if n["title"] == nil, let text = n["text"] { n["title"] = text; extra["removeTitle"] = .bool(true) }
            }
        case "BadgeRow","MediaImage","Progress":
            if type == "BadgeRow", n["items"]?.arrayValue?.isEmpty != false && n["bind"] == nil { return nil }
            if type == "MediaImage", n["mediaRef"] == nil && n["bind"] == nil && n["caption"] == nil { return nil }
            n["type"] = .string("Text")
        case "Stepper","Slider":
            guard let lo = n["min"]?.doubleValue, let hi = n["max"]?.doubleValue,
                  hi > lo, (hi-lo).isFinite, (n["step"]?.doubleValue ?? 1) > 0 else { return nil }
            n["type"] = .string("Slider")
        case "FilterChips": n["type"] = .string("Picker")
        case "Text": guard n["text"] != nil || n["label"] != nil || n["bind"] != nil else { return nil }
        case "Tabs":
            let entries = (n["tabs"]?.arrayValue ?? []).filter { item in
                guard let tab = item.objectValue, let child = tab["child"]?.stringValue else { return false }
                return Self.validID(child) && tab["id"]?.stringValue?.isEmpty == false && tab["label"]?.stringValue?.isEmpty == false
            }
            guard !entries.isEmpty else { return nil }
            n["tabs"] = .array(entries)
        case "ActionBar":
            guard ["submit","ask","reset"].contains(n["action"]?.stringValue ?? ""),
                  n["label"]?.stringValue?.isEmpty == false else { return nil }
        default: break
        }
        if n["type"] != original["type"] { extra["type"] = .string(type) }
        if !extra.isEmpty {
            n["_extension"] = .int(extensions.count)
            extensions.append(extra)
        }
        return n
    }

    mutating func prepare(_ raw: String, persisted: Bool = false, live: Bool = false) -> String? {
        guard var obj = GenUIWire.object(raw) else { return nil }
        let isLive = live || (persisted && obj["mode"]?.stringValue == "live")
        dimensions(&obj, live: isLive)
        if isLive {
            if persisted, var payload = obj["live"]?.objectValue {
                if let value = payload["runtime"] { payload["runtime"] = runtimes(value) }
                obj["live"] = .object(payload)
            } else if let value = obj["runtime"] { obj["runtime"] = runtimes(value) }
        } else {
            if let computed = obj["computed"]?.objectValue {
                obj["computed"] = .object(computed.mapValues { formula($0) })
            }
            if persisted {
                guard let nodes = obj["nodes"]?.objectValue, nodes.count <= 160 else { return nil }
                var clean = GenUIFields()
                for (id,value) in nodes {
                    if let entry = value.objectValue, let normalized = node(entry,id: id) { clean[id] = .object(normalized) }
                    else { diagnostics.append("pruned_node") }
                }
                obj["nodes"] = .object(clean)
            } else {
                guard let nodes = obj["nodes"]?.arrayValue, nodes.count <= 160 else { return nil }
                var clean = [Value]()
                for value in nodes {
                    guard let entry = value.objectValue, let id = entry["id"]?.stringValue, Self.validID(id),
                          let normalized = node(entry,id: id) else { diagnostics.append("pruned_node"); continue }
                    clean.append(.object(normalized))
                }
                obj["nodes"] = .array(clean)
            }
        }
        return GenUIWire.encode(obj)
    }

    mutating func fence(_ raw: String, streaming: Bool) -> String? {
        guard raw.utf8.count <= 65536 else { return nil }
        var output = ""
        var live = false
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index,line) in lines.enumerated() {
            if streaming && index == lines.count - 1 { break }
            if line.allSatisfy(\.isWhitespace) { continue }
            guard live || line.utf8.count <= 16384, var obj = GenUIWire.object(String(line)) else { return nil }
            if obj["op"] == .string("open") {
                live = obj["mode"] == .string("live")
                dimensions(&obj, live: live)
            }
            if let ops = obj["ops"]?.arrayValue {
                guard ops.count <= 32 else { return nil }
                var batch = [Value]()
                for op in ops {
                    guard var p = op.objectValue, let path = p["path"]?.stringValue,
                          let value = p["value"] else { batch.append(op); continue }
                    if path.hasPrefix("/nodes/"), let fields = value.objectValue {
                        let id = String(path.dropFirst(7))
                        guard let normalized = node(fields,id: id) else {
                            if id == "root" { return nil }
                            diagnostics.append("pruned_node")
                            continue
                        }
                        p["value"] = .object(normalized)
                    } else if path.hasPrefix("/computed/") { p["value"] = formula(value) }
                    else if path == "/live/runtime" { p["value"] = runtimes(value) }
                    batch.append(.object(p))
                }
                obj["ops"] = .array(batch)
            }
            guard let encoded = GenUIWire.encode(obj) else { return nil }
            output += encoded + "\n"
        }
        return output
    }

    mutating func restore(_ surface: GenUINativeSurface, open: Bool = false) -> GenUINativeSurface {
        var s = surface
        if let live = surface.live, !live.html.isEmpty, let runtime {
            s.live = GenUILivePayload(html: live.html, runtime: runtime)
        }
        s.computed = surface.computed.mapValues { v in
            guard let index = v.intValue, formulas.indices.contains(index) else { return v }
            return formulas[index]
        }
        for (id, var n) in s.nodes {
            if let index = n.removeValue(forKey: "_extension")?.intValue, extensions.indices.contains(index) {
                var extra = extensions[index]
                if extra.removeValue(forKey: "removeTitle") != nil { n["title"] = nil }
                if n["type"] != .string("Text") || extra["type"] != nil {
                    n.merge(extra) { _, new in new }
                }
            }
            if open {
                if let children = n["children"]?.stringArrayValue {
                    n["children"] = .array(children.filter { surface.nodes[$0] != nil }.map(Value.string))
                }
                if let tabs = n["tabs"]?.arrayValue {
                    n["tabs"] = .array(tabs.filter { item in
                        guard let child = item.objectValue?["child"]?.stringValue else { return false }
                        return surface.nodes[child] != nil
                    })
                }
            }
            for name in ["visibleWhen","disabledWhen"] {
                guard let value = n[name] else { continue }
                if id == s.root || GenUIFormula.compile(value, data: s.data, computed: s.computed) == nil {
                    n[name] = nil
                    diagnostics.append("defaulted_" + name)
                }
            }
            s.nodes[id] = n
        }
        s.diagnostics = diagnostics
        return s
    }
}

extension GenUINativeSurface {
    func visibleNodes(data: GenUIFields, computed: GenUIFields, selections: [String:String]) -> [GenUIFields] {
        var result = [GenUIFields]()
        func visit(_ id: String, depth: Int) {
            guard depth <= 8, let node = nodes[id],
                  GenUIFormula.condition(node["visibleWhen"], data: data, computed: computed) != false else { return }
            result.append(node)
            if node["type"] == .string("Tabs") {
                let tabs = node["tabs"]?.arrayValue?.compactMap(\.objectValue) ?? []
                let selected = tabs.first { $0["id"]?.stringValue == selections[id] } ?? tabs.first
                if let child = selected?["child"]?.stringValue { visit(child, depth: depth + 1) }
            } else if ["Card","Grid","Stack","Callout","Accordion"].contains(node["type"]?.stringValue ?? "") {
                for child in node["children"]?.stringArrayValue ?? [] { visit(child, depth: depth + 1) }
            }
        }
        visit(root, depth: 1)
        return result
    }
}
