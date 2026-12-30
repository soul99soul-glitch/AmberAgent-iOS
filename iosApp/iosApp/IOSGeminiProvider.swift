import Foundation
@preconcurrency import Shared

/// Native Swift Gemini provider for iOS.
///
/// Two auth routes, both speaking Google's GenerateContent SSE protocol:
///  - **API Key**: `x-goog-api-key` against `{baseUrl}/models/{model}:streamGenerateContent?alt=sse`
///    (Generative Language API).
///  - **Antigravity OAuth**: Bearer against
///    `cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse`, with the
///    Antigravity agent wrapper (`userAgent` / `requestType` / `requestId` / `request`).
///    Token resolution + onboarding lives in `IOSAntigravityOAuthClient`.
///
/// Vertex AI + service-account mode is NOT implemented on iOS (JWT signing out of
/// scope); such providers are kept out of `supportsChat` and fail honestly.
enum IOSGeminiConstants {
    static let apiKeyDefaultBaseUrl = "https://generativelanguage.googleapis.com/v1beta"
    static let cloudcodePaBaseUrl = IOSAntigravityOAuthConstants.cloudcodePaBaseUrl

    /// Offline seed when `fetchAvailableModels` is unreachable. Live refresh
    /// uses `/v1internal:fetchAvailableModels` so newer IDs (3.7 flash, …)
    /// show up without another app release.
    static let fallbackModels: [(modelId: String, displayName: String)] = [
        (modelId: "gemini-3.7-flash", displayName: "Gemini 3.7 Flash"),
        (modelId: "gemini-3.5-flash", displayName: "Gemini 3.5 Flash"),
        (modelId: "gemini-3.1-pro", displayName: "Gemini 3.1 Pro"),
        (modelId: "gemini-3-pro", displayName: "Gemini 3 Pro"),
        (modelId: "gemini-3-flash", displayName: "Gemini 3 Flash"),
    ]
}

enum IOSGeminiError: LocalizedError, Equatable {
    case notSignedIn
    case missingAPIKey
    case unsupportedAuthMode(String)
    case unsupportedModel(String)
    case httpStatus(Int, String = "")
    case stream(String)
    case mediaEncodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "尚未登录 Antigravity，请先在 Gemini 服务商设置里用 Google 账号登录。"
        case .missingAPIKey:
            return "Gemini 服务商还没有 API Key，请先填写。"
        case .unsupportedAuthMode(let mode):
            return "当前 Gemini 认证方式（\(mode)）在 iOS 上尚未支持，请切换为 API Key 或 Antigravity 登录。"
        case .unsupportedModel(let modelId):
            return "\(modelId) 不是可用的 Gemini 模型，请检查模型 ID。"
        case .httpStatus(let status, let detail):
            if status == 401 || status == 403 {
                let suffix = detail.isEmpty ? "" : "（\(detail)）"
                return "Gemini 凭据未被服务器接受。API Key 模式请检查 Key；Antigravity 模式请重新登录。\(suffix)"
            }
            if status == 429 {
                return detail.isEmpty
                    ? "Gemini 请求过于频繁或额度已达上限，请稍后再试。"
                    : "Gemini 请求过于频繁或额度已达上限：\(detail)"
            }
            if (500...599).contains(status) {
                return detail.isEmpty
                    ? "Gemini 服务暂时不可用，请稍后重试。"
                    : "Gemini 服务暂时不可用：\(detail)"
            }
            return detail.isEmpty
                ? "Gemini 请求未能完成，请检查网络或模型配置后重试。"
                : "Gemini 请求未能完成：\(detail)"
        case .stream(let message):
            return message
        case .mediaEncodingFailed(let message):
            return message
        }
    }
}

/// Antigravity's catalog encodes thinking / channel as model-id suffixes
/// (`-high`, `-tiered`, `-preview`). The picker shows one clean base name;
/// the send path puts a real catalog id back.
enum IOSAntigravityModelId {
    /// Longer tokens first so `extra-low` wins over `low`.
    static let variantSuffixes = [
        "extra-low", "low", "medium", "high", "xhigh",
        "tiered", "preview", "latest",
    ]

    static func split(_ modelId: String) -> (base: String, variant: String?) {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = id.lowercased()
        for suffix in variantSuffixes {
            let token = "-" + suffix
            if lower.hasSuffix(token) {
                return (String(id.dropLast(token.count)), suffix)
            }
        }
        return (id, nil)
    }

    /// `gemini-3.7-flash` → `Gemini 3.7 Flash`. Never keep High / Tiered in the title.
    static func displayName(forBase base: String) -> String {
        let parts = base.split(separator: "-").map(String.init)
        let rest = parts.dropFirst().filter { $0.lowercased() != "gemini" }
        let titled = rest.map { token -> String in
            if token.contains(where: \.isNumber) { return token }
            return token.localizedCapitalized
        }
        let name = titled.joined(separator: " ")
        return name.isEmpty ? "Gemini" : "Gemini \(name)"
    }

    static func wantedVariant(for level: ReasoningLevel) -> String? {
        switch level {
        case .off:
            return nil
        case .low:
            return "low"
        case .medium:
            return "medium"
        case .auto_:
            return "tiered"
        case .high, .xhigh, .max:
            return "high"
        default:
            return "high"
        }
    }

    static func preference(for wanted: String?) -> [String] {
        switch wanted {
        case nil:
            return ["", "low", "extra-low", "tiered", "medium", "high", "preview"]
        case "tiered":
            return ["tiered", "", "high", "medium", "low", "extra-low", "preview"]
        case "xhigh":
            return ["xhigh", "high", "tiered", "medium", "low", "", "preview"]
        case "high":
            return ["high", "tiered", "medium", "low", "extra-low", "", "preview"]
        case "medium":
            return ["medium", "high", "tiered", "low", "extra-low", "", "preview"]
        case "low":
            return ["low", "extra-low", "medium", "tiered", "high", "", "preview"]
        default:
            return [wanted ?? "", "tiered", "", "high", "medium", "low", "preview"]
        }
    }

    static func wireModelId(
        _ modelId: String,
        reasoning: ReasoningLevel,
        variants: [String: Set<String>]
    ) -> String {
        let (base, _) = split(modelId)
        let available = variants[base] ?? []
        let wanted = base.lowercased().hasPrefix("gemini-4-")
            ? ReasoningWireKt.geminiThinkingConfig(modelId: base, level: reasoning).thinkingLevel
            : wantedVariant(for: reasoning)
        return pick(base: base, wanted: wanted, available: available)
    }

