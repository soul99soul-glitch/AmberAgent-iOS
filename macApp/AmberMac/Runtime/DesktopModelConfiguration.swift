import Foundation

enum DesktopReasoningLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, auto, low, medium, high, xhigh, max
    var id: String { rawValue }
    var isEnabled: Bool { self != .off }
    var title: String {
        switch self {
        case .off: "关闭"
        case .auto: "自动"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        case .xhigh: "超高"
        case .max: "最大"
        }
    }
}

/// Aligns composer and settings thinking-level options with KMP `ReasoningPolicy` and `ModelRegistry`.
///
/// Relationship with DeepSeek `/boost`: the two are orthogonal and neither overrides the other.
/// - The thinking level is the only source for request-body reasoning fields (OpenAI `reasoning_effort`,
///   Claude `thinking` / `output_config.effort`). It is stored per model and always passed through
///   `coercedLevel` against `supportedLevels` before sending.
/// - `/boost` is per conversation and only appends `DesktopDeepSeekBoost.prompt` as a system message
///   for DeepSeek models. It never raises, lowers, or resets the thinking level, and turning it off
///   leaves the chosen level untouched.
enum DesktopThinkingPolicy {
    private static let generic: [DesktopReasoningLevel] = [.off, .auto, .low, .medium, .high, .xhigh]
    private static let fiveLevels: [DesktopReasoningLevel] = [.low, .medium, .high, .xhigh, .max]

    fileprivate static let kimiFlashLevels: [DesktopReasoningLevel] = [.low, .high, .max]

    static func supportedLevels(
        for model: DesktopModelConfiguration?,
        provider: DesktopProviderConfiguration?
    ) -> [DesktopReasoningLevel] {
        guard let model, model.enabled else { return [] }
        if let declared = model.effectiveDeclaredLevels {
            return declared
        }
        return supportedLevels(
            modelID: model.modelID,
            kind: provider?.kind ?? .openAI,
            providerName: provider?.name ?? "",
            baseURL: provider?.baseURL ?? "",
            authMode: provider?.authMode ?? .apiKey
        )
    }

