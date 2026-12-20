import Foundation
import Observation
import SwiftUI
#if !AMBER_MAC_PREVIEW && canImport(Shared)
@preconcurrency import Shared
#endif

// MARK: - Typed JSON Value

/// Sendable, Hashable JSON value matching KMP `JsonElement` for GenUI v2 `data`, `nodes`, and `computed`.
enum GenUIJSONValue: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([GenUIJSONValue])
    case object([String: GenUIJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([GenUIJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: GenUIJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported GenUI JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d.isFinite ? d : nil
        default: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(exactly: d.rounded())
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var arrayValue: [GenUIJSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: GenUIJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var stringArrayValue: [String] {
        arrayValue?.compactMap(\.stringValue) ?? []
    }

    var displayText: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return "\(i)"
        case .double(let d):
            if d.rounded() == d && abs(d) < 1e15 {
                return "\(Int64(d))"
            }
            return String(format: "%.2f", d)
        case .bool(let b): return b ? "是" : "否"
        case .array(let arr): return arr.map(\.displayText).joined(separator: "、")
        case .object: return ""
        case .null: return "—"
        }
    }
}

// MARK: - Protocol Snapshots & Receipts

struct GenUILivePayload: Codable, Equatable, Sendable {
    let html: String
    let runtime: [String]

    init(html: String, runtime: [String] = []) {
        self.html = html
        self.runtime = runtime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        html = try c.decodeIfPresent(String.self, forKey: .html) ?? ""
        runtime = try c.decodeIfPresent([String].self, forKey: .runtime) ?? []
    }
}

struct GenUINativeSurface: Codable, Equatable, Sendable {
    static let metadataKey = "amber.genui.surface"
    static let eventMetadataKey = "amber.genui.event"
    static let formulaErrorText = "暂无法计算"
    static let renderNativeToolName = "render_native_ui"
    static let renderLiveToolName = "render_live_widget"

    let v: Int
    let surfaceId: String
    let mode: String
    let revision: Int
    let sourceMessageId: String
    let sourceToolCallId: String?
    let fallback: String
    let initialHeight: Int?
    let aspectRatio: Double?
    let root: String
    var nodes: [String: [String: GenUIJSONValue]]
    let data: [String: GenUIJSONValue]
    var computed: [String: GenUIJSONValue]
    var live: GenUILivePayload?
    var diagnostics: [String] = []

    private enum CodingKeys: String, CodingKey {
        case v, surfaceId, mode, revision, sourceMessageId, sourceToolCallId, fallback, initialHeight
        case aspectRatio, root, nodes, data, computed, live
    }

    var isLiveMode: Bool {
        mode == "live" && live != nil && !(live?.html.isEmpty ?? true)
    }

    init(
        v: Int = 2,
        surfaceId: String,
        mode: String = "native",
        revision: Int = 1,
        sourceMessageId: String = "",
        sourceToolCallId: String? = nil,
        fallback: String,
        initialHeight: Int? = nil,
        aspectRatio: Double? = nil,
        root: String = "root",
        nodes: [String: [String: GenUIJSONValue]] = [:],
        data: [String: GenUIJSONValue] = [:],
        computed: [String: GenUIJSONValue] = [:],
        live: GenUILivePayload? = nil
    ) {
        self.v = v
        self.surfaceId = surfaceId
        self.mode = mode
        self.revision = revision
        self.sourceMessageId = sourceMessageId
        self.sourceToolCallId = sourceToolCallId
        self.fallback = fallback
        self.initialHeight = initialHeight
        self.aspectRatio = aspectRatio
        self.root = root
        self.nodes = nodes
        self.data = data
        self.computed = computed
        self.live = live
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 2
        surfaceId = try c.decode(String.self, forKey: .surfaceId)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "native"
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        sourceMessageId = try c.decodeIfPresent(String.self, forKey: .sourceMessageId) ?? ""
        sourceToolCallId = try c.decodeIfPresent(String.self, forKey: .sourceToolCallId)
        fallback = try c.decode(String.self, forKey: .fallback)
        initialHeight = try c.decodeIfPresent(Int.self, forKey: .initialHeight)
        aspectRatio = try c.decodeIfPresent(Double.self, forKey: .aspectRatio)
        root = try c.decodeIfPresent(String.self, forKey: .root) ?? "root"
        nodes = try c.decodeIfPresent([String: [String: GenUIJSONValue]].self, forKey: .nodes) ?? [:]
        data = try c.decodeIfPresent([String: GenUIJSONValue].self, forKey: .data) ?? [:]
        computed = try c.decodeIfPresent([String: GenUIJSONValue].self, forKey: .computed) ?? [:]
        live = try c.decodeIfPresent(GenUILivePayload.self, forKey: .live)
    }

    static func decodeValidated(from rawJSON: String) -> GenUINativeSurface? {
        decodeValidated(from: rawJSON, maxLiveChars: 28_000)
    }

    static func decodeValidated(from rawJSON: String, maxLiveChars: Int) -> GenUINativeSurface? {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        var compiler = GenUICompiler()
        guard let json = compiler.prepare(rawJSON, persisted: true) else { return nil }
        let outcomeJSON = GenUiNativeBridge.shared.validatePersistedSurface(
            surfaceJson: json,
            maxLiveChars: Int32(maxLiveChars)
        )
        guard let data = outcomeJSON.data(using: .utf8),
              let outcome = try? JSONDecoder().decode(GenUIValidationOutcomeDTO.self, from: data),
              outcome.valid,
              let snapshot = outcome.snapshot else {
            return nil
        }
        return compiler.restore(snapshot)
        #else
        guard let data = rawJSON.data(using: .utf8),
              let surface = try? JSONDecoder().decode(GenUINativeSurface.self, from: data),
              surface.v == 2, !surface.fallback.isEmpty else {
            return nil
        }
        if surface.mode == "live" {
            return surface.isLiveMode ? surface : nil
        }
        guard surface.mode == "native", surface.nodes[surface.root] != nil else {
            return nil
        }
        return surface
        #endif
    }

    func toJSONString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(self) else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }

    /// Maps data key -> human-readable label (and option labels) for natural-language receipt projection.
    func fieldLabel(for key: String) -> String {
        let bindPath = "/data/\(key)"
        for node in nodes.values {
            if node["bind"]?.stringValue == bindPath,
               let label = node["label"]?.stringValue, !label.isEmpty {
                return label
            }
        }
        return key
    }

    func formattedValue(for key: String, value: GenUIJSONValue) -> String {
        let bindPath = "/data/\(key)"
        for node in nodes.values where node["bind"]?.stringValue == bindPath {
            if let options = node["options"]?.arrayValue {
                let optionLabels = Dictionary(
                    uniqueKeysWithValues: options.compactMap { opt -> (String, String)? in
                        guard let obj = opt.objectValue,
                              let id = obj["id"]?.stringValue,
                              let label = obj["label"]?.stringValue else { return nil }
                        return (id, label)
                    }
                )
                if let single = value.stringValue, let label = optionLabels[single] {
                    return label
                }
                if let list = value.arrayValue {
                    let mapped = list.compactMap { item -> String? in
                        guard let id = item.stringValue else { return item.displayText }
                        return optionLabels[id] ?? id
                    }
                    return mapped.isEmpty ? "未选择" : mapped.joined(separator: "、")
                }
            }
            if let unit = node["unit"]?.stringValue, !unit.isEmpty {
                return "\(value.displayText) \(unit)"
            }
            if let format = node["format"]?.stringValue {
                return Self.formatMetric(value: value, format: format, unit: nil)
            }
        }
        return value.displayText
    }

    func computedLabel(for key: String) -> String {
        let bindPath = "/computed/\(key)"
        for node in nodes.values {
            if node["bind"]?.stringValue == bindPath,
               let label = node["label"]?.stringValue, !label.isEmpty {
                return label
            }
        }
        return key
    }

    func computedFormat(for key: String) -> (format: String?, unit: String?) {
        let bindPath = "/computed/\(key)"
        for node in nodes.values where node["bind"]?.stringValue == bindPath {
            return (node["format"]?.stringValue, node["unit"]?.stringValue)
        }
        return (nil, nil)
    }

    static func formatMetric(value: GenUIJSONValue, format: String?, unit: String?) -> String {
        if let num = value.doubleValue {
            let formattedNumber: String = {
                let formatter = NumberFormatter()
                formatter.numberStyle = .decimal
                formatter.maximumFractionDigits = (num.rounded() == num) ? 0 : 2
                return formatter.string(from: NSNumber(value: num)) ?? value.displayText
            }()
            switch format?.uppercased() {
            case "CNY": return "¥\(formattedNumber)"
            case "USD": return "$\(formattedNumber)"
            case "EUR": return "€\(formattedNumber)"
            case "PERCENT": return "\(formattedNumber)%"
            default:
                if let unit, !unit.isEmpty {
                    return "\(formattedNumber) \(unit)"
                }
                return formattedNumber
            }
        }
        if let unit, !unit.isEmpty {
            return "\(value.displayText) \(unit)"
        }
        return value.displayText
    }
}

struct GenUINativeEventReceipt: Codable, Equatable, Sendable {
    let v: Int
    let eventId: String
    let surfaceId: String
    let revision: Int
    let sourceMessageId: String
    let action: String
    let values: [String: GenUIJSONValue]
    let derived: [String: GenUIJSONValue]

    init(
        v: Int = 2,
        eventId: String,
        surfaceId: String,
        revision: Int,
        sourceMessageId: String,
        action: String,
        values: [String: GenUIJSONValue] = [:],
        derived: [String: GenUIJSONValue] = [:]
    ) {
        self.v = v
        self.eventId = eventId
        self.surfaceId = surfaceId
        self.revision = revision
        self.sourceMessageId = sourceMessageId
        self.action = action
        self.values = values
        self.derived = derived
    }

    func toJSONString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(self) else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }

    static func decode(from rawJSON: String) -> GenUINativeEventReceipt? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(GenUINativeEventReceipt.self, from: data)
    }

    /// Explicit whitelisted natural-language projection sent as the user message text
    /// so providers always receive the confirmed values without relying on metadata upload (§2.4).
    func projectedNaturalLanguageText(surface: GenUINativeSurface, actionLabel: String) -> String {
        var lines: [String] = []
        let cardTitle = surface.nodes[surface.root]?["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cardTitle, !cardTitle.isEmpty {
            lines.append("【\(cardTitle)】\(actionLabel)")
        } else {
            lines.append("已确认：\(actionLabel)")
        }
        for key in values.keys.sorted() {
            guard let val = values[key] else { continue }
            let label = surface.fieldLabel(for: key)
            let formatted = surface.formattedValue(for: key, value: val)
            lines.append("- \(label)：\(formatted)")
        }
        for key in derived.keys.sorted() {
            guard let val = derived[key] else { continue }
            let label = surface.computedLabel(for: key)
            let fmt = surface.computedFormat(for: key)
            let formatted = GenUINativeSurface.formatMetric(value: val, format: fmt.format, unit: fmt.unit)
            lines.append("- \(label)：\(formatted)")
        }
        return lines.joined(separator: "\n")
    }
}