    static func pick(base: String, wanted: String?, available: Set<String>) -> String {
        func resolve(_ variant: String?) -> String {
            guard let variant, !variant.isEmpty else { return base }
            return "\(base)-\(variant)"
        }
        if available.isEmpty {
            // Never invent `-medium` / `-tiered` without a live catalog.
            // cloudcode-pa 404s GA names *and* guessed suffixes.
            return base
        }
        if let match = preference(for: wanted).first(where: { available.contains($0) }) {
            return resolve(match.isEmpty ? nil : match)
        }
        return available.contains("xhigh") ? resolve("xhigh") : resolve(wanted)
    }
}

enum IOSAntigravityModelVariants {
    private static let defaultsKey = "amber.antigravity.modelVariants"

    nonisolated(unsafe) static var effortsByBase: [String: Set<String>] = load()

    static func replace(_ grouped: [String: Set<String>]) {
        effortsByBase = grouped
        let encoded = Dictionary(uniqueKeysWithValues: grouped.map { key, value in
            (key, Array(value))
        })
        UserDefaults.standard.set(encoded, forKey: defaultsKey)
    }

    static func load() -> [String: Set<String>] {
        guard let raw = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String]] else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: raw.map { key, value in
            (key, Set(value))
        })
    }
}

enum IOSGeminiProviderResolver {
    static func providerKey(_ google: ProviderSetting.Google) -> String {
        google.id.description()
    }

    static func isGeminiProvider(_ provider: ProviderSetting) -> Bool {
        provider is ProviderSetting.Google
    }

    static func isAntigravityOAuth(_ google: ProviderSetting.Google) -> Bool {
        google.authMode == GoogleAuthMode.antigravityOauth
    }

    static func isSignedIn(_ provider: ProviderSetting) -> Bool {
        guard let google = provider as? ProviderSetting.Google, isAntigravityOAuth(google) else { return false }
        return IOSAntigravityAuthStore.load(providerId: providerKey(google)) != nil
    }

    /// Whether the iOS chat chain can run this Gemini provider.
    /// API_KEY (non-Vertex) and ANTIGRAVITY_OAUTH qualify; Vertex/service-account
    /// and the Android-only Code Assist OAuth mode do not.
    static func supportsChat(_ provider: ProviderSetting) -> Bool {
        guard let google = provider as? ProviderSetting.Google else { return false }
        if isAntigravityOAuth(google) { return true }
        return google.authMode == GoogleAuthMode.apiKey && !google.vertexAI
    }
}

// MARK: - Payload building

enum IOSGeminiPayloadBuilder {
    /// Maps AmberAgent messages to Gemini `contents` (flat turn list).
    /// Mirrors Android `GoogleProvider.buildContents`:
    ///  - SYSTEM messages → systemInstruction (separate field).
    ///  - USER / TOOL messages → role "user" turns.
    ///  - ASSISTANT messages → role "model" turns; executed tool parts follow
    ///    their function-call group as an extra "user" turn with functionResponse
    ///    parts (Gemini requires the response in a user turn).
    static func systemInstruction(from messages: [UIMessage]) -> [String: Any]? {
        let text = messages
            .filter { $0.role == MessageRole.system }
            .flatMap { $0.parts }
            .compactMap { ($0 as? UIMessagePart.Text)?.text }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return ["parts": [["text": text]]]
    }

    static let maxInlineMediaBytes = 15 * 1024 * 1024

    static func makeContents(_ messages: [UIMessage]) -> [[String: Any]] {
        (try? makeContentsThrowing(messages)) ?? []
    }

    static func makeContentsThrowing(_ messages: [UIMessage]) throws -> [[String: Any]] {
        var contents: [[String: Any]] = []
        for message in messages where message.role != MessageRole.system {
            if message.role == MessageRole.assistant {
                try appendModelMessage(message, to: &contents)
            } else {
                // USER and TOOL roles both map to Gemini "user" turns.
                var parts: [[String: Any]] = []
                for part in message.parts {
                    if let json = try partToJSONThrowing(part) {
                        parts.append(json)
                    }
                }
                guard !parts.isEmpty else { continue }
                contents.append(["role": "user", "parts": parts])
            }
        }
        return contents
    }

    private static func appendModelMessage(_ message: UIMessage, to contents: inout [[String: Any]]) throws {
        var modelParts: [[String: Any]] = []
        var responseParts: [[String: Any]] = []
        func flushGroup() {
            if !modelParts.isEmpty {
                contents.append(["role": "model", "parts": modelParts])
                modelParts = []
            }
            if !responseParts.isEmpty {
                contents.append(["role": "user", "parts": responseParts])
                responseParts = []
            }
        }
        for part in message.parts {
            if let tool = part as? UIMessagePart.Tool {
                // A contiguous call group belongs to one model turn. Preserve its
                // order and signature positions before sending all tool results.
                if tool.isExecuted {
                    modelParts.append(functionCallPart(tool))
                    responseParts.append(functionResponsePart(tool))
                    responseParts.append(contentsOf: tool.output.compactMap(inlineImagePart))
                }
                continue
            }
            if let json = try partToJSONThrowing(part) {
                if !responseParts.isEmpty { flushGroup() }
                modelParts.append(json)
            }
        }
        flushGroup()
    }

    private static func functionCallPart(_ tool: UIMessagePart.Tool) -> [String: Any] {
        let args = parseJSON(tool.input)
        var call: [String: Any] = ["name": tool.toolName, "args": args]
        if let id = tool.geminiWireCallId() { call["id"] = id }
        var part: [String: Any] = ["functionCall": call]
        if let signature = tool.thoughtSignature() {
            part["thoughtSignature"] = signature
        }
        return part
    }

    private static func functionResponsePart(_ tool: UIMessagePart.Tool) -> [String: Any] {
        let result = tool.output
            .compactMap { ($0 as? UIMessagePart.Text)?.text }
            .joined(separator: "\n")
        var response: [String: Any] = ["name": tool.toolName, "response": ["result": result]]
        if let id = tool.geminiWireCallId() { response["id"] = id }
        return ["functionResponse": response]
    }

