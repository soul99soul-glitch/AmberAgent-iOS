import Foundation
import OSLog

/// JSONDecoder accepts duplicate keys. Check decoded key spelling before decoding any object,
/// including JSONL batches and the completed prefix of a streamed tool argument.
enum GenUIJSON {
    static func object(_ raw: String) -> GenUIObject? {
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
                    i += bytes[i] == 92 ? 2 : 1
                }
                guard i < bytes.count else { return nil }
                var next = i + 1
                while next < bytes.count && [9,10,13,32].contains(bytes[next]) { next += 1 }
                if next < bytes.count && bytes[next] == 58 {
                    guard !scopes.isEmpty, let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start...i])),
                          !["__proto__", "prototype", "constructor"].contains(key),
                          scopes[scopes.count - 1].insert(key).inserted else { return nil }
                }
            default: break
            }
            i += 1
        }
        return try? JSONDecoder().decode(GenUIObject.self, from: Data(bytes))
    }
}

struct GenUICompiler {
    typealias Value = GenUIJSONValue
    static let primitives = ["Card","Stack","Grid","Text","Metric","ChartBasic","CompareTable","Timeline",
                             "Picker","Checklist","Toggle","Slider","Input","Date","Tabs","ActionBar",
                             "Callout","BadgeRow","Progress","Accordion","FilterChips","Stepper","MediaImage"]
    static let symbols = ["spark":"sparkles","check":"checkmark.circle","warning":"exclamationmark.triangle",
                          "info":"info.circle","trend_up":"chart.line.uptrend.xyaxis","trend_down":"chart.line.downtrend.xyaxis",
                          "calendar":"calendar","clock":"clock","wallet":"wallet.pass","heart":"heart","star":"star",
                          "flame":"flame","bolt":"bolt","map":"map","book":"book","list":"list.bullet",
                          "sliders":"slider.horizontal.3","chart":"chart.bar","shield":"shield","tag":"tag"]
    static let styles = ["tone":["neutral","accent","positive","warning","danger"],
                         "variant":["surface","inline","tinted","outline"],
                         "emphasis":["body","title","hero","caption"], "icon":symbols.keys.sorted()]
    static let charts = ["bar","line","area","donut","radar","sparkline"]
    static let runtimes = ["three","motion","lucide","vchart"]
    static let log = Logger(subsystem: "app.amber.macos", category: "GenUI")
    var codes = [String]()
    var open = false
    init() {}
    private var nodes: [String: GenUIObject] = [:]
    private var data = GenUIObject()
    private var computed = GenUIObject()
    private var seen = Set<String>()
    private var output: [String: GenUIObject] = [:]