struct GenUINativeEvaluation: Codable, Equatable, Sendable {
    var values: [String: GenUIJSONValue] = [:]
    var errors: [String: String] = [:]
    var affectedComputedKeys: [String] = []

    var hasError: Bool { !errors.isEmpty }
}

private struct GenUIValidationOutcomeDTO: Codable {
    struct Diagnostics: Codable {
        let codes: [String]
        let detail: String?
    }

    let snapshot: GenUINativeSurface?
    let fallbackText: String
    let valid: Bool
    let degradedToFallback: Bool
    let diagnostics: Diagnostics?
}

struct GenUIReducerStateDTO: Codable, Equatable, Sendable {
    let lifecycle: String
    var snapshot: GenUINativeSurface?
    let fallbackText: String
    let nextExpectedSeq: Int
    let isSealed: Bool
    let needsFullRebuild: Bool
}

// MARK: - KMP Bridge Client

enum GenUINativeBridgeClient {
    static let alreadyHandledReason = "already_handled: This turn already has an interactive card. Keep it and do not render a second card."

    static func evaluateFormulas(
        data: [String: GenUIJSONValue],
        computed: [String: GenUIJSONValue],
        previous: GenUINativeEvaluation? = nil,
        changedDataKeys: [String]? = nil
    ) -> GenUINativeEvaluation {
        guard !computed.isEmpty else { return GenUINativeEvaluation() }
        return GenUIFormula.run(data: data, computed: computed, previous: previous, changed: changedDataKeys)
    }