    private static func partToJSONThrowing(_ part: UIMessagePart) throws -> [String: Any]? {
        if let text = part as? UIMessagePart.Text {
            return ["text": text.text]
        }
        if let image = part as? UIMessagePart.Image {
            return inlineImagePart(image)
        }
        if let video = part as? UIMessagePart.Video {
            if video.url == "amber-missing-blob://video" {
                return ["text": video.historicalPlaceholderText(earlier: false)]
            }
            return try inlineMediaPart(
                url: video.url,
                fallbackMime: video.mime.isEmpty ? "video/mp4" : video.mime,
                expectedPrefix: "video/",
                displayName: video.displayFileName()
            )
        }
        if let audio = part as? UIMessagePart.Audio {
            if audio.url == "amber-missing-blob://audio" {
                return ["text": audio.historicalPlaceholderText(earlier: false)]
            }
            return try inlineMediaPart(
                url: audio.url,
                fallbackMime: audio.mime.isEmpty ? "audio/mpeg" : audio.mime,
                expectedPrefix: "audio/",
                displayName: audio.displayFileName()
            )
        }
        return nil
    }

    private static func inlineMediaPart(
        url: String,
        fallbackMime: String,
        expectedPrefix: String,
        displayName: String
    ) throws -> [String: Any] {
        let prefix = "data:"
        if url.hasPrefix(prefix),
           let separator = url.range(of: ";base64,"),
           separator.lowerBound > url.startIndex {
            let headerMime = String(url[url.index(url.startIndex, offsetBy: prefix.count)..<separator.lowerBound])
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mimeType = headerMime.lowercased().hasPrefix(expectedPrefix) ? headerMime : fallbackMime
            let data = String(url[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard mimeType.lowercased().hasPrefix(expectedPrefix), !data.isEmpty else {
                throw IOSGeminiError.mediaEncodingFailed("无法编码媒体附件「\(displayName)」：数据为空或格式不受支持。")
            }
            let approxBytes = (data.utf8.count * 3) / 4
            guard approxBytes <= maxInlineMediaBytes else {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」超过 15 MB 上限，无法发送。")
            }
            return ["inlineData": ["mimeType": mimeType, "data": data]]
        }

        if let fileURL = URL(string: url), fileURL.isFileURL {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」的本地文件不存在或已被移除。")
            }
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
            if let fileSize = values?.fileSize, fileSize > maxInlineMediaBytes {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」超过 15 MB 上限，无法发送。")
            }
            let rawData: Data
            do {
                rawData = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            } catch {
                throw IOSGeminiError.mediaEncodingFailed("读取媒体附件「\(displayName)」失败：\(error.localizedDescription)")
            }
            guard !rawData.isEmpty else {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」内容为空。")
            }
            guard rawData.count <= maxInlineMediaBytes else {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」超过 15 MB 上限，无法发送。")
            }
            let cleanMime = fallbackMime.split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackMime
            guard cleanMime.lowercased().hasPrefix(expectedPrefix) else {
                throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」的 MIME 类型（\(cleanMime)）不受支持。")
            }
            return ["inlineData": ["mimeType": cleanMime, "data": rawData.base64EncodedString()]]
        }

        throw IOSGeminiError.mediaEncodingFailed("媒体附件「\(displayName)」缺少可用的本地文件或内联数据。")
    }

    private static func inlineImagePart(_ part: UIMessagePart) -> [String: Any]? {
        guard let image = part as? UIMessagePart.Image else { return nil }
        return inlineImagePart(image)
    }

    private static func inlineImagePart(_ image: UIMessagePart.Image) -> [String: Any]? {
        let prefix = "data:"
        guard image.url.hasPrefix(prefix),
              let separator = image.url.range(of: ";base64,"),
              separator.lowerBound > image.url.startIndex else {
            return nil
        }
        let mimeType = String(image.url[image.url.index(image.url.startIndex, offsetBy: prefix.count)..<separator.lowerBound])
        let data = String(image.url[separator.upperBound...])
        guard mimeType.hasPrefix("image/"), !data.isEmpty else { return nil }
        return ["inlineData": ["mimeType": mimeType, "data": data]]
    }

    static func functionDeclarations(tools: [Tool]) -> [[String: Any]] {
        let raw = GeminiWireToolMapper.shared.functionDeclarationsJson(tools: tools)
        guard let data = raw.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        // The generic Gemini mapper normalizes properties to a smaller vocabulary.
        // Plugin declarations already carry the validated JSON Schema.
        var declarations = array
        for (index, tool) in tools.enumerated() where tool.name.hasPrefix("plugin__") || tool.name == "generate_image" {
            guard declarations.indices.contains(index), declarations[index]["name"] as? String == tool.name,
                  let text = tool.parametersJsonSchema(),
                  let schema = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let properties = schema["properties"] as? [String: Any], !properties.isEmpty else { continue }
            declarations[index].removeValue(forKey: "parameters")
            declarations[index]["parametersJsonSchema"] = schema
        }
        return declarations
    }

    /// Gemini's implicit default is often 8192. Thinking models spend that
    /// budget on thoughts and finish with empty visible text — novel then
    /// reports `empty_completion`. Keep the larger default for thinking models and legacy 2.5 aliases.
    static let thinkingModelOutputTokenFloor = 65_536
    static let legacyOutputTokenFloor = 8_192

    static func defaultMaxOutputTokens(for modelId: String) -> Int {
        if isThinkingModel(modelId) || modelId.contains("2.5") {
            return thinkingModelOutputTokenFloor
        }
        return legacyOutputTokenFloor
    }

    static func isThinkingModel(_ modelId: String) -> Bool {
        let id = modelId.lowercased()
        if id.contains("gemini-4-") || id.hasSuffix("gemini-4") { return !id.contains("image") }
        return id.contains("gemini-3") || (id.contains("gemini") && id.contains("2.5"))
    }

    static func catalogAbilities(for modelId: String) -> [ModelAbility] {
        var abilities = [ModelAbility.tool]
        if isThinkingModel(modelId) {
            abilities.append(ModelAbility.reasoning)
        }
        return abilities
    }

    static func generationConfig(
        params: TextGenerationParams,
        includeThinkingConfig: Bool = true
    ) -> [String: Any] {
        var config: [String: Any] = [:]
        if let temperature = params.temperature { config["temperature"] = temperature.floatValue }
        if let topP = params.topP { config["topP"] = topP.floatValue }
        if let maxTokens = params.maxTokens, maxTokens.intValue > 0 {
            config["maxOutputTokens"] = Int(maxTokens.intValue)
        } else {
            config["maxOutputTokens"] = defaultMaxOutputTokens(for: params.model.modelId)
        }
        let hasReasoning = params.model.abilities.contains(.reasoning)
        if hasReasoning || (!params.model.abilitiesExplicit && isThinkingModel(params.model.modelId)) {
            if includeThinkingConfig {
                let thinking = ReasoningWireKt.geminiThinkingConfig(
                    modelId: params.model.modelId,
                    level: params.reasoningLevel
                )
                var thinkingConfig: [String: Any] = ["includeThoughts": thinking.includeThoughts]
                if let level = thinking.thinkingLevel {
                    thinkingConfig["thinkingLevel"] = level
                }
                if let budget = thinking.thinkingBudget {
                    thinkingConfig["thinkingBudget"] = budget.intValue
                }
                config["thinkingConfig"] = thinkingConfig
            } else {
                // Antigravity encodes the thinking *level* in the model suffix.
                // includeThoughts still has to be on or 3.7 keeps thoughts internal.
                config["thinkingConfig"] = ["includeThoughts": true]
            }
        }
        return config
    }

    static func makeBody(
        messages: [UIMessage],
        params: TextGenerationParams,
        includeThinkingConfig: Bool = true
    ) -> [String: Any] {
        (try? makeBodyThrowing(messages: messages, params: params, includeThinkingConfig: includeThinkingConfig)) ?? [:]
    }

    static func makeBodyThrowing(
        messages: [UIMessage],
        params: TextGenerationParams,
        includeThinkingConfig: Bool = true
    ) throws -> [String: Any] {
        var body: [String: Any] = [:]
        if let system = systemInstruction(from: messages) {
            body["systemInstruction"] = system
        }
        let generation = generationConfig(params: params, includeThinkingConfig: includeThinkingConfig)
        if !generation.isEmpty {
            body["generationConfig"] = generation
        }
        body["contents"] = try makeContentsThrowing(messages)
        if !params.tools.isEmpty {
            let declarations = functionDeclarations(tools: params.tools)
            if !declarations.isEmpty {
                body["tools"] = [["functionDeclarations": declarations]]
            }
        }
        for custom in params.customBody {
            let data = Data(MessageKt.customBodyValueJson(body: custom).utf8)
            if let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                body[custom.key] = value
            }
        }
        return body
    }