    mutating func compile(_ input: GenUIObject, id: String, message: String, tool: String?, live: Bool = false,
                          revision: Int = 1, limit: Int = 28_000) -> GenUINativeSurface? {
        defer {
            if !open && !codes.isEmpty {
                let summary = Set(codes.map { String($0.prefix { $0 != ":" }) }).sorted().joined(separator: ",")
                Self.log.debug("Native/Live validation: \(summary, privacy: .public)")
            }
        }
        guard let fallback = input["fallback"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fallback.isEmpty, !id.isEmpty, revision >= 1 else { return nil }
        var height = input["initialHeight"]?.intValue
        if let h = height {
            height = live ? min(720,max(96,h)) : min(1200,max(80,h))
            if height != h { codes.append("clamped_initialHeight") }
        } else if input["initialHeight"] != nil { codes.append("defaulted_initialHeight") }
        let ratio = aspect(input)
        var payload: GenUILivePayload?
        if live {
            let list = input["runtime"]?.stringArrayValue ?? []
            guard (input["runtime"] == nil || list.count == input["runtime"]?.arrayValue?.count),
                  list.allSatisfy(Self.runtimes.contains) else { codes.append("unsupported_live_runtime"); return nil }
            guard let html = input["html"]?.stringValue, !html.isEmpty, html.utf8.count <= 65536,
                  html.utf16.count <= limit, GenUILiveSandbox.validateSource(html, runtimes: list) == nil else {
                codes.append("invalid_live_html")
                return nil
            }
            payload = GenUILivePayload(html: html, runtime: list)
        } else {
            if let array = input["nodes"]?.arrayValue {
                guard array.count <= 160 else { return nil }
                for entry in array {
                    guard var node = entry.objectValue, let key = node.removeValue(forKey: "id")?.stringValue,
                          GenUIFormula.identifier(key) else { codes.append("invalid_node"); continue }
                    guard nodes[key] == nil else { return nil }
                    nodes[key] = node
                }
            } else if let map = input["nodes"]?.objectValue {
                guard map.count <= 160 else { return nil }
                nodes = map.compactMapValues(\.objectValue)
            } else { return nil }
            guard let fields = input["data"]?.objectValue else { return nil }
            data = fields.filter { GenUIFormula.identifier($0.key) }
            let expressions = input["computed"]?.objectValue ?? [:]
            for (key, value) in expressions where GenUIFormula.identifier(key) {
                if let plan = try? GenUIFormula.Plan(value, data: data, computed: expressions) {
                    computed[key] = plan.tree
                } else {
                    computed[key] = .object([:])
                    codes.append("invalid_formula")
                }
            }
            guard visit("root", depth: 1) else { return nil }
        }
        let result = GenUINativeSurface(surfaceId: id, mode: live ? "live" : "native", revision: revision,
            sourceMessageId: message, sourceToolCallId: tool, fallback: fallback, initialHeight: height,
            aspectRatio: ratio, nodes: output, data: data, computed: computed, live: payload)
        guard let bytes = result.toJSONString()?.utf8.count, bytes <= 65536 else { return nil }
        return result
    }

    private mutating func aspect(_ obj: GenUIObject) -> Double? {
        guard let value = obj["aspectRatio"] else { return nil }
        guard let ratio = value.doubleValue, (0.25...4).contains(ratio) else {
            codes.append("defaulted_aspectRatio")
            return nil
        }
        return ratio
    }

    private mutating func visit(_ id: String, depth: Int) -> Bool {
        guard depth <= 8, GenUIFormula.identifier(id), let original = nodes[id], seen.insert(id).inserted,
              let type = original["type"]?.stringValue, Self.primitives.contains(type) else {
            if !open { codes.append("invalid_node") }
            return false
        }
        defer {
            if !open && output[id] == nil { codes.append("dropped_node") }
        }
        var node = original
        for (name, values) in Self.styles where node[name] != nil && !values.contains(node[name]?.stringValue ?? "") {
            node[name] = name == "icon" ? nil : .string(values[0])
            codes.append("defaulted_" + name)
        }
        for key in ["visibleWhen","disabledWhen"] {
            guard let condition = node[key] else { continue }
            if depth > 1, let plan = try? GenUIFormula.Plan(condition, data: data, computed: computed),
               plan.fields.isSubset(of: data.keys), plan.dependencies.isSubset(of: computed.keys) {
                node[key] = plan.tree
            } else {
                node[key] = nil
                if !open { codes.append("defaulted_" + key) }
            }
        }
        if let kind = node["kind"], type == "ChartBasic", !Self.charts.contains(kind.stringValue ?? "") {
            node["kind"] = .string("bar")
            codes.append("defaulted_kind")
        }
        if type == "Grid", let cols = node["columns"] {
            let count = min(3,max(1,cols.intValue ?? 2))
            if count != cols.intValue { codes.append("clamped_columns") }
            node["columns"] = .int(count)
        }
        if type == "MediaImage" { node["aspectRatio"] = aspect(node).map(Value.double) }
        let input = ["Picker","Checklist","Toggle","Slider","Input","Date","FilterChips","Stepper"].contains(type)
        var bound: Value?
        if var path = node["bind"]?.stringValue, type != "Tabs" {
            if GenUIFormula.identifier(path) {
                path = (data[path] == nil ? "/computed/" : "/data/") + path
                node["bind"] = .string(path)
            }
            if path.hasPrefix("/data/") {
                let key = String(path.dropFirst(6))
                bound = data[key]
                if !input, bound == nil, computed[key] != nil {
                    path = "/computed/" + key
                    node["bind"] = .string(path)
                    codes.append("corrected_bind")
                }
            }
            if !input && path.hasPrefix("/computed/") { bound = computed[String(path.dropFirst(10))] }
        }
        let requiresBind = input || ["Metric","ChartBasic","Progress"].contains(type)
        if requiresBind && bound == nil {
            if !open { codes.append("invalid_bind_path: nodes.\(id).bind requires /data/<key> or /computed/<key>") }
            return false
        }
        func nonempty(_ key: String) -> Bool {
            node[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        func children(_ value: Value?) -> [Value] {
            (value?.stringArrayValue ?? []).filter { visit($0, depth: depth + 1) }.map(Value.string)
        }
        switch type {
        case "Card","Grid","Stack","Callout","Accordion":
            let ids = children(node["children"])
            guard !ids.isEmpty || (type == "Callout" && (nonempty("title") || nonempty("text") || bound != nil))
                    || (type == "Card" && nonempty("title")) else { return false }
            node["children"] = .array(ids)
        case "Tabs":
            var tabs = [Value]()
            for tab in node["tabs"]?.arrayValue ?? [] {
                guard let obj = tab.objectValue, let key = obj["id"]?.stringValue, GenUIFormula.identifier(key) else { continue }
                guard let child = obj["child"]?.stringValue, visit(child, depth: depth + 1) else { continue }
                tabs.append(.object(obj))
            }
            guard !tabs.isEmpty else { return false }
            node["tabs"] = .array(tabs)
        case "Text": guard nonempty("text") || bound != nil else { return false }
        case "BadgeRow": guard node["items"]?.arrayValue?.isEmpty == false || bound != nil else { return false }
        case "MediaImage": guard nonempty("mediaRef") || bound != nil || nonempty("caption") else { return false }
        case "Picker","Checklist","FilterChips":
            var optionIDs = Set<String>()
            let options = (node["options"]?.arrayValue ?? []).filter {
                guard let id = $0.objectValue?["id"]?.stringValue, !id.isEmpty,
                      $0.objectValue?["label"]?.stringValue?.isEmpty == false else { return false }
                return optionIDs.insert(id).inserted
            }
            guard !options.isEmpty else { codes.append("invalid_options"); return false }
            node["options"] = .array(options)
        case "Slider","Stepper":
            guard bound?.doubleValue != nil, (node["min"]?.doubleValue ?? 0) < (node["max"]?.doubleValue ?? 100)
            else { codes.append("invalid_range"); return false }
            if (node["step"]?.doubleValue ?? 1) <= 0 { node["step"] = .int(1); codes.append("defaulted_step") }
        case "ActionBar":
            if node["action"] == .string("reset") { node["fields"] = .array([]) }
            guard nonempty("label"), ["submit","ask","reset"].contains(node["action"]?.stringValue ?? ""),
                  let fields = node["fields"]?.arrayValue,
                  fields.allSatisfy({ data[$0.stringValue ?? ""] != nil }) else { codes.append("invalid_action"); return false }
        default: break
        }
        output[id] = node
        return true
    }
}