    static func parseFenceBody(
        _ fenceBody: String,
        surfaceId: String,
        sourceMessageId: String,
        isStreaming: Bool,
        succeeded: Bool = true,
        maxLiveChars: Int = 28_000,
        allowLiveMode: Bool = true
    ) -> GenUIReducerStateDTO? {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        var compiler = GenUICompiler()
        guard let body = compiler.fence(fenceBody, streaming: isStreaming) else { return nil }
        let raw = GenUiNativeBridge.shared.parseAndValidateFence(
            fenceBody: body,
            surfaceId: surfaceId,
            sourceMessageId: sourceMessageId,
            revision: 1,
            isStreaming: isStreaming,
            succeeded: succeeded,
            maxLiveChars: Int32(maxLiveChars),
            allowLiveMode: allowLiveMode
        )
        guard let data = raw.data(using: .utf8) else { return nil }
        var state = try? JSONDecoder().decode(GenUIReducerStateDTO.self, from: data)
        if let surface = state?.snapshot {
            let restored = compiler.restore(surface, open: state?.isSealed == false)
            state?.snapshot = restored
        }
        return state
        #else
        return nil
        #endif
    }

    static func normalizeRenderNativeTool(
        toolInputJson: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String
    ) -> (surface: GenUINativeSurface?, failureReason: String?) {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        var compiler = GenUICompiler()
        guard let json = compiler.prepare(toolInputJson, live: false) else {
            return (nil, "invalid_tool_json: Check keys, size and JSON structure.")
        }
        let raw = GenUiNativeBridge.shared.normalizeRenderNativeTool(
            toolInputJson: json,
            surfaceId: surfaceId,
            sourceMessageId: sourceMessageId,
            sourceToolCallId: sourceToolCallId,
            revision: 1
        )
        return decodeToolOutcome(raw, compiler: &compiler, hint: "Correct the native card arguments and try again.")
        #else
        return (nil, "native_ui_unavailable: Native cards are unavailable.")
        #endif
    }