    /// Antigravity cloudcode-pa wrapper. The Gemini CLI `{user_prompt_id, request}`
    /// shape is accepted by OAuth/onboard but chat is 429 RESOURCE_EXHAUSTED unless
    /// the body looks like official Antigravity agent traffic
    /// (`userAgent` + `requestType` + `requestId` + `request.sessionId`).
    static func makeCloudCodeAssistWrapper(
        modelId: String,
        projectId: String,
        inner: [String: Any]
    ) -> [String: Any] {
        var request = inner
        if request["sessionId"] == nil {
            request["sessionId"] = antigravitySessionID()
        }
        return [
            "model": modelId,
            "project": projectId,
            "userAgent": "antigravity",
            "requestType": "agent",
            "requestId": "agent-\(UUID().uuidString)",
            "request": request,
        ]
    }

    static func antigravitySessionID() -> String {
        "-\(UInt64.random(in: 1_000_000_000_000_000...8_999_999_999_999_999_999))"
    }

    private static func parseJSON(_ raw: String) -> Any {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return [String: Any]()
        }
        return object
    }
}

// MARK: - SSE parsing

struct IOSGeminiStreamFrame: Equatable, @unchecked Sendable {
    enum Kind: Equatable {
        case text(String)
        case reasoning(String)
        case provisionalFunctionCall(index: Int, id: String?, name: String, signature: String?)
        case completeFunctionCall(index: Int, id: String?, name: String, args: String, signature: String?)
        case functionCallID(index: Int, id: String, name: String?)
        case functionCallName(index: Int, name: String)
        case functionCallArgs(index: Int, delta: String)
        case functionCallSignature(index: Int, signature: String)
        case usage(TokenUsage)
        case finish(String?)
        case error(String)
    }

    let kind: Kind
}

enum IOSGeminiStreamParser {
    /// Parses one SSE `data:` line into frames. cloudcode-pa wraps every chunk
    /// as `{"response": {...standard GenerateContentResponse...}}`; the public
    /// generative-language API emits the standard payload at the top level.
    static func parse(_ rawLine: String) -> [IOSGeminiStreamFrame] {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return [] }
        let dataLine = line.hasPrefix("data:")
            ? String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            : line
        if dataLine == "[DONE]" {
            return [IOSGeminiStreamFrame(kind: .finish(nil))]
        }
        guard let data = dataLine.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let object = (root["response"] as? [String: Any]) ?? root

        if let error = object["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? "Gemini stream error"
            return [IOSGeminiStreamFrame(kind: .error(message))]
        }
        if let blockReason = (object["promptFeedback"] as? [String: Any])?["blockReason"] as? String,
           !blockReason.isEmpty {
            return [IOSGeminiStreamFrame(kind: .error("请求被拒：\(blockReason)"))]
        }
        var frames: [IOSGeminiStreamFrame] = []
        let metadata = (object["usageMetadata"] ?? root["usageMetadata"]) as? [String: Any]
        if let usage = tokenUsage(metadata) {
            frames.append(IOSGeminiStreamFrame(kind: .usage(usage)))
        }
        guard let candidates = object["candidates"] as? [[String: Any]],
              let first = candidates.first else {
            return frames
        }
        let finishReason = (first["finishReason"] as? String).nonBlank
        let content = first["content"] as? [String: Any]
        let parts = content?["parts"] as? [[String: Any]] ?? []
        for (index, part) in parts.enumerated() {
            if let thoughtContent = Self.standaloneThoughtContent(in: part) {
                frames.append(IOSGeminiStreamFrame(kind: .reasoning(thoughtContent)))
                continue
            }
            if let text = part["text"] as? String {
                if Self.isThoughtPart(part) {
                    frames.append(IOSGeminiStreamFrame(kind: .reasoning(text)))
                } else {
                    frames.append(IOSGeminiStreamFrame(kind: .text(text)))
                }
                continue
            }
            if let call = part["functionCall"] as? [String: Any] {
                let name = (call["name"] as? String).nonBlank
                let id = (call["id"] as? String).nonBlank
                let signature = (part["thoughtSignature"] as? String).nonBlank
                if let name, call["args"] == nil {
                    frames.append(IOSGeminiStreamFrame(kind: .provisionalFunctionCall(
                        index: index, id: id, name: name, signature: signature
                    )))
                    continue
                }
                // generateContent returns each complete call in one chunk.
                // Some compatible endpoints also send partial JSON strings.
                if let name, let args = call["args"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: args),
                   let json = String(data: data, encoding: .utf8) {
                    frames.append(IOSGeminiStreamFrame(kind: .completeFunctionCall(
                        index: index, id: id, name: name, args: json, signature: signature
                    )))
                    continue
                }
                if let id {
                    frames.append(IOSGeminiStreamFrame(kind: .functionCallID(index: index, id: id, name: name)))
                }
                let argsJSON: String
                if let dict = call["args"] as? [String: Any] {
                    argsJSON = dict.isEmpty
                        ? ""
                        : (try? JSONSerialization.data(withJSONObject: dict)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                } else if let fragment = call["args"] as? String {
                    argsJSON = fragment
                } else {
                    argsJSON = ""
                }
                if let name {
                    frames.append(IOSGeminiStreamFrame(kind: .functionCallName(index: index, name: name)))
                }
                if !argsJSON.isEmpty {
                    frames.append(IOSGeminiStreamFrame(kind: .functionCallArgs(index: index, delta: argsJSON)))
                }
                if let signature {
                    frames.append(IOSGeminiStreamFrame(kind: .functionCallSignature(index: index, signature: signature)))
                }
            }
        }
        // The final chunk usually carries the last text together with
        // finishReason — emit the content first so no delta is lost.
        if let finishReason {
            frames.append(IOSGeminiStreamFrame(kind: .finish(finishReason)))
        }
        return frames
    }

