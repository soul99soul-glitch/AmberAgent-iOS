import Foundation

/// Stored on the owning schedule. Run values and the Markdown fallback live only on the message.
struct ScheduledCardTemplate: Codable, Equatable, Sendable {
    typealias Object = [String: GenUIJSONValue]
    struct Field: Codable, Equatable, Sendable {
        let key: String
        let type: String?
        let description: String?
    }
    let nodes: [Object]
    let fields: [Field]

    private static let properties: [String: Set<String>] = [
        "Stack": ["children","axis","spacing"], "Grid": ["children","columns","spacing"],
        "Card": ["children","title","subtitle"], "Callout": ["children","title","label","bind"],
        "Text": ["bind","style","label"], "Metric": ["bind","label","format","unit"],
        "Timeline": ["bind","label"], "BadgeRow": ["bind","label"]
    ]
    private static let unsafe = try! NSRegularExpression(
        pattern: #"(?i)</?[a-z][^>]*>|(?:file|smb|ftp)://|(?:vbscript|javascript):|data:\s*(?:image|audio|video|text|application)/|/(Users|home|private/var)/|PRIVATE KEY-----"#)

    fileprivate static func safeText(_ text: String) -> Bool {
        unsafe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
    }

    static func object(_ raw: String) -> Object? {
        #if os(macOS)
        GenUIJSON.object(raw)
        #else
        GenUIWire.object(raw)
        #endif
    }

    static func json<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func identifier(_ id: String) -> Bool {
        #if os(macOS)
        GenUIFormula.identifier(id)
        #else
        GenUICompiler.validID(id)
        #endif
    }

    /// Check before normalization. Ordinary GenUI is allowed to prune invalid children or default
    /// unknown types to Text. Neither is appropriate when saving a reusable layout.
    static func validate(_ input: Object, data: Object? = nil) -> Self? {
        guard Set(input.keys).isSubset(of: ["nodes", "fields"]),
              let entries = input["nodes"]?.arrayValue, (1...64).contains(entries.count),
              input["fields"] == nil || input["fields"]?.arrayValue != nil else { return nil }
        var nodes = [Object]()
        var tree = [String: [String]]()
        var bindings = [String: String]()
        for entry in entries {
            guard let node = entry.objectValue,
                  let id = node["id"]?.stringValue, identifier(id), tree[id] == nil,
                  let type = node["type"]?.stringValue, let allowed = properties[type],
                  Set(node.keys).isSubset(of: allowed.union(["id","type","tone","variant","emphasis","icon"])) else { return nil }
            for (key, value) in node where key != "children" {
                if key == "columns" || key == "spacing" {
                    guard case .int(let n) = value, (key == "columns" ? 1...3 : 0...48).contains(n) else { return nil }
                } else {
                    guard let string = value.stringValue, string.utf16.count <= 96,
                          safeText(string) else { return nil }
                }
            }
            let children = node["children"]?.stringArrayValue ?? []
            if let value = node["children"] {
                guard ["Stack","Grid","Card","Callout"].contains(type),
                      value.arrayValue?.count == children.count else { return nil }
            }
            if type == "Callout", children.isEmpty, id == "root",
               (node["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            if let path = node["bind"] {
                guard let bind = path.stringValue, bind.hasPrefix("/data/"),
                      ["Text","Metric","Timeline","BadgeRow","Callout"].contains(type) else { return nil }
                let key = String(bind.dropFirst(6))
                guard identifier(key) else { return nil }
                let kind = type == "Timeline" || type == "BadgeRow" ? type : "scalar"
                guard bindings[key] == nil || bindings[key] == kind else { return nil }
                bindings[key] = kind
            } else if children.isEmpty { return nil }
            tree[id] = children
            nodes.append(node)
        }
        var visited = Set<String>()
        func visit(_ id: String, depth: Int) -> Bool {
            guard depth <= 8, visited.insert(id).inserted, let children = tree[id] else { return false }
            return children.allSatisfy { visit($0, depth: depth + 1) }
        }
        guard visit("root", depth: 1), visited.count == nodes.count,
              !bindings.isEmpty else { return nil }
        if let data, Set(data.keys) != Set(bindings.keys) { return nil }
        var fields = [String: Field]()
        for item in input["fields"]?.arrayValue ?? [] {
            guard let field = item.objectValue, Set(field.keys).isSubset(of: ["key","type","description"]),
                  let key = field["key"]?.stringValue, fields[key] == nil, bindings[key] != nil,
                  field.values.allSatisfy({ $0.stringValue.map { $0.count <= 160 && safeText($0) } == true }) else { return nil }
            fields[key] = Field(key: key, type: field["type"]?.stringValue, description: field["description"]?.stringValue)
        }
        for (key, kind) in bindings {
            let declared = fields[key]?.type
            let inferred: String?
            if kind == "scalar" {
                switch data?[key] {
                case .string(let text) where safeText(text) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: inferred = "string"
                case .int, .double: inferred = "number"
                case .bool: inferred = "boolean"
                case nil: inferred = nil
                default: return nil
                }
                if let declared, !["string","number","boolean"].contains(declared) { return nil }
            } else {
                inferred = "array"
                if let data {
                    guard let items = data[key]?.arrayValue else { return nil }
                    for item in items {
                        if kind == "BadgeRow", case .string(let label) = item {
                            guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, safeText(label) else { return nil }
                            continue
                        }
                        guard let row = item.objectValue, row.values.allSatisfy({ $0.stringValue.map(safeText) ?? true }) else { return nil }
                        if kind == "Timeline" {
                            guard row["title"]?.stringValue?.isEmpty == false,
                                  Set(row.keys).isSubset(of: ["title","start_at","end_at","all_day","source"]),
                                  row.allSatisfy({ $0.key == "all_day" ? $0.value.boolValue != nil : $0.value.stringValue != nil })
                            else { return nil }
                        } else {
                            guard row["label"]?.stringValue?.isEmpty == false,
                                  Set(row.keys).isSubset(of: ["label","tone","icon"]), row.values.allSatisfy({ $0.stringValue != nil })
                            else { return nil }
                        }
                    }
                }
            }
            if let declared, let inferred, declared != inferred { return nil }
            let hint = kind == "Timeline" ? "items: title,start_at,end_at" : kind == "BadgeRow" ? "items: label,tone" : nil
            fields[key] = Field(key: key, type: declared ?? inferred, description: fields[key]?.description ?? hint)
        }
        let template = Self(nodes: nodes, fields: fields.values.sorted { $0.key < $1.key })
        guard let json = json(template), json.utf8.count <= 32768 else { return nil }
        return template
    }

    var object: Object {
        ["nodes": .array(nodes.map(GenUIJSONValue.object)),
         "fields": .array(fields.map { field in
             var item: Object = ["key": .string(field.key)]
             item["type"] = field.type.map(GenUIJSONValue.string)
             item["description"] = field.description.map(GenUIJSONValue.string)
             return .object(item)
         })]
    }

    static func fromSurface(_ surface: GenUINativeSurface) -> Self? {
        // Keep free-form headings in this snapshot only. Future values belong in a bound Text.
        for node in surface.nodes.values {
            guard node["subtitle"] == nil else { return nil }
            if let title = node["title"]?.stringValue,
               title.range(of: #"^[\p{L} ]{1,12}$"#, options: .regularExpression) == nil { return nil }
        }
        let nodes = surface.nodes.keys.sorted().map { id -> GenUIJSONValue in
            var node = surface.nodes[id] ?? [:]
            node["id"] = .string(id)
            return .object(node)
        }
        return validate(["nodes": .array(nodes)], data: surface.data)
    }

    static func snapshot(_ raw: String, messageID: String? = nil) -> GenUINativeSurface? {
        guard let obj = object(raw), obj["v"] == .int(2), obj["mode"] == .string("native"),
              obj["root"] == .string("root"), let nodes = obj["nodes"]?.objectValue,
              let data = obj["data"]?.objectValue,
              obj["surfaceId"]?.stringValue?.isEmpty == false, obj["sourceMessageId"]?.stringValue?.isEmpty == false,
              obj["revision"] == .int(1), let fallback = obj["fallback"]?.stringValue, !fallback.isEmpty, safeText(fallback),
              !fallback.localizedCaseInsensitiveContains("[WATCH_SILENT]"),
              obj["live"] == nil || obj["live"] == .null,
              obj["computed"] == nil || obj["computed"] == .object([:]),
              Set(obj.keys).isSubset(of: ["v","mode","root","nodes","data","computed","live","surfaceId","revision",
                                           "sourceMessageId","sourceToolCallId","fallback","initialHeight","aspectRatio"])
        else { return nil }
        var entries = [GenUIJSONValue]()
        for (id, value) in nodes {
            guard var node = value.objectValue, node["id"] == nil else { return nil }
            node["id"] = .string(id)
            entries.append(.object(node))
        }
        guard validate(["nodes": .array(entries)], data: data) != nil,
              let surface = GenUINativeSurface.decodeValidated(from: raw, maxLiveChars: 0),
              messageID == nil || messageID?.lowercased() == surface.sourceMessageId.lowercased(),
              surface.nodes.count == nodes.count else { return nil }
        return surface
    }
}

enum ScheduledCardEdit {
    case replace(ScheduledCardTemplate), reset, disabled(Bool)
    static let keys: Set<String> = ["ui_template","reset_ui_template","ui_template_disabled"]
    struct Invalid: LocalizedError {
        var errorDescription: String? { "卡片样式无效。请仅传一个有效的 ui_template、reset_ui_template:true 或布尔值 ui_template_disabled。" }
    }
    static func parse(_ values: [String: Any]) throws -> Self? {
        let selected = values.filter { keys.contains($0.key) }
        guard !selected.isEmpty else { return nil }
        guard selected.count == 1 else { throw Invalid() }
        let raw = try JSONSerialization.data(withJSONObject: selected, options: [.withoutEscapingSlashes])
        guard let input = ScheduledCardTemplate.object(String(decoding: raw, as: UTF8.self)) else { throw Invalid() }
        if let disabled = input["ui_template_disabled"]?.boolValue { return .disabled(disabled) }
        if input["reset_ui_template"] == .bool(true) { return .reset }
        guard let obj = input["ui_template"]?.objectValue,
              let template = ScheduledCardTemplate.validate(obj) else { throw Invalid() }
        return .replace(template)
    }
}

protocol ScheduledCardOwner {
    var uiTemplate: ScheduledCardTemplate? { get set }
    var uiTemplateRevision: Int { get set }
    var uiTemplateDisabled: Bool { get set }
}

extension ScheduledCardOwner {
    mutating func applyStyle(_ edit: ScheduledCardEdit) {
        switch edit {
        case .replace(let template): uiTemplate = template; uiTemplateDisabled = false
        case .reset: uiTemplate = nil; uiTemplateDisabled = false
        case .disabled(let value):
            guard value != uiTemplateDisabled else { return }
            uiTemplateDisabled = value
        }
        uiTemplateRevision += 1
    }

    mutating func adoptStyle(_ template: ScheduledCardTemplate, revision: Int) {
        guard uiTemplateRevision == revision, uiTemplate == nil, !uiTemplateDisabled else { return }
        applyStyle(.replace(template))
    }

    func styleInfo(detail: Bool = false) throws -> [String: Any] {
        var result: [String: Any] = ["has_ui_template": uiTemplate != nil, "ui_template_revision": uiTemplateRevision,
                                     "ui_template_disabled": uiTemplateDisabled]
        if detail {
            result["ui_template"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(uiTemplate), options: .fragmentsAllowed)
        }
        return result
    }
}

/// A value captured at launch, never re-read from the schedule during generation.
struct ScheduledCardRun: Equatable, Sendable {
    let taskID: String
    let runID: String
    let revision: Int
    let template: ScheduledCardTemplate?
    let enabled: Bool

    init(taskID: String, runID: String, owner: some ScheduledCardOwner, enabled: Bool) {
        self.taskID = taskID
        self.runID = runID
        revision = owner.uiTemplateRevision
        template = owner.uiTemplate
        self.enabled = enabled && !owner.uiTemplateDisabled
    }

    var guidance: String {
        let layout = template.map { "沿用固定布局，只传 data 和 fallback。字段 " + (ScheduledCardTemplate.json($0.fields) ?? "") }
            ?? "传 nodes、data、fallback。nodes 为扁平数组，根 id=root，children 为节点 ID。仅 Stack Grid Card Callout Text Metric Timeline BadgeRow，动态标题也用 Text 的 bind=/data/<key>，静态标题仅限简短栏目名，禁止静态 text、交互和脚本。Timeline 数组项用 title/start_at/end_at。"
        return "定时任务仅在成功且需要展示时最后单独调用一次 render_native_ui，调用即结束本轮。\(layout) data 仅用本次真实值，fallback 为完整 Markdown 结论。盯梢命中时 fallback 以 [WATCH_TRIGGERED] 开头，静默时不要制卡。"
    }

    var schema: String {
        var properties: [String: Any] = ["data": ["type":"object"], "fallback": ["type":"string","minLength":1] as [String:Any]]
        if template == nil {
            properties["nodes"] = ["type":"array", "maxItems":64, "items":["type":"object"]]
        }
        let schema: [String: Any] = ["type":"object", "properties":properties,
                                     "required":properties.keys.sorted(), "additionalProperties":false]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: schema, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    func seal(_ raw: String, messageID: String, callID: String) -> GenUINativeSurface? {
        guard enabled, var input = ScheduledCardTemplate.object(raw),
              Set(input.keys) == (template == nil ? ["nodes","data","fallback"] : ["data","fallback"]),
              let values = input["data"]?.objectValue,
              let layout = template?.object ?? input["nodes"].map({ ["nodes": $0] }),
              let checked = ScheduledCardTemplate.validate(layout, data: values) else { return nil }
        guard let fallback = input["fallback"]?.stringValue, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ScheduledCardTemplate.safeText(fallback),
              !fallback.localizedCaseInsensitiveContains("[WATCH_SILENT]") else { return nil }
        if fallback.hasPrefix("[WATCH_TRIGGERED]") {
            input["fallback"] = .string(String(fallback.dropFirst("[WATCH_TRIGGERED]".count)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        input["nodes"] = layout["nodes"]
        guard let json = ScheduledCardTemplate.json(input),
              let surface = GenUINativeBridgeClient.normalizeRenderNativeTool(
                toolInputJson: json, surfaceId: "schedule_" + messageID, sourceMessageId: messageID,
                sourceToolCallId: callID).surface, surface.nodes.count == checked.nodes.count,
              let encoded = surface.toJSONString(), encoded.utf8.count <= 65536 else { return nil }
        return surface
    }
}

/// Private tool receipt. Only settlement may publish it as amber.genui.surface.
struct ScheduledCardReceipt: Codable, Equatable, Sendable {
    static let key = "amber.schedule.candidate"
    static let attemptKey = "amber.schedule.attempt"
    static let terminalKey = "amber.schedule.terminal"
    let taskID: String
    let runID: String
    let revision: Int
    let firstLayout: Bool
    let surface: GenUINativeSurface

    init(run: ScheduledCardRun, surface: GenUINativeSurface) {
        taskID = run.taskID
        runID = run.runID
        revision = run.revision
        firstLayout = run.template == nil
        self.surface = surface
    }

    static func read(_ raw: String, taskID: String, runID: String, callID: String) -> Self? {
        guard raw.utf8.count <= 68 * 1024,
              let receipt = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              receipt.taskID == taskID, receipt.runID == runID,
              receipt.surface.sourceToolCallId == callID,
              let json = receipt.surface.toJSONString(), ScheduledCardTemplate.snapshot(json) != nil else { return nil }
        return receipt
    }

    func snapshotJSON(messageID: String) -> String? {
        let result = GenUINativeSurface(surfaceId: "schedule_" + messageID,
            sourceMessageId: messageID, sourceToolCallId: surface.sourceToolCallId,
            fallback: surface.fallback, nodes: surface.nodes, data: surface.data)
        guard let raw = result.toJSONString(), raw.utf8.count <= 65536 else { return nil }
        return raw
    }
}

#if !AMBER_MAC_PREVIEW && canImport(Shared)
@preconcurrency import Shared

extension ScheduledCardRun {
    /// A render is only a candidate until the engine accepts the whole batch as terminal.
    func render(_ arguments: String, callID: String, allowSnapshot: Bool = true) -> IOSAgentToolOutcome {
        let raw = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        let fallback = (raw?["fallback"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var metadata = [ScheduledCardReceipt.attemptKey: runID]
        if allowSnapshot, let surface = seal(arguments, messageID: runID, callID: callID),
           let receipt = ScheduledCardTemplate.json(ScheduledCardReceipt(run: self, surface: surface)) {
            metadata[ScheduledCardReceipt.key] = receipt
        }
        return .filledParts([IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: fallback, metadata: nil), updates: metadata)])
    }
}

extension ScheduledCardReceipt {
    static func terminalTurn(_ message: UIMessage) -> (message: UIMessage, reply: String)? {
        guard message.role == .assistant, message.getTools().count == 1, let tool = message.getTools().first,
              tool.toolName == GenUINativeSurface.renderNativeToolName,
              let output = tool.output.first as? UIMessagePart.Text,
              let runID = IosToolOutputJsonBridge.shared.metadataString(part: output, key: attemptKey) else { return nil }
        let terminal = IosToolOutputJsonBridge.shared.mergeTextMetadata(part: output, updates: [terminalKey: runID])
        let marked = PromptTranscript.shared.doCopyTool(tool: tool, input: tool.input, output: [terminal])
        let parts = message.parts.map { $0 is UIMessagePart.Tool ? marked : $0 }
        return (UIMessage(id: message.id, role: message.role, parts: parts, annotations: message.annotations,
            createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
            usage: message.usage, translation: message.translation), output.text)
    }
}
#endif