    static func normalizeRenderLiveTool(
        toolInputJson: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
        maxLiveChars: Int = 28_000
    ) -> (surface: GenUINativeSurface?, failureReason: String?) {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        var compiler = GenUICompiler()
        guard let json = compiler.prepare(toolInputJson, live: true) else {
            return (nil, "invalid_tool_json: Check keys, size and JSON structure.")
        }
        let raw = GenUiNativeBridge.shared.normalizeRenderLiveTool(
            toolInputJson: json,
            surfaceId: surfaceId,
            sourceMessageId: sourceMessageId,
            sourceToolCallId: sourceToolCallId,
            revision: 1,
            maxLiveChars: Int32(maxLiveChars)
        )
        return decodeToolOutcome(raw, compiler: &compiler, hint: "Check html and runtime. Use self-contained offline HTML and supported bundled runtimes.")
        #else
        return (nil, "live_widget_unavailable: Live widgets are unavailable.")
        #endif
    }

    private static func decodeToolOutcome(
        _ raw: String,
        compiler: inout GenUICompiler,
        hint: String
    ) -> (surface: GenUINativeSurface?, failureReason: String?) {
        guard let outcome = try? JSONDecoder().decode(GenUIValidationOutcomeDTO.self, from: Data(raw.utf8)) else {
            return (nil, "invalid_validation_result: The card could not be created.")
        }
        if outcome.valid, let surface = outcome.snapshot {
            return (compiler.restore(surface), nil)
        }
        let codes = outcome.diagnostics?.codes.joined(separator: ", ") ?? ""
        let code = codes.isEmpty ? "invalid_surface" : codes
        return (nil, "\(code): \(outcome.diagnostics?.detail ?? hint)")
    }

    static func bindDirectToolResult(
        toolName: String,
        platform: String,
        rawJsonOutput: String,
        userPrompt: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
        enabled: Bool
    ) -> GenUINativeSurface? {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        guard let raw = GenUiToolDirectBinder.shared.bindToolResultJson(
            toolName: toolName,
            platform: platform,
            rawJsonOutput: rawJsonOutput,
            userPrompt: userPrompt,
            surfaceId: surfaceId,
            sourceMessageId: sourceMessageId,
            sourceToolCallId: sourceToolCallId,
            enabled: enabled
        ) else { return nil }
        return GenUINativeSurface.decodeValidated(from: raw)
        #else
        return nil
        #endif
    }
}

// MARK: - Top-level `genui` Fence Segment Parser (Streaming & Final)

enum GenUIFenceSegment: Equatable, Sendable {
    case text(String)
    case surface(GenUINativeSurface, isPreview: Bool)
    case loading(fallback: String?)
    case fallbackText(String)
}