    private static func tokenUsage(_ metadata: [String: Any]?) -> TokenUsage? {
        guard let metadata else { return nil }
        func count(_ key: String) -> Int? {
            guard let number = metadata[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = number as? Int32, value >= 0 else { return nil }
            return Int(value)
        }
        let prompt = count("promptTokenCount")
        let cached = count("cachedContentTokenCount")
        let candidates = count("candidatesTokenCount")
        let thoughts = count("thoughtsTokenCount")
        let toolPrompt = count("toolUsePromptTokenCount")
        let total = count("totalTokenCount")
        guard prompt != nil || cached != nil || candidates != nil || thoughts != nil ||
              toolPrompt != nil || total != nil else { return nil }

        // Gemini counts tool prompts as input and thoughts as output. Cache reads are already in prompt.
        let input = (prompt ?? 0) + (toolPrompt ?? 0)
        let output = (candidates ?? 0) + (thoughts ?? 0)
        return TokenUsage(
            promptTokens: Int32(clamping: input),
            completionTokens: Int32(clamping: output),
            cachedTokens: Int32(cached ?? 0),
            totalTokens: Int32(clamping: total ?? (input + output)),
            generationDurationMs: 0
        )
    }

    private static func isThoughtPart(_ part: [String: Any]) -> Bool {
        if let flag = part["thought"] as? Bool { return flag }
        if let number = part["thought"] as? NSNumber { return number.boolValue }
        if let raw = part["thought"] as? String {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true": return true
            case "false": return false
            default: return false
            }
        }
        return false
    }

    private static func standaloneThoughtContent(in part: [String: Any]) -> String? {
        guard part["text"] == nil,
              let raw = part["thought"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.lowercased() != "true",
              trimmed.lowercased() != "false" else { return nil }
        return trimmed
    }
}

// MARK: - Native client

/// The payload builder has already materialized this Foundation JSON graph on
/// MainActor (it is the boundary that reads KMP messages/params). Encoding the
/// immutable graph is independent of those KMP values, so it can yield to the
/// generic executor without moving any KMP object across actors.
private struct UncheckedGeminiJSONBox: @unchecked Sendable {
    let value: [String: Any]
}

/// Executes Gemini chat calls. Pure URLSession (no WebView), so it also runs on
/// the background executor. MainActor-isolated like `IOSGrokWebClient` so the
/// chat coordinator can hand it non-Sendable message arrays.
@MainActor
final class IOSGeminiClient {
    let provider: ProviderSetting.Google
    private let session: URLSession

    private struct PendingCall {
        var wireID: String? = nil
        var name: String = ""
        var args: String = ""
        var thoughtSignature: String? = nil
    }

    private static let failedFinishReasons: Set<String> = [
        "SAFETY", "RECITATION", "LANGUAGE", "BLOCKLIST",
        "PROHIBITED_CONTENT", "SPII", "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS",
        "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT", "IMAGE_RECITATION", "IMAGE_OTHER", "NO_IMAGE",
        "MISSING_THOUGHT_SIGNATURE", "MALFORMED_RESPONSE", "ESCALATION", "PUP_LIMITED_DISABLED",
    ]

    init(provider: ProviderSetting.Google, session: URLSession = .shared) {
        self.provider = provider
        self.session = session
    }

    // MARK: streaming

    func streamText(
        messages: [UIMessage],
        params: TextGenerationParams,
        onChunk: @escaping (MessageChunk) -> Void
    ) async throws {
        let result = try await readStream(messages: messages, params: params, onChunk: onChunk)
        if let usage = result.usage {
            // The assistant owns the reported total even if the response has no content or token breakdown.
            onChunk(Self.assistantDeltaChunk(parts: [], model: params.model, usage: usage))
        }
    }

    private func readStream(
        messages: [UIMessage],
        params: TextGenerationParams,
        onChunk: @escaping (MessageChunk) -> Void
    ) async throws -> (finishReason: String?, usage: TokenUsage?) {
        let (request, wireModelId) = try await makeStreamRequest(messages: messages, params: params)
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var detail = await Self.readHTTPErrorDetail(from: bytes)
            if !wireModelId.isEmpty {
                let suffix = "wire model: \(wireModelId)"
                detail = detail.isEmpty ? suffix : "\(detail) (\(suffix))"
            }
            throw IOSGeminiError.httpStatus(status, detail)
        }

        var pendingCalls: [PendingCall] = []
        var callIDs: [String: Int] = [:]
        var fragmentSlots: [Int: Int] = [:]
        var latestUsage: TokenUsage?
        var finishReason: String?