    /// Normalizes gateway-declared reasoning effort strings (e.g. Magpie `/v1/models` `reasoning_levels`)
    /// into `DesktopReasoningLevel` options. Returns `nil` when the gateway omitted the field.
    static func parseDeclaredLevels(_ raw: [String]?, modelID: String = "") -> [DesktopReasoningLevel]? {
        guard let raw else { return nil }
        if raw.isEmpty { return [] }
        var levels: [DesktopReasoningLevel] = []
        for item in raw {
            let mapped: DesktopReasoningLevel?
            switch item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "none", "off": mapped = .off
            case "auto": mapped = .auto
            case "minimal", "low": mapped = .low
            case "medium": mapped = .medium
            case "high": mapped = .high
            case "xhigh": mapped = .xhigh
            case "max", "ultra": mapped = .max
            default: mapped = nil
            }
            if let mapped, !levels.contains(mapped) {
                levels.append(mapped)
            }
        }
        guard !levels.isEmpty else { return [] }
        // Preserve the legacy optional effort for gateway groups, but never invent an
        // off choice for a family whose native policy requires thinking.
        let inferred = supportedLevels(modelID: modelID, kind: .openAI)
        if !levels.contains(.off), inferred.isEmpty || inferred.contains(.off) {
            levels.insert(.off, at: 0)
        }
        return levels
    }

    static func supportedLevels(
        modelID: String,
        kind: DesktopProviderKind,
        providerName: String = "",
        baseURL: String = "",
        authMode: DesktopProviderAuthMode = .apiKey
    ) -> [DesktopReasoningLevel] {
        let id = normalizedModelID(modelID)
        guard !id.isEmpty else { return [] }
        if host(of: baseURL) == "grok.com" { return [] }
        let routingKey = providerRoutingKey(kind: kind, name: providerName, baseURL: baseURL, authMode: authMode)

        let leaf = id.split(separator: "/").last.map(String.init) ?? id
        if leaf == "3.1-flash-lite-image" || leaf.hasPrefix("gemini-3.1-flash-lite-image") { return [.off, .auto, .high] }
        if leaf.contains("nano-banana") || leaf.contains("-image") || leaf.hasPrefix("image-")
            || leaf.contains("embedding") || leaf.contains("rerank") || leaf.contains("whisper")
            || leaf.split(separator: "-").contains("tts") || leaf.contains("moderation")
            || leaf.range(of: #"^gpt-(?:4o?|3|5-chat|5[.-]3)(?:$|[-.:])"#, options: .regularExpression) != nil
            || (leaf.contains("qwen") && (leaf.contains("coder") || leaf.contains("qwen-mt")))
            || isMiniMaxM2(id) || isKimiK27Code(id) { return [] }

        if isClaudeAlwaysThinking(leaf) {
            return isClaudeFixedEffort(leaf) ? fiveLevels : [.auto] + fiveLevels
        }
        if leaf.range(of: #"^(?:claude-)?haiku-5[.-]5(?:$|[-.:])"#, options: .regularExpression) != nil {
            return [.off] + fiveLevels
        }
        if isGemini4(leaf) {
            return isGemini4XHigh(leaf)
                ? [.low, .medium, .high, .xhigh] : [.low, .medium, .high]
        }
        if isGlm54(leaf) { return [.low, .high, .max] }
        if isKimi32Flash(leaf) { return kimiFlashLevels }
        if isMiniMaxM4(leaf) || isStep5(leaf) { return fiveLevels }
        if isQwen4Max(leaf) { return [.off, .low, .high, .xhigh] }
        if isOpenAIGpt6(leaf) {
            return leaf.hasPrefix("gpt-6.1-terra") || leaf.hasPrefix("gpt-6-1-terra") ? [.off] + fiveLevels : fiveLevels
        }

        if id.contains("claude") || kind == .claude {
            guard isClaudeReasoningModel(id) else {
                let legacy = leaf.range(of: #"^(?:claude-)?(?:(?:opus|sonnet|haiku)-)?[123](?:$|[-.])"#, options: .regularExpression) != nil
                return legacy ? [] : generic
            }
            if isClaudeOpus47(id) || isClaudeCurrentFull(id) {
                return [.off, .auto, .low, .medium, .high, .xhigh, .max]
            }
            if id.contains("4-5") || id.contains("4.5") {
                return [.off, .auto, .low, .medium, .high, .max]
            }
            if id.contains("sonnet") && (id.contains("4-6") || id.contains("4.6")) {
                return [.off, .auto, .low, .medium, .high]
            }
            return [.off, .auto, .low, .medium, .high, .xhigh]
        }

        if isKimiK3(leaf) { return [.low, .high, .max] }
        if id.contains("kimi") || id.contains("moonshot") || routingKey == "kimi" {
            return [.off, .auto]
        }

        if isGlm53(id) { return [.off, .low, .high, .max] }
        if isGlm52(id) { return [.off, .high, .max] }
        if isGlm5Effort(id) { return [.off, .low, .medium, .high, .xhigh] }
        if id.contains("glm") || id.contains("zhipu") || routingKey == "zhipu" {
            return [.off, .auto]
        }

        if isDeepSeekV4(id) { return [.off, .low, .high, .max] }
        if id.contains("deepseek") || routingKey == "deepseek" {
            return [.off, .auto]
        }

        if isQwen38Max(id) { return [.off, .low, .medium, .xhigh] }
        if id.contains("mimo") || routingKey == "mimo" { return [.off, .auto] }
        if isMiniMaxM3(id) || routingKey == "minimax" { return [.off, .auto] }
        if isQwenPlusBinary(id) { return [.off, .auto] }
        if isQwenReasoningModel(id) { return generic }

        if kind == .gemini || routingKey == "gemini" || id.contains("gemini") {
            return geminiLevels(id)
        }

        if isGrok46(id) || isGrok47(id) || (routingKey == "xai" && (id.contains("4.6") || id.contains("4.7"))) {
            return [.low, .medium, .high, .xhigh]
        }
        if isGrok45(id) || id.contains("grok-4") || id.contains("grok-3-mini") || (routingKey == "xai" && id.contains("grok")) {
            return [.off, .low, .medium, .high]
        }

        if isOpenAIReasoningModel(id) {
            return [.off, .low, .medium, .high, .xhigh, .max]
        }

        if routingKey == "ark" || leaf.hasPrefix("doubao-seed") || leaf.hasPrefix("seed-2-") || leaf.hasPrefix("seed-2.")
            || id.contains("doubao-1-6") || id.contains("doubao-1.6")
            || id.contains("doubao-1-8") || id.contains("doubao-1.8")
            || id.contains("step-3") || id.contains("intern-s1") {
            return [.off, .auto]
        }

        return generic
    }

    private static func preferredLevel(for modelID: String) -> DesktopReasoningLevel? {
        let id = normalizedModelID(modelID)
        let leaf = id.split(separator: "/").last.map(String.init) ?? id
        if isKimi32Flash(leaf) { return .high }
        if isKimiK3(leaf) || isGlm54(leaf) || isMiniMaxM4(leaf) { return .max }
        if isGemini4(leaf) { return isGemini4XHigh(leaf) ? .high : .medium }
        if isOpenAIGpt6(leaf) { return .medium }
        if isClaudeFixedEffort(leaf) {
            return leaf.contains("fable") || leaf.contains("mythos") ? .high : .medium
        }
        if isStep5(leaf) || isGrok46(leaf) || isGrok47(leaf) || isQwen4Max(leaf) { return .high }
        return nil
    }

    static func coercedLevel(
        _ level: DesktopReasoningLevel,
        supported: [DesktopReasoningLevel], modelID: String? = nil, auxiliary: Bool = false
    ) -> DesktopReasoningLevel {
        guard !supported.isEmpty else { return .off }
        if supported.contains(level) { return level }
        // Chat stores an unset effort as off. An auxiliary off explicitly asks for minimum effort.
        if level == .auto || (level == .off && !auxiliary),
           let modelID, let preferred = preferredLevel(for: modelID), supported.contains(preferred) {
            return preferred
        }
        if level == .off { return supported.first ?? .off }
        if level == .auto {
            for candidate in [DesktopReasoningLevel.medium, .high, .low] where supported.contains(candidate) {
                return candidate
            }
            return supported.first { $0 != .off } ?? .off
        }
        if level == .xhigh || level == .max {
            if supported.contains(.max) { return .max }
            if supported.contains(.xhigh) { return .xhigh }
            if supported.contains(.high) { return .high }
        }
        if level == .medium, supported.contains(.high) { return .high }
        if level.isEnabled, supported.contains(.auto) { return .auto }
        return supported.first { $0 != .off } ?? .off
    }

    static func editorLevels(
        for model: DesktopModelConfiguration,
        kind: DesktopProviderKind,
        providerName: String = "",
        baseURL: String = "",
        authMode: DesktopProviderAuthMode = .apiKey
    ) -> [DesktopReasoningLevel] {
        model.effectiveDeclaredLevels ?? supportedLevels(
            modelID: model.modelID,
            kind: kind,
            providerName: providerName,
            baseURL: baseURL,
            authMode: authMode
        )
    }

    fileprivate static func normalizedModelID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
    }

    private static func host(of baseURL: String) -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let components = URLComponents(string: trimmed), let host = components.host {
            return host.lowercased()
        }
        let afterScheme = trimmed.components(separatedBy: "://").last ?? trimmed
        let authority = afterScheme.components(separatedBy: "/").first ?? afterScheme
        let withoutPort = authority.components(separatedBy: ":").first ?? authority
        return withoutPort.lowercased()
    }

    private static func providerRoutingKey(
        kind: DesktopProviderKind,
        name: String,
        baseURL: String,
        authMode: DesktopProviderAuthMode
    ) -> String {
        switch kind {
        case .claude: return "claude"
        case .gemini: return "gemini"
        case .openAI, .responses:
            switch authMode {
            case .zhipuCodingPlan: return "zhipu"
            case .kimiCodingPlan: return "kimi"
            case .mimoCodingPlan: return "mimo"
            case .minimaxTokenPlan: return "minimax"
            case .grokOAuth: return "xai"
            case .codexOAuth, .chatgptSiwc: return "openai"
            case .apiKey, .antigravityOAuth: break
            }
            let endpoint = "\(baseURL) \(name)".lowercased()
            let parsedHost = host(of: baseURL)
            if parsedHost == "ark.cn-beijing.volces.com" { return "ark" }
            if endpoint.contains("deepseek") { return "deepseek" }
            if endpoint.contains("moonshot") || endpoint.contains("kimi") { return "kimi" }
            if endpoint.contains("bigmodel") || endpoint.contains("zhipu") { return "zhipu" }
            if endpoint.contains("xiaomimimo") || endpoint.contains("mimo") { return "mimo" }
            if endpoint.contains("minimax") { return "minimax" }
            if parsedHost == "api.x.ai" || parsedHost == "cli-chat-proxy.grok.com"
                || name.caseInsensitiveCompare("xai") == .orderedSame
                || name.caseInsensitiveCompare("x.ai") == .orderedSame { return "xai" }
            if parsedHost == "api.openai.com" || name.caseInsensitiveCompare("openai") == .orderedSame { return "openai" }
            return ""
        }
    }

    private static func isClaudeReasoningModel(_ id: String) -> Bool {
        if isClaudeOpus47(id) || isClaudeCurrentFull(id) { return true }
        if id.contains("3-7") || id.contains("3.7") { return true }
        return id.range(of: #"(?:^|[-/])claude-(?:(?:opus|sonnet|haiku)-)?[45](?:$|[-.])"#, options: .regularExpression) != nil
            || id.range(of: #"(?:^|[-/])(?:opus|sonnet|haiku)-[45](?:$|[-.])"#, options: .regularExpression) != nil
    }

    private static func isClaudeFixedEffort(_ id: String) -> Bool {
        id.range(of: #"(?:^|-)(?:(?:opus|sonnet)-5[.-]6|(?:fable|mythos)-5[.-]2)(?:$|[-.:])"#, options: .regularExpression) != nil
    }

    private static func isClaudeAlwaysThinking(_ id: String) -> Bool {
        id.contains("fable") || id.contains("mythos") || id.contains("opus-5-5") || id.contains("opus-5.5")
            || isClaudeFixedEffort(id)
    }

    private static func isClaudeOpus47(_ id: String) -> Bool {
        id.contains("opus") && (id.contains("4-7") || id.contains("4.7"))
    }

    private static func isClaudeCurrentFull(_ id: String) -> Bool {
        if id.contains("opus-5") || id.contains("sonnet-5") || id.contains("haiku-5") { return true }
        return id.contains("opus") && (id.contains("4-8") || id.contains("4.8"))
    }

    fileprivate static func isKimiK3(_ leaf: String) -> Bool {
        leaf.range(of: #"^(?:k|kimi-?k?)3($|[-.])"#, options: .regularExpression) != nil
    }

    static func isKimi32Flash(_ modelID: String) -> Bool {
        normalizedModelID(modelID).range(of: #"(?:^|/)(?:kimi-?k?|k)3[.-]2-flash(?:$|[-.:])"#,
                                         options: .regularExpression) != nil
    }

    private static func isGemini4XHigh(_ leaf: String) -> Bool {
        leaf.hasPrefix("gemini-4-neon") || leaf.hasPrefix("gemini-4-hydrogen")
    }

    private static func isGemini4(_ leaf: String) -> Bool {
        leaf == "gemini-4" || leaf.hasPrefix("gemini-4-") || leaf.hasPrefix("gemini-4.")
    }

    private static func isQwen4Max(_ leaf: String) -> Bool {
        leaf.hasPrefix("qwen4-max") || leaf.hasPrefix("qwen-4-max")
    }

    fileprivate static func isGlm54(_ leaf: String) -> Bool {
        leaf.range(of: #"^glm-5[.-]4(?:$|-)"#, options: .regularExpression) != nil
    }

    fileprivate static func isMiniMaxM4(_ leaf: String) -> Bool {
        leaf.range(of: #"^mini-?max-m4(?:$|[-.])"#, options: .regularExpression) != nil
    }

    fileprivate static func isStep5(_ leaf: String) -> Bool {
        leaf == "step-5" || leaf.hasPrefix("step-5-")
    }

    private static func isKimiK27Code(_ id: String) -> Bool {
        id.contains("k2.7-code") || id.contains("k2-7-code")
    }

    private static func isGlm53(_ id: String) -> Bool {
        id.contains("glm-5.3") || id.contains("glm-5-3")
    }

    private static func isGlm52(_ id: String) -> Bool {
        id.contains("glm-5.2") || id.contains("glm-5-2")
    }

    private static func isGlm5Effort(_ id: String) -> Bool {
        if isGlm53(id) || isGlm52(id) { return false }
        if id.contains("glm-5.1") || id.contains("glm-5-1") { return true }
        return id.range(of: #"(^|[^0-9])glm-5([^0-9.]|$)"#, options: .regularExpression) != nil
    }

    private static func isDeepSeekV4(_ id: String) -> Bool {
        id.split(separator: "/").last == "deepseek-flash" || (id.contains("deepseek") && (id.contains("v4") || id.contains("-4-")))
    }

    private static func isQwen38Max(_ id: String) -> Bool {
        id.contains("qwen") && id.contains("max") && (id.contains("3.8") || id.contains("3-8"))
    }

    private static func isMiniMaxM3(_ id: String) -> Bool {
        (id.contains("minimax") || id.contains("mini-max"))
            && id.range(of: #"(^|[^0-9])m3([^0-9]|$)"#, options: .regularExpression) != nil
    }

    private static func isMiniMaxM2(_ id: String) -> Bool {
        (id.contains("minimax") || id.contains("mini-max"))
            && id.range(of: #"(^|[^0-9])m2([^0-9]|$)"#, options: .regularExpression) != nil
    }

    private static func isQwenPlusBinary(_ id: String) -> Bool {
        guard id.contains("qwen"), id.contains("plus") else { return false }
        return id.range(of: #"(^|[^0-9])3[._-]?[56]([^0-9]|$)"#, options: .regularExpression) != nil
    }

    private static func isQwenReasoningModel(_ id: String) -> Bool {
        guard id.contains("qwen"), !id.contains("coder"), !id.contains("qwen-mt") else { return false }
        if id.contains("qwen3") || id.contains("qwen-3") || id.contains("qwen4") || id.contains("qwen-4") { return true }
        return id.contains("qwen-plus") || id.contains("qwen-flash") || id.contains("qwen-turbo")
    }

    private static func geminiLevels(_ id: String) -> [DesktopReasoningLevel] {
        if id.contains("2.0-flash") || id.contains("2-0-flash") || id.contains("gemini-1.") || id.contains("gemini-1-") || id.hasSuffix("gemini-1") { return [] }
        guard id.contains("2.5") || id.contains("2-5") || id.contains("gemini-3") || id.contains("3.")
            || id.contains("3-") || id == "gemini-flash-latest" || id == "gemini-pro-latest" else {
            return generic
        }
        if id.contains("gemini-3-pro") && !id.contains("3.1") {
            return [.off, .auto, .low, .high]
        }
        return [.off, .auto, .low, .medium, .high]
    }

    private static func isGrok46(_ id: String) -> Bool {
        id.contains("grok-4.6") || id.contains("grok-4-6")
    }

    private static func isGrok47(_ id: String) -> Bool {
        id.contains("grok-4.7") || id.contains("grok-4-7")
    }

    private static func isGrok45(_ id: String) -> Bool {
        id.contains("grok-4.5") || id.contains("grok-4-5")
    }

    private static func isOpenAIGpt6(_ id: String) -> Bool {
        id.range(of: #"(^|[^a-z0-9])gpt-6($|[-.])"#, options: .regularExpression) != nil
    }

    private static func isOpenAIReasoningModel(_ id: String) -> Bool {
        if id.contains("gpt-5") || id.contains("codex") || id.contains("gpt-oss") {
            return true
        }
        return id.range(of: #"(?:^|[-/])o\d+(?:$|[-.])"#, options: .regularExpression) != nil
    }
}

enum DesktopModelRouting {
    static func isCustomRoutingGroup(modelID: String) -> Bool {
        modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("group/")
    }

    static func isAutoRoutingGroup(modelID: String) -> Bool {
        modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("auto/")
    }

    static func isRoutingGroup(modelID: String, metadataLabel: String? = nil) -> Bool {
        if isCustomRoutingGroup(modelID: modelID) || isAutoRoutingGroup(modelID: modelID) {
            return true
        }
        return metadataLabel?.localizedCaseInsensitiveContains("routing group") == true
    }
}

enum DesktopInputModality: String, Codable, CaseIterable, Identifiable, Sendable {
    case text, image, video, audio

    var id: String { rawValue }

    var title: String {
        switch self {
        case .text: "文本"
        case .image: "图片"
        case .video: "视频"
        case .audio: "音频"
        }
    }

    static func parse(_ raw: [String]?) -> [DesktopInputModality]? {
        guard let raw else { return nil }
        let parsed = raw.compactMap { DesktopInputModality(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        var ordered: [DesktopInputModality] = []
        for item in parsed where !ordered.contains(item) { ordered.append(item) }
        return ordered.isEmpty ? nil : ordered
    }
}

enum DesktopModelType: String, Codable, CaseIterable, Identifiable, Sendable {
    case chat, image, embedding
    var id: String { rawValue }
    var title: String {
        switch self {
        case .chat: "聊天"
        case .image: "生图"
        case .embedding: "嵌入"
        }
    }

    static func inferred(from modelID: String) -> Self {
        let id = DesktopThinkingPolicy.normalizedModelID(modelID)
        let leaf = id.components(separatedBy: "/").last ?? id
        if leaf.contains("embedding") || leaf.contains("rerank") || leaf.hasPrefix("bge-") {
            return .embedding
        }
        if IOSImageGenerationRequest.isQwenImage(leaf) || IOSImageGenerationRequest.isGeminiImage(leaf)
            || ["gpt-image", "chatgpt-image", "dall-e", "imagen", "flux", "seedream", "ideogram"]
                .contains(where: leaf.hasPrefix)
            || leaf.hasPrefix("doubao-seedream") {
            return .image
        }
        return .chat
    }
}

struct DesktopModelConfiguration: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var modelID: String
    var name = ""
    var enabled = true
    var isHidden: Bool? = false
    var hidden: Bool { isHidden ?? false }
    var contextWindowTokens: Int?
    var temperature: Double?
    var maxOutputTokens: Int?
    var reasoning: DesktopReasoningLevel = .off
    var customHeaders: [String: String] = [:]
    var customBody: String?
    var supportsVision: Bool?
    var inputModalities: [DesktopInputModality]? = nil
    var supportedReasoningLevels: [DesktopReasoningLevel]? = nil
    var supportsToolCall: Bool? = nil
    var modelType: DesktopModelType?
    var effectiveModelType: DesktopModelType { modelType ?? .inferred(from: modelID) }

    var displayName: String { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? modelID : name }
    fileprivate var effectiveDeclaredLevels: [DesktopReasoningLevel]? {
        guard let declared = supportedReasoningLevels, DesktopThinkingPolicy.isKimi32Flash(modelID) else {
            return supportedReasoningLevels
        }
        // Keep explicit opt-out/subsets, but discard stale five-level gateway metadata.
        guard !declared.isEmpty else { return [] }
        let compatible = DesktopThinkingPolicy.kimiFlashLevels.filter(declared.contains)
        return compatible.isEmpty ? nil : compatible
    }

    var isCustomRoutingGroup: Bool { DesktopModelRouting.isCustomRoutingGroup(modelID: modelID) }
    var isRoutingGroup: Bool { DesktopModelRouting.isRoutingGroup(modelID: modelID) }

    /// Effective 4-modality input capability set (compatible with legacy `supportsVision` configs).
    var effectiveInputModalities: Set<DesktopInputModality> {
        if let inputModalities, !inputModalities.isEmpty {
            return Set(inputModalities)
        }
        var set = Self.inferredDefaultModalities(for: modelID)
        if let supportsVision {
            if supportsVision { set.insert(.image) } else { set.remove(.image) }
        }
        return set
    }

    private static func mediaDefaults(for modelID: String) -> (window: Int?, inputs: Set<DesktopInputModality>)? {
        if IOSImageGenerationRequest.isQwenImage(modelID) || IOSImageGenerationRequest.isGeminiImage(modelID) { return (nil, [.text, .image]) }
        let id = DesktopThinkingPolicy.normalizedModelID(modelID)
        let leaf = id.split(separator: "/").last.map(String.init) ?? id
        if DesktopThinkingPolicy.isGlm54(leaf) || DesktopThinkingPolicy.isKimi32Flash(leaf) {
            return (1_048_576, [.text, .image, .video])
        }
        if DesktopThinkingPolicy.isMiniMaxM4(leaf) || DesktopThinkingPolicy.isStep5(leaf) {
            return (1_000_000, [.text, .image, .video])
        }
        if leaf.range(of: #"^(?:doubao-)?seed-2[.-]1(?:$|[-.:])"#, options: .regularExpression) != nil {
            return (nil, leaf.contains("turbo") ? [.text, .image] : [.text, .image, .audio, .video])
        }
        if leaf.range(of: #"^mimo-v2[.-]6(?:$|[-.:])"#, options: .regularExpression) != nil {
            return (nil, [.text, .image, .audio, .video])
        }
        if DesktopThinkingPolicy.isKimiK3(leaf) || leaf == "deepseek-flash"
            || leaf.range(of: #"^deepseek-v4[.-]1(?:$|[-.:])"#, options: .regularExpression) != nil
            || (!leaf.contains("omni") && leaf.range(of: #"^qwen-?4(?:$|[-.:])"#, options: .regularExpression) != nil) {
            return (nil, [.text, .image])
        }
        return nil
    }

    var effectiveContextWindowTokens: Int? { contextWindowTokens ?? Self.mediaDefaults(for: modelID)?.window }

    // Materialize only these defaults in the request copy. Existing models keep their registry fallback.
    mutating func applyMediaDefaults() {
        guard let defaults = Self.mediaDefaults(for: modelID) else { return }
        if contextWindowTokens == nil { contextWindowTokens = defaults.window }
        if inputModalities == nil {
            let inputs = effectiveInputModalities
            inputModalities = DesktopInputModality.allCases.filter(inputs.contains)
        }
    }

    var supportsImageInput: Bool { effectiveInputModalities.contains(.image) }
    var supportsVideoInput: Bool { effectiveInputModalities.contains(.video) }
    var supportsAudioInput: Bool { effectiveInputModalities.contains(.audio) }

    static func inferredDefaultModalities(for modelID: String) -> Set<DesktopInputModality> {
        if let defaults = mediaDefaults(for: modelID) { return defaults.inputs }
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("gemini") {
            return [.text, .image, .video, .audio]
        }
        if lower.contains("audio") || lower.contains("omni") {
            return [.text, .image, .audio]
        }
        if lower.contains("qwen-vl") || lower.contains("qwen2.5-vl") || lower.contains("qwen3-vl") {
            return [.text, .image, .video]
        }
        if lower.contains("claude") || lower.contains("gpt-4") || lower.contains("gpt-5") || lower.contains("gpt-6")
            || lower.contains("o1") || lower.contains("o3") || lower.contains("o4") || lower.contains("grok") {
            return [.text, .image]
        }
        return [.text]
    }

    func validated(for kind: DesktopProviderKind) throws -> DesktopModelConfiguration {
        var value = self
        value.modelID = value.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.modelID.isEmpty else { throw DesktopRuntimeError.message("请填写每个模型的 Model ID。") }
        if let contextWindowTokens, contextWindowTokens <= 0 || contextWindowTokens > Int(Int32.max) {
            throw DesktopRuntimeError.message("上下文窗口须为正整数。")
        }
        if let maxOutputTokens, maxOutputTokens <= 0 || maxOutputTokens > Int(Int32.max) {
            throw DesktopRuntimeError.message("最大输出须为正整数。")
        }
        if let temperature, !temperature.isFinite || temperature < 0 || temperature > (kind == .claude ? 1 : 2) {
            throw DesktopRuntimeError.message(kind == .claude ? "Claude 的 temperature 须为 0–1。" : "temperature 须为 0–2。")
        }
        let headerCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        for (name, text) in customHeaders {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(headerCharacters.contains),
                  text.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else {
                throw DesktopRuntimeError.message("请求头名称须为有效 HTTP 字段名，值不能包含换行或控制字符。")
            }
        }
        if let body = customBody?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
            guard let data = body.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
                throw DesktopRuntimeError.message("自定义请求体须为 JSON 对象。")
            }
            value.customBody = body
        } else { value.customBody = nil }
        return value
    }
}

extension DesktopModelConfiguration {
    private enum CodingKeys: String, CodingKey {
        case id, modelID, modelType, name, enabled, isHidden, contextWindowTokens, temperature, maxOutputTokens, reasoning
        case customHeaders, customBody, supportsVision, inputModalities, supportedReasoningLevels, supportsToolCall
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        modelID = try values.decode(String.self, forKey: .modelID)
        modelType = try values.decodeIfPresent(DesktopModelType.self, forKey: .modelType)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        isHidden = try values.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        contextWindowTokens = try values.decodeIfPresent(Int.self, forKey: .contextWindowTokens)
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature)
        maxOutputTokens = try values.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
        reasoning = try values.decodeIfPresent(DesktopReasoningLevel.self, forKey: .reasoning) ?? .off
        customHeaders = try values.decodeIfPresent([String: String].self, forKey: .customHeaders) ?? [:]
        customBody = try values.decodeIfPresent(String.self, forKey: .customBody)
        supportsVision = try values.decodeIfPresent(Bool.self, forKey: .supportsVision)
        inputModalities = try values.decodeIfPresent([DesktopInputModality].self, forKey: .inputModalities)
        supportsToolCall = try values.decodeIfPresent(Bool.self, forKey: .supportsToolCall)
        supportedReasoningLevels = try values.decodeIfPresent([DesktopReasoningLevel].self, forKey: .supportedReasoningLevels)
    }
}

struct DesktopModelSelection: Identifiable, Equatable, Sendable {
    let id: UUID
    let providerID: UUID
    let providerName: String
    let modelName: String
    let modelID: String
    var isRoutingGroup: Bool = false
}

enum DesktopAuxiliaryModelTask: String, CaseIterable, Identifiable, Sendable {
    case voice, recap, suggestions, compaction, vision, automation, approvalReview, title, imageGeneration
    var id: String { rawValue }
    var title: String {
        switch self {
        case .voice: "语音对话模型"
        case .recap: "会话回顾"
        case .suggestions: "下一步建议"
        case .compaction: "上下文压缩"
        case .vision: "图片理解回退"
        case .automation: "自动化模型"
        case .approvalReview: "审批模型"
        case .title: "生成会话标题"
        case .imageGeneration: "图片生成"
        }
    }
}