enum GenUIFenceSegmentParser {
    static func mayContainGenUIFence(_ text: String) -> Bool {
        guard text.contains("genui") else { return false }
        var openFence: GenUISegmentedFenceFilter.OpeningFence?
        var context = GenUISegmentedFenceFilter.BlockContext()
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let fence = openFence {
                if GenUISegmentedFenceFilter.isClosingFence(line, marker: fence.marker, minLength: fence.runLength) {
                    openFence = nil
                }
            } else if context.isTopLevel(line), let fence = GenUISegmentedFenceFilter.parseOpeningFence(line) {
                if fence.genUITag == .genui { return true }
                openFence = fence
            }
        }
        return false
    }

    static func parse(
        _ markdown: String,
        isStreaming: Bool,
        surfaceIdPrefix: String,
        sourceMessageId: String,
        succeeded: Bool = true,
        maxLiveChars: Int = 28_000,
        allowLiveMode: Bool = true
    ) -> [GenUIFenceSegment] {
        guard mayContainGenUIFence(markdown) else {
            return [.text(markdown)]
        }
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var segments: [GenUIFenceSegment] = []
        var proseBuffer = ""
        var openFence: GenUISegmentedFenceFilter.OpeningFence?
        var blockContext = GenUISegmentedFenceFilter.BlockContext()
        var fenceBody = ""
        var fenceIndex = 0

        func flushProse() {
            let trimmed = proseBuffer.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            if !trimmed.isEmpty {
                segments.append(.text(trimmed))
            }
            proseBuffer = ""
        }

        for (idx, line) in lines.enumerated() {
            let isLast = idx == lines.count - 1
            if let fence = openFence {
                if GenUISegmentedFenceFilter.isClosingFence(line, marker: fence.marker, minLength: fence.runLength),
                   !isLast || !isStreaming {
                    openFence = nil
                    if fence.genUITag == .genui {
                        fenceIndex += 1
                        let surfaceId = "\(surfaceIdPrefix)_\(fenceIndex)"
                        if let reduced = GenUINativeBridgeClient.parseFenceBody(
                            fenceBody,
                            surfaceId: surfaceId,
                            sourceMessageId: sourceMessageId,
                            isStreaming: false,
                            succeeded: succeeded, maxLiveChars: maxLiveChars, allowLiveMode: allowLiveMode
                        ), reduced.isSealed, let snap = reduced.snapshot {
                            segments.append(.surface(snap, isPreview: isStreaming))
                        } else {
                            let fb = GenUINativeBridgeClient.parseFenceBody(
                                fenceBody,
                                surfaceId: surfaceId,
                                sourceMessageId: sourceMessageId,
                                isStreaming: false,
                                succeeded: false
                            )?.fallbackText ?? "界面暂不可用。"
                            segments.append(.fallbackText(fb))
                        }
                        fenceBody = ""
                    } else {
                        proseBuffer.append(contentsOf: line)
                        if !isLast { proseBuffer.append("\n") }
                    }
                } else {
                    if fence.genUITag == .genui {
                        fenceBody.append(contentsOf: line)
                        if !isLast { fenceBody.append("\n") }
                    } else {
                        proseBuffer.append(contentsOf: line)
                        if !isLast { proseBuffer.append("\n") }
                    }
                }
            } else if blockContext.isTopLevel(line),
                      let fence = GenUISegmentedFenceFilter.parseOpeningFence(line),
                      !isLast || !isStreaming {
                openFence = fence
                if fence.genUITag == .genui {
                    flushProse()
                    fenceBody = ""
                } else {
                    proseBuffer.append(contentsOf: line)
                    if !isLast { proseBuffer.append("\n") }
                }
            } else {
                proseBuffer.append(contentsOf: line)
                if !isLast { proseBuffer.append("\n") }
            }
        }

        if let openFence, openFence.genUITag == .genui {
            fenceIndex += 1
            let surfaceId = "\(surfaceIdPrefix)_\(fenceIndex)"
            if isStreaming {
                if let reduced = GenUINativeBridgeClient.parseFenceBody(
                    fenceBody,
                    surfaceId: surfaceId,
                    sourceMessageId: sourceMessageId,
                    isStreaming: true
                ), let snap = reduced.snapshot, snap.mode == "native", snap.nodes[snap.root] != nil {
                    segments.append(.surface(snap, isPreview: true))
                } else {
                    segments.append(.loading(fallback: nil))
                }
            } else {
                let fb = GenUINativeBridgeClient.parseFenceBody(
                    fenceBody,
                    surfaceId: surfaceId,
                    sourceMessageId: sourceMessageId,
                    isStreaming: false,
                    succeeded: false
                )?.fallbackText ?? "界面暂不可用。"
                segments.append(.fallbackText(fb))
            }
        }

        flushProse()
        return segments.isEmpty ? [.text(markdown)] : segments
    }
}