        try await Self.readFrames(bytes) { frames in
            var frameSlots: [Int: Int] = [:]
            @MainActor func slot(for index: Int) -> Int {
                if let slot = frameSlots[index] { return slot }
                if let slot = fragmentSlots[index] {
                    frameSlots[index] = slot
                    return slot
                }
                let slot = pendingCalls.count
                pendingCalls.append(PendingCall())
                fragmentSlots[index] = slot
                frameSlots[index] = slot
                return slot
            }
            for frame in frames {
                switch frame.kind {
                case .text(let text):
                    if !text.isEmpty {
                        onChunk(Self.assistantDeltaChunk(parts: [UIMessagePart.Text(text: text, metadata: nil)], model: params.model))
                    }
                case .reasoning(let text):
                    if !text.isEmpty { onChunk(Self.reasoningDeltaChunk(text: text, model: params.model)) }
                case .provisionalFunctionCall(let index, let id, let name, let signature):
                    let target: Int
                    if let id, let existing = callIDs[id] {
                        target = existing
                    } else if let existing = fragmentSlots[index],
                              (id == nil || pendingCalls[existing].wireID == nil),
                              pendingCalls[existing].name == name,
                              !pendingCalls[existing].args.isEmpty,
                              !Self.isCompleteJSONObject(pendingCalls[existing].args) {
                        // A name restatement during partial JSON belongs to that
                        // call. An args-omitted call otherwise starts a new slot.
                        target = existing
                    } else {
                        target = pendingCalls.count
                        pendingCalls.append(PendingCall())
                    }
                    pendingCalls[target].wireID = id ?? pendingCalls[target].wireID
                    pendingCalls[target].name = name
                    pendingCalls[target].thoughtSignature = signature ?? pendingCalls[target].thoughtSignature
                    if let id { callIDs[id] = target }
                    fragmentSlots[index] = target
                    frameSlots[index] = target
                case .completeFunctionCall(let index, let id, let name, let args, let signature):
                    let target: Int
                    if let id, let existing = callIDs[id] {
                        target = existing
                    } else if let existing = fragmentSlots[index],
                              (id == nil || pendingCalls[existing].wireID == nil),
                              (pendingCalls[existing].name.isEmpty || pendingCalls[existing].name == name),
                              !Self.isCompleteJSONObject(pendingCalls[existing].args) {
                        // A complete object can close an earlier JSON fragment.
                        target = existing
                    } else {
                        target = pendingCalls.count
                        pendingCalls.append(PendingCall())
                    }
                    pendingCalls[target] = PendingCall(
                        wireID: id ?? pendingCalls[target].wireID, name: name, args: args,
                        thoughtSignature: signature ?? pendingCalls[target].thoughtSignature
                    )
                    if let id { callIDs[id] = target }
                    frameSlots[index] = target
                    fragmentSlots.removeValue(forKey: index)
                case .functionCallID(let index, let id, let name):
                    let target: Int
                    if let existing = callIDs[id] {
                        target = existing
                    } else if let existing = fragmentSlots[index],
                              pendingCalls[existing].wireID == nil,
                              (name == nil || pendingCalls[existing].name.isEmpty || pendingCalls[existing].name == name),
                              !Self.isCompleteJSONObject(pendingCalls[existing].args) {
                        target = existing
                    } else {
                        target = pendingCalls.count
                        pendingCalls.append(PendingCall())
                    }
                    pendingCalls[target].wireID = id
                    callIDs[id] = target
                    fragmentSlots[index] = target
                    frameSlots[index] = target
                case .functionCallName(let index, let name):
                    var target = slot(for: index)
                    if !pendingCalls[target].name.isEmpty, pendingCalls[target].name != name {
                        target = pendingCalls.count
                        pendingCalls.append(PendingCall())
                        fragmentSlots[index] = target
                        frameSlots[index] = target
                    }
                    pendingCalls[target].name = name
                case .functionCallArgs(let index, let delta):
                    let target = slot(for: index)
                    pendingCalls[target].args = Self.isCompleteJSONObject(delta)
                        ? delta : pendingCalls[target].args + delta
                case .functionCallSignature(let index, let signature):
                    pendingCalls[slot(for: index)].thoughtSignature = signature
                case .usage(let usage):
                    latestUsage = usage
                case .finish(let reason):
                    if let reason, Self.failedFinishReasons.contains(reason.uppercased()) {
                        throw IOSGeminiError.stream("Gemini 生成失败：\(reason)")
                    }
                    if let reason { finishReason = reason }
                    for (index, call) in pendingCalls.enumerated() {
                        onChunk(Self.toolDeltaChunk(callId: index, call: call))
                    }
                    pendingCalls = []
                    callIDs = [:]
                    fragmentSlots = [:]
                    frameSlots = [:]
                    if let chunk = Self.terminalFinishChunk(reason: reason, model: params.model) {
                        onChunk(chunk)
                    }
                case .error(let message):
                    throw IOSGeminiError.stream(message)
                }
            }
        }
        // Keep the existing EOF flush for endpoints that omit finishReason.
        for (index, call) in pendingCalls.enumerated() {
            onChunk(Self.toolDeltaChunk(callId: index, call: call))
        }
        return (finishReason, latestUsage)
    }