// MARK: - Source Key, Draft, & Host

struct GenUINativeSource: Codable, Hashable, Sendable {
    let conversationID: String
    let branchNodeID: String
    let messageID: String
    let surfaceID: String
    let revision: Int

    var receiptKey: GenUINativeReceiptKey {
        GenUINativeReceiptKey(
            conversationID: conversationID.lowercased(),
            branchNodeID: branchNodeID.lowercased(),
            messageID: messageID.lowercased(),
            surfaceID: surfaceID,
            revision: revision
        )
    }
}

struct GenUINativeReceiptKey: Codable, Hashable, Sendable {
    let conversationID: String
    let branchNodeID: String
    let messageID: String
    let surfaceID: String
    let revision: Int
}

struct GenUINativeDraft: Codable, Equatable, Sendable {
    /// Only user-edited `/data/{key}` overrides; late model defaults never overwrite these keys (§2.2).
    var editedValues: [String: GenUIJSONValue]
    /// Display-only local tab state (not uploaded unless explicitly requested in ActionBar fields).
    var tabSelections: [String: String]
    var revision: Int

    init(
        editedValues: [String: GenUIJSONValue] = [:],
        tabSelections: [String: String] = [:],
        revision: Int = 0
    ) {
        self.editedValues = editedValues
        self.tabSelections = tabSelections
        self.revision = revision
    }
}

struct GenUINativeHeightKey: Codable, Hashable, Sendable {
    let surfaceID: String
    let revision: Int
    let widthBucket: Int
}

enum GenUINativeSubmitResult: Equatable, Sendable {
    case started
    case saved
    case failure(String)
}

/// Shared cross-platform host for GenUI v2 Native surfaces:
/// - Reuses `IOSIntelligentUIStateStore` for durable local drafts & measured height hints.
/// - Reconciles per-branch receipts strictly by `(conversationID, branchNodeID, messageID, surfaceID, revision)`
///   so cloned/switched branches never mis-lock cards.
/// - Allocates stable `eventId` per attempt (reused across retries), serializes submission, and dedupes `submit`/`ask`.
@MainActor
@Observable
final class GenUINativeHost: Equatable {
    nonisolated static func == (lhs: GenUINativeHost, rhs: GenUINativeHost) -> Bool {
        lhs === rhs
    }

    struct BranchReceiptMessage: Sendable {
        let messageID: String
        let roleIsUser: Bool
        let branchNodeID: String
        let eventReceipts: [GenUINativeEventReceipt]
    }

    @ObservationIgnored var mediaAttachments: (GenUINativeSource) -> [String] = { _ in [] }
    let stateStore: IOSIntelligentUIStateStore
    private(set) var submittedReceipts: [GenUINativeReceiptKey: GenUINativeEventReceipt] = [:]
    private(set) var completedAskEventIDs: Set<String> = []
    private(set) var pendingSources: Set<GenUINativeReceiptKey> = []

    @ObservationIgnored private var activeAttemptEventIDs: [GenUINativeReceiptKey: String] = [:]
    @ObservationIgnored private let submitHandler: @MainActor (
        _ source: GenUINativeSource,
        _ surface: GenUINativeSurface,
        _ receipt: GenUINativeEventReceipt,
        _ naturalText: String
    ) async -> GenUINativeSubmitResult

    init(
        stateStore: IOSIntelligentUIStateStore,
        submitHandler: @escaping @MainActor (
            _ source: GenUINativeSource,
            _ surface: GenUINativeSurface,
            _ receipt: GenUINativeEventReceipt,
            _ naturalText: String
        ) async -> GenUINativeSubmitResult
    ) {
        self.stateStore = stateStore
        self.submitHandler = submitHandler
    }

    func effectiveData(for source: GenUINativeSource, surface: GenUINativeSurface) -> [String: GenUIJSONValue] {
        let draft = stateStore.genUiDraft(for: source)
        var merged = surface.data
        // Late model defaults never overwrite user-edited fields (§2.2).
        for (key, value) in draft.editedValues {
            merged[key] = value
        }
        return merged
    }

    func tabSelection(for source: GenUINativeSource, nodeID: String, defaultTabID: String?) -> String? {
        stateStore.genUiDraft(for: source).tabSelections[nodeID] ?? defaultTabID
    }

    func updateField(source: GenUINativeSource, key: String, value: GenUIJSONValue) {
        stateStore.updateGenUiField(source: source, key: key, value: value)
        // Editing a field invalidates any previous retry eventId for that source
        activeAttemptEventIDs.removeValue(forKey: source.receiptKey)
    }

    func updateTab(source: GenUINativeSource, nodeID: String, tabID: String) {
        stateStore.updateGenUiTab(source: source, nodeID: nodeID, tabID: tabID)
    }

    func resetDraft(source: GenUINativeSource) {
        stateStore.resetGenUiDraft(source: source)
        activeAttemptEventIDs.removeValue(forKey: source.receiptKey)
    }

    func measuredHeightHint(surfaceID: String, revision: Int, width: CGFloat) -> CGFloat? {
        let bucket = max(1, Int((width / 40).rounded()) * 40)
        return stateStore.genUiMeasuredHeight(surfaceID: surfaceID, revision: revision, widthBucket: bucket)
    }

    func recordMeasuredHeight(surfaceID: String, revision: Int, width: CGFloat, height: CGFloat) {
        guard height.isFinite, height >= 40, height <= 2400 else { return }
        let bucket = max(1, Int((width / 40).rounded()) * 40)
        stateStore.recordGenUiMeasuredHeight(surfaceID: surfaceID, revision: revision, widthBucket: bucket, height: height)
    }

    func isSubmitted(source: GenUINativeSource) -> Bool {
        submittedReceipts[source.receiptKey] != nil
    }

    func isPending(source: GenUINativeSource) -> Bool {
        pendingSources.contains(source.receiptKey)
    }

    /// Reconcile active branch receipts so only receipts belonging to the current branch
    /// and strictly following their source assistant message lock the card (§2.4).
    func refreshReceipts(conversationID: String, activeBranchMessages: [BranchReceiptMessage]) {
        let convLower = conversationID.lowercased()
        var next = submittedReceipts.filter { $0.key.conversationID != convLower }
        var nextAsks = completedAskEventIDs
        var messageOrder: [String: (index: Int, branchNodeID: String)] = [:]
        for (idx, msg) in activeBranchMessages.enumerated() {
            messageOrder[msg.messageID.lowercased()] = (idx, msg.branchNodeID.lowercased())
        }
        for (userIdx, msg) in activeBranchMessages.enumerated() where msg.roleIsUser {
            for receipt in msg.eventReceipts {
                let sourceIDLower = receipt.sourceMessageId.lowercased()
                guard let sourceInfo = messageOrder[sourceIDLower],
                      sourceInfo.index < userIdx else {
                    continue
                }
                if receipt.action == "submit" {
                    let key = GenUINativeReceiptKey(
                        conversationID: convLower,
                        branchNodeID: sourceInfo.branchNodeID,
                        messageID: sourceIDLower,
                        surfaceID: receipt.surfaceId,
                        revision: receipt.revision
                    )
                    next[key] = receipt
                } else if receipt.action == "ask" {
                    nextAsks.insert(receipt.eventId)
                }
            }
        }
        if next != submittedReceipts {
            submittedReceipts = next
        }
        if nextAsks != completedAskEventIDs {
            completedAskEventIDs = nextAsks
        }
    }