    @concurrent nonisolated private static func readFrames(_ bytes: URLSession.AsyncBytes,
        consume: @escaping @MainActor @Sendable ([IOSGeminiStreamFrame]) throws -> Void) async throws {
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let frames = IOSGeminiStreamParser.parse(line)
            if !frames.isEmpty { try await consume(frames) }
        }
    }

    // MARK: non-streaming (engine paths)

    func generateText(
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        var lastText = ""
        let result = try await readStream(messages: messages, params: params) { chunk in
            for choice in chunk.choices {
                if let delta = choice.delta {
                    lastText += delta.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
                }
            }
        }
        let message = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: lastText, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: result.usage,
            translation: nil
        )
        return MessageChunk(
            id: UUID().uuidString,
            model: params.model.modelId,
            choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: result.finishReason)],
            usage: result.usage
        )
    }

    // MARK: models

    /// API-Key route lists from `GET {baseUrl}/models`. Antigravity lists from
    /// `POST /v1internal:fetchAvailableModels` (the generative-language ListModels
    /// path 403s on this token). If the live catalog is empty, fall back to the
    /// bundled seed so "refresh models" still has something to write.
    func listModelsOrThrow() async throws -> [Model] {
        if IOSGeminiProviderResolver.isAntigravityOAuth(provider) {
            let live = try await fetchAntigravityModels()
            if !live.isEmpty { return live }
            return IOSGeminiConstants.fallbackModels.map { item in
                Self.model(
                    item.modelId,
                    displayName: item.displayName,
                    abilities: [ModelAbility.reasoning, ModelAbility.tool]
                )
            }
        }
        let accessKey = provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessKey.isEmpty else { throw IOSGeminiError.missingAPIKey }
        let base = provider.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/models?pageSize=100") else {
            throw IOSGeminiError.stream("Gemini 模型地址无效。")
        }
        var request = URLRequest(url: url)
        request.setValue(accessKey, forHTTPHeaderField: "x-goog-api-key")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw IOSGeminiError.httpStatus(status, Self.httpErrorDetail(data))
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            throw IOSGeminiError.stream("Gemini 模型响应为空或格式无效。")
        }
        return models.compactMap { entry -> Model? in
            guard let name = (entry["name"] as? String).nonBlank else { return nil }
            let supported = (entry["supportedGenerationMethods"] as? [String]) ?? []
            guard supported.contains("generateContent") else { return nil }
            let modelId = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            let displayName = (entry["displayName"] as? String).nonBlank ?? modelId
            return Self.model(
                modelId,
                displayName: displayName,
                abilities: IOSGeminiPayloadBuilder.catalogAbilities(for: modelId)
            )
        }
    }

    private func fetchAntigravityModels() async throws -> [Model] {
        let token = try await resolveOAuthSessionToken()
        guard let url = URL(string: IOSGeminiConstants.cloudcodePaBaseUrl + "/v1internal:fetchAvailableModels") else {
            throw IOSGeminiError.stream("Gemini 模型地址无效。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(IOSAntigravityOAuthConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(IOSAntigravityOAuthConstants.clientMetadata, forHTTPHeaderField: "Client-Metadata")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["project": token.projectId])
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw IOSGeminiError.httpStatus(status, Self.httpErrorDetail(data))
        }
        return Self.parseAvailableModels(data)
    }

    /// Parses `fetchAvailableModels` (`models` is a map keyed by id). Drops
    /// internal / image / agent / alias ids. Thinking and channel suffixes
    /// (`-high`, `-tiered`, `-preview`) collapse to one pretty base name.
    static func parseAvailableModels(_ data: Data) -> [Model] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let catalog = root["models"] as? [String: Any] else {
            return []
        }
        var grouped: [String: Set<String>] = [:]
        for rawId in catalog.keys {
            let modelId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isChatCatalogModel(modelId) else { continue }
            let (base, variant) = IOSAntigravityModelId.split(modelId)
            guard isChatCatalogModel(base), !isAliasBase(base) else { continue }
            grouped[base, default: []].insert(variant ?? "")
        }
        IOSAntigravityModelVariants.replace(grouped)
        var models: [Model] = grouped.keys.map { base in
            Self.model(
                base,
                displayName: IOSAntigravityModelId.displayName(forBase: base),
                abilities: [ModelAbility.reasoning, ModelAbility.tool]
            )
        }
        models.sort { lhs, rhs in
            let left = catalogSortKey(lhs.modelId)
            let right = catalogSortKey(rhs.modelId)
            if left.major != right.major { return left.major > right.major }
            if left.minor != right.minor { return left.minor > right.minor }
            if left.kind != right.kind { return left.kind < right.kind }
            return lhs.modelId < rhs.modelId
        }
        return models
    }

    static func isChatCatalogModel(_ modelId: String) -> Bool {
        let id = modelId.lowercased()
        if id.hasPrefix("chat_") || id.hasPrefix("tab_") || id.hasPrefix("rev19") { return false }
        if id.contains("image") || id.contains("thinking") || id.contains("-agent") { return false }
        if id.hasPrefix("gemini-2.") { return false }
        return id.hasPrefix("gemini-")
    }

    private static func isAliasBase(_ base: String) -> Bool {
        switch base.lowercased() {
        case "gemini-flash", "gemini-pro", "gemini-flash-lite":
            return true
        default:
            return false
        }
    }

    private static func catalogSortKey(_ modelId: String) -> (major: Int, minor: Int, kind: Int) {
        let id = modelId.lowercased()
        var major = 0
        var minor = 0
        if let match = id.range(of: #"gemini-(\d+)(?:\.(\d+))?"#, options: .regularExpression) {
            let digits = id[match].split(whereSeparator: { !$0.isNumber })
            if let first = digits.first { major = Int(first) ?? 0 }
            if digits.count > 1 { minor = Int(digits[1]) ?? 0 }
        }
        let kind: Int
        if id.contains("flash-lite") {
            kind = 1
        } else if id.contains("flash") {
            kind = 0
        } else if id.contains("pro") {
            kind = 2
        } else {
            kind = 3
        }
        return (major, minor, kind)
    }

    // MARK: request construction

    private func makeStreamRequest(
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> (URLRequest, String) {
        let inner = try IOSGeminiPayloadBuilder.makeBodyThrowing(
            messages: messages,
            params: params,
            includeThinkingConfig: !IOSGeminiProviderResolver.isAntigravityOAuth(provider)
        )
        let url: URL
        var request: URLRequest
        var wireModelId = params.model.modelId

        if IOSGeminiProviderResolver.isAntigravityOAuth(provider) {
            let token = try await resolveOAuthSessionToken()
            guard let target = URL(string: IOSGeminiConstants.cloudcodePaBaseUrl + "/v1internal:streamGenerateContent?alt=sse") else {
                throw IOSGeminiError.stream("Gemini 请求地址无效。")
            }
            let (base, _) = IOSAntigravityModelId.split(params.model.modelId)
            if IOSAntigravityModelVariants.effortsByBase[base] == nil {
                _ = try? await fetchAntigravityModels()
                try Task.checkCancellation()
            }
            wireModelId = IOSAntigravityModelId.wireModelId(
                params.model.modelId,
                reasoning: params.reasoningLevel,
                variants: IOSAntigravityModelVariants.effortsByBase
            )
            let wrapper = IOSGeminiPayloadBuilder.makeCloudCodeAssistWrapper(
                modelId: wireModelId,
                projectId: token.projectId,
                inner: inner
            )
            url = target
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(IOSAntigravityOAuthConstants.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(IOSAntigravityOAuthConstants.clientMetadata, forHTTPHeaderField: "Client-Metadata")
            request.httpBody = try await Self.encodeJSONOffMainActor(wrapper)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            Self.applyCustomHeaders(params.customHeaders, to: &request)
            request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        } else {
            guard provider.authMode == GoogleAuthMode.apiKey else {
                throw IOSGeminiError.unsupportedAuthMode(String(describing: provider.authMode))
            }
            let accessKey = provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !accessKey.isEmpty else { throw IOSGeminiError.missingAPIKey }
            let base = provider.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let target = URL(string: base + "/models/\(params.model.modelId):streamGenerateContent?alt=sse") else {
                throw IOSGeminiError.stream("Gemini 请求地址无效。")
            }
            url = target
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = try await Self.encodeJSONOffMainActor(inner)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            Self.applyCustomHeaders(params.customHeaders, to: &request)
            request.setValue(accessKey, forHTTPHeaderField: "x-goog-api-key")
        }
        return (request, wireModelId)
    }

    /// Request encoding is pure Foundation work. Keep payload construction on
    /// MainActor because it traverses non-Sendable KMP messages/parameters.
    private static func encodeJSONOffMainActor(
        _ object: [String: Any]
    ) async throws -> Data {
        let box = UncheckedGeminiJSONBox(value: object)
        return try await Task.detached(priority: nil) {
            try JSONSerialization.data(withJSONObject: box.value)
        }.value
    }

    private static func applyCustomHeaders(_ headers: [CustomHeader], to request: inout URLRequest) {
        for header in headers where !header.name.trimmingCharacters(in: .whitespaces).isEmpty {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
    }

    private func resolveOAuthSessionToken() async throws -> (accessToken: String, projectId: String) {
        guard IOSAntigravityAuthStore.load(providerId: IOSGeminiProviderResolver.providerKey(provider)) != nil else {
            throw IOSGeminiError.notSignedIn
        }
        let client = IOSAntigravityOAuthClients.shared(providerId: IOSGeminiProviderResolver.providerKey(provider))
        // Fresh token first; ensureOnboarded is idempotent and returns the cached
        // token record (which may be stale), so use the refreshed value here.
        let accessToken = try await client.getValidAccessToken()
        let onboarded = try await client.ensureOnboarded()
        guard let projectId = onboarded.projectId, !projectId.isEmpty else {
            throw IOSGeminiError.stream("Antigravity 账号尚未完成 Gemini 接入，请稍后重试。")
        }
        return (accessToken, projectId)
    }

    // MARK: chunk helpers

    nonisolated static func httpErrorDetail(_ body: Data) -> String {
        guard !body.isEmpty else { return "" }
        if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            let error = obj["error"] as? [String: Any]
            let statusName = (error?["status"] as? String).nonBlank
            let message = (error?["message"] as? String).nonBlank
                ?? (obj["message"] as? String).nonBlank
            switch (statusName, message) {
            case let (statusName?, message?):
                return "\(statusName): \(message)"
            case let (statusName?, nil):
                return statusName
            case let (nil, message?):
                return message
            default:
                break
            }
        }
        let text = String(data: body, encoding: .utf8) ?? ""
        return String(text.prefix(240))
    }

    @concurrent nonisolated private static func readHTTPErrorDetail(from bytes: URLSession.AsyncBytes) async -> String {
        var collected = Data()
        do {
            for try await byte in bytes {
                collected.append(byte)
                if collected.count >= 2048 { break }
            }
        } catch {
            // Status already failed; a truncated body is still enough to surface.
        }
        return httpErrorDetail(collected)
    }

    private static func isCompleteJSONObject(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else {
            return false
        }
        return true
    }

    private static func model(
        _ modelId: String,
        displayName: String,
        abilities: [ModelAbility] = []
    ) -> Model {
        let image = IOSImageGenerationRequest.isGeminiImage(modelId)
        return Model(
            modelId: modelId,
            displayName: displayName,
            id: KotlinUuid.companion.random(),
            type: image ? .image : .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: image ? [.text, .image] : [],
            outputModalities: image ? [.image] : [],
            abilities: image ? [] : abilities,
            tools: Set<BuiltInTools>(),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
    }

    /// Gemini `finishReason` is otherwise dropped, so novel treats a
    /// thoughts-only `MAX_TOKENS` turn as `empty_completion`.
    static func terminalFinishChunk(reason: String?, model: Model) -> MessageChunk? {
        guard let reason, !reason.isEmpty else { return nil }
        let normalized = reason.lowercased()
        guard ["max_tokens", "length", "max_output_tokens"].contains(normalized) else {
            return nil
        }
        return MessageChunk(
            id: UUID().uuidString,
            model: model.modelId,
            choices: [UIMessageChoice(
                index: 0,
                delta: nil,
                message: nil,
                finishReason: reason
            )],
            usage: nil
        )
    }

    private static func assistantDeltaChunk(parts: [UIMessagePart], model: Model, usage: TokenUsage? = nil) -> MessageChunk {
        let delta = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: parts,
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: usage,
            translation: nil
        )
        return MessageChunk(
            id: UUID().uuidString,
            model: model.modelId,
            choices: [UIMessageChoice(index: 0, delta: delta, message: nil, finishReason: nil)],
            usage: usage
        )
    }

    private static func reasoningDeltaChunk(text: String, model: Model) -> MessageChunk {
        let createdAt = KotlinInstant.companion.fromEpochMilliseconds(
            epochMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let delta = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Reasoning(
                reasoning: text,
                createdAt: createdAt,
                finishedAt: nil,
                metadata: nil
            )],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        return MessageChunk(
            id: UUID().uuidString,
            model: model.modelId,
            choices: [UIMessageChoice(index: 0, delta: delta, message: nil, finishReason: nil)],
            usage: nil
        )
    }

    private static func toolDeltaChunk(callId: Int, call: PendingCall) -> MessageChunk {
        let args = call.args.isEmpty ? "{}" : call.args
        let tool: UIMessagePart.Tool
        if let id = call.wireID {
            tool = MessageKt.geminiWireToolPart(
                wireCallId: id,
                toolName: call.name,
                input: args,
                output: [],
                streamIndex: KotlinInt(value: Int32(callId)),
                thoughtSignature: call.thoughtSignature
            )
        } else {
            tool = MessageKt.geminiToolPart(
                toolCallId: "gemini-\(UUID().uuidString)",
                toolName: call.name,
                input: args,
                output: [],
                streamIndex: KotlinInt(value: Int32(callId)),
                thoughtSignature: call.thoughtSignature
            )
        }
        let delta = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [tool],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        return MessageChunk(
            id: UUID().uuidString,
            model: "",
            choices: [UIMessageChoice(index: 0, delta: delta, message: nil, finishReason: nil)],
            usage: nil
        )
    }
}

private extension Optional where Wrapped == String {
    var nonBlank: String? {
        guard let self, !self.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return self
    }
}