    func submit(
        source: GenUINativeSource,
        surface: GenUINativeSurface,
        action: String,
        actionLabel: String,
        fields: [String]
    ) async -> GenUINativeSubmitResult {
        if action == "reset" {
            resetDraft(source: source)
            return .saved
        }
        guard action == "submit" || action == "ask" else {
            return .failure("不支持的操作类型。")
        }
        let key = source.receiptKey
        guard !pendingSources.contains(key) else {
            return .failure("正在提交中，请稍候。")
        }
        if action == "submit", submittedReceipts[key] != nil {
            return .failure("该选择已提交，不可重复提交。")
        }

        // Recompute formulas before submission and block if any error exists (§2.2 & §2.4)
        let currentData = effectiveData(for: source, surface: surface)
        let evaluation = GenUINativeBridgeClient.evaluateFormulas(
            data: currentData,
            computed: surface.computed
        )
        if evaluation.hasError {
            return .failure("部分数值暂无法计算，请调整后再提交。")
        }

        // Tabs keep display state. A Text with static content never reads its binding.
        let visibleBindings = Set(surface.visibleNodes(data: currentData, computed: evaluation.values,
            selections: stateStore.genUiDraft(for: source).tabSelections).compactMap { node -> String? in
            switch node["type"]?.stringValue {
            case "Tabs": return nil
            case "Text" where node["text"]?.stringValue?.isEmpty == false: return nil
            default: return node["bind"]?.stringValue
            }
        })
        let projectedValues = currentData.filter { fields.contains($0.key) && visibleBindings.contains("/data/\($0.key)") }

        // Reuse the formula graph to find values that depend on excluded fields, even through other formulas.
        let excludedKeys = currentData.keys.filter { projectedValues[$0] == nil }
        let receiptEvaluation = excludedKeys.isEmpty ? evaluation : GenUINativeBridgeClient.evaluateFormulas(
            data: projectedValues,
            computed: surface.computed,
            previous: evaluation,
            changedDataKeys: excludedKeys
        )
        let excludedComputedKeys = excludedKeys.isEmpty ? [] : Set(receiptEvaluation.affectedComputedKeys)
        let projectedDerived = receiptEvaluation.values.filter {
            visibleBindings.contains("/computed/\($0.key)") && !excludedComputedKeys.contains($0.key)
        }

        // Allocate stable eventId; retries reuse the same eventId until persisted (§2.4)
        let eventId = activeAttemptEventIDs[key] ?? "ev_\(UUID().uuidString.lowercased())"
        activeAttemptEventIDs[key] = eventId

        if action == "ask", completedAskEventIDs.contains(eventId) {
            return .failure("该追问已发送。")
        }

        let receipt = GenUINativeEventReceipt(
            v: 2,
            eventId: eventId,
            surfaceId: surface.surfaceId,
            revision: surface.revision,
            sourceMessageId: source.messageID,
            action: action,
            values: projectedValues,
            derived: projectedDerived
        )
        let naturalText = receipt.projectedNaturalLanguageText(surface: surface, actionLabel: actionLabel)

        pendingSources.insert(key)
        defer { pendingSources.remove(key) }

        try? await stateStore.flush()

        let result = await submitHandler(source, surface, receipt, naturalText)
        switch result {
        case .started, .saved:
            // Lock card ONLY after durable persistence succeeds (§2.4)
            activeAttemptEventIDs.removeValue(forKey: key)
            if action == "submit" {
                submittedReceipts[key] = receipt
            } else if action == "ask" {
                completedAskEventIDs.insert(eventId)
            }
        case .failure:
            // Preserve draft & eventId for retry (§2.4)
            break
        }
        return result
    }

    /// Submits a user-confirmed `ui/message` from a Live surface through the exact same
    /// Wave 2 durable receipt loop (`metadata["amber.genui.event"]`) without bypassing confirmation (§3.3).
    func submitLiveMessage(
        source: GenUINativeSource,
        surface: GenUINativeSurface,
        receipt: GenUINativeEventReceipt,
        naturalText: String
    ) async -> GenUINativeSubmitResult {
        let key = source.receiptKey
        guard !pendingSources.contains(key) else {
            return .failure("正在提交，请稍候。")
        }
        if completedAskEventIDs.contains(receipt.eventId) {
            return .failure("该消息已发送。")
        }
        pendingSources.insert(key)
        defer { pendingSources.remove(key) }
        let result = await submitHandler(source, surface, receipt, naturalText)
        switch result {
        case .started, .saved:
            completedAskEventIDs.insert(receipt.eventId)
        case .failure:
            break
        }
        return result
    }
}

// MARK: - SwiftUI Environment Keys

extension EnvironmentValues {
    @Entry var genUINativeHost: GenUINativeHost? = nil
    @Entry var genUINativeConversationID: String? = nil
    @Entry var genUINativeBranchNodeID: String? = nil
    @Entry var genUINativeBusy: Bool = false
    @Entry var genUINativeActionsEnabled: Bool = true
    @Entry var genUILiveWidgetsEnabled: Bool = true
    @Entry var genUIMaxLiveHeight: CGFloat = 720
    @Entry var genUIMaxLiveChars: Int = GenUILiveSandbox.defaultMaxLiveChars
}
