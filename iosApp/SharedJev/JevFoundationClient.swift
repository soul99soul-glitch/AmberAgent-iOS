import Foundation
import OSLog

// MARK: - Jev /v1/systemone client
//
// 官方契约（核对日期 2026-10-16，docs.typesafe.ai/api、images、primitives/box）：
// POST {endpoint}，Bearer 认证；body {model, state, questions, assets?}，questions 为
// map<id, Question>（key 不参与推理）。Choice/Score 的 confidence 来自分布；
// Noul 返回 0~1 概率、不含 confidence。429/529 可退避，401/403/422 不重试。
//
// vercelGateway 形态（核对日期 2026-10-16，@ai-sdk/gateway 源码）：
// POST ai-gateway.vercel.sh/v4/ai/decision-model；{stateParts, questions}
// 负载，模型走 ai-model-id header，题型 noul 记作 boolean；答案从顶层
// answers map 读（boolean→noul），Choice/Score confidence 经
// providerMetadata.typesafe.confidence[qid] 下发。
//
// 约束（IOSJevPolicy）：deadline 内排队+网络+重试+解析；超时必须取消底层任务；
// 单请求 ≤32 题 / ≤64 候选；state ≤48 KiB、文字请求体 ≤64 KiB、图片请求体
// ≤2 MiB、响应体 ≤256 KiB。Box 仅走原生接口，原生图片/Box 按官方要求开启图片头。
// 缺题、未知候选、非有限数值、失效快照均不得成为有效业务结果。

// MARK: Question / answer types

struct IOSJevImageAsset: Encodable, Equatable, Sendable {
    var data: Data
    var format: String

    private enum CodingKeys: String, CodingKey {
        case type, format
        case dataBase64 = "data_base64"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("image", forKey: .type)
        try container.encode(format, forKey: .format)
        try container.encode(data.base64EncodedString(), forKey: .dataBase64)
    }
}

struct IOSJevBox: Decodable, Equatable, Sendable {
    var top: Double
    var bottom: Double
    var left: Double
    var right: Double

    var isValid: Bool {
        [top, bottom, left, right].allSatisfy { $0.isFinite && (0.0...1.0).contains($0) }
            && left < right && top < bottom
    }
}

struct IOSJevQuestion: Encodable, Equatable, Sendable {
    var id: String
    var type: String
    /// Choice / Score：候选或分级说明进入 criteria（官方字段）。
    var criteria: JevCriteria?
    var instructions: String?

    enum JevCriteria: Encodable, Equatable, Sendable {
        /// Choice：option → rubric 描述（null 允许）。
        case options([String: String?])
        /// Score：有序分级描述，至少两级。
        case levels([String])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .options(let map): try container.encode(map)
            case .levels(let array): try container.encode(array)
            }
        }
    }

    static func score(id: String, levels: [String], instructions: String) -> IOSJevQuestion {
        IOSJevQuestion(id: id, type: "score", criteria: .levels(levels), instructions: instructions)
    }

    static func choice(id: String, options: [String: String?], instructions: String) -> IOSJevQuestion {
        IOSJevQuestion(id: id, type: "choice", criteria: .options(options), instructions: instructions)
    }

    static func noul(id: String, instructions: String) -> IOSJevQuestion {
        IOSJevQuestion(id: id, type: "noul", criteria: nil, instructions: instructions)
    }

    static func box(id: String, instructions: String) -> IOSJevQuestion {
        IOSJevQuestion(id: id, type: "box", criteria: nil, instructions: instructions)
    }
}

struct IOSJevAnswer: Equatable, Sendable {
    var id: String
    var type: String
    /// Noul：0~1 概率（无 confidence，不伪造该字段）。
    var noul: Double?
    /// Choice：选中项 + confidence。
    var choice: String?
    var confidence: Double?
    /// Score：概率加权分（可落在两级之间）。
    var score: Double?
    /// Box：相对于图片宽高的四条边；解析结果不触发点击。
    var box: IOSJevBox?
}

struct IOSJevUsage: Equatable, Sendable {
    var inputTokens: Int
    var outputTokens: Int
}

struct IOSJevDecision: Sendable {
    var answers: [IOSJevAnswer]
    var usage: IOSJevUsage?
    var modelVersion: String
    var latencyMs: Int
    var requestBytes: Int
    var responseBytes: Int
}

enum IOSJevRequestError: Error, Equatable {
    case missingKey
    case timeout
    case cancelled
    /// retryAfterSeconds：429 响应携带的 Retry-After（秒）。
    case http(status: Int, retryAfterSeconds: Double? = nil, detail: String? = nil)
    case invalidResponse(String)
    /// 出站前的本地拒绝（题数超限/编码失败）：无网络流量，调用方不应计费。
    case invalidRequest(String)
    case stateTooLarge(bytes: Int)
    case requestTooLarge(bytes: Int)
    case transport(String)
}

// MARK: - Transport（测试注入点）

protocol IOSJevTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

// A custom endpoint must not forward provider headers or decision data to another origin.
private final class JevRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin = task.originalRequest?.url, let url = request.url,
              origin.scheme == url.scheme, origin.host == url.host, origin.port == url.port
        else { completionHandler(nil); return }
        completionHandler(request)
    }
}

struct IOSJevURLSessionTransport: IOSJevTransport {
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: JevRedirectPolicy())
        guard let http = response as? HTTPURLResponse else {
            throw IOSJevRequestError.transport("non-HTTP response")
        }
        return (data, http)
    }
}

// MARK: - Client

final class IOSJevClient {
    struct RequestInput: Equatable {
        var endpoint: URL
        var apiKey: String
        var model: String
        var state: String
        var questions: [IOSJevQuestion]
        /// 出站形态：systemone = TypeSafe 原生契约；vercelGateway = Vercel
        /// AI Gateway 的 decision-model 契约（body {stateParts, questions}，
        /// 模型走 ai-model-id header，题型 noul 在线上记作 boolean）。
        var style: IOSJevAPIStyle = .systemone
        var assets: [String: IOSJevImageAsset] = [:]
    }

    private let transport: IOSJevTransport
    private let now: @Sendable () -> Date
    private var cache: [String: (expires: Date, decision: IOSJevDecision)] = [:]
    private let cacheLock = NSLock()

    init(transport: IOSJevTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    // MARK: Cache（仅内存、有界、TTL 5 分钟；键含完整输入/候选/用途/版本/范围/run 隔离）

    func cachedDecision(cacheKey: String) -> IOSJevDecision? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = cache[cacheKey] else { return nil }
        guard entry.expires > now() else {
            cache.removeValue(forKey: cacheKey)
            return nil
        }
        return entry.decision
    }

    func storeCachedDecision(cacheKey: String, decision: IOSJevDecision, ttlSeconds: Int, maxEntries: Int = 128) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache[cacheKey] = (now().addingTimeInterval(TimeInterval(ttlSeconds)), decision)
        if cache.count > maxEntries {
            // 有界：按过期时间丢最旧（网页动作不缓存，由调用方保证不传 cacheKey）。
            let sorted = cache.sorted { $0.value.expires < $1.value.expires }
            for (key, _) in sorted.prefix(cache.count - maxEntries) {
                cache.removeValue(forKey: key)
            }
        }
    }

    func clearCache() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache.removeAll()
    }

    // MARK: Validation

    private static let zeroWidthScalars: Set<UnicodeScalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{2060}"
    ]

    private static func isIgnorableCredentialScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar.properties.isWhitespace
            || CharacterSet.whitespacesAndNewlines.contains(scalar)
            || CharacterSet.controlCharacters.contains(scalar)
            || zeroWidthScalars.contains(scalar)
    }

    private static func trimmingCredentialNoise(_ raw: String) -> String {
        var scalars = Array(raw.unicodeScalars)
        while let first = scalars.first, isIgnorableCredentialScalar(first) {
            scalars.removeFirst()
        }
        while let last = scalars.last, isIgnorableCredentialScalar(last) {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func strippingPairedOuterQuotes(_ raw: String) -> String {
        var current = trimmingCredentialNoise(raw)
        while current.count >= 2,
              (current.hasPrefix("\"") && current.hasSuffix("\""))
                  || (current.hasPrefix("'") && current.hasSuffix("'")) {
            current.removeFirst()
            current.removeLast()
            current = trimmingCredentialNoise(current)
        }
        return current
    }

    /// 规范化清洗 API Key：去首尾空白与成对引号，剥离 `Authorization:` / `Bearer ` 前缀（忽略大小写），
    /// 并移除字符串内部所有换行符（`\r`、`\n`）、制表符、空白、控制字符及零宽字符。
    static func sanitizedAPIKey(_ raw: String) -> String {
        var value = strippingPairedOuterQuotes(raw)
        if value.lowercased().hasPrefix("authorization:") {
            value = String(value.dropFirst("authorization:".count))
            value = strippingPairedOuterQuotes(value)
        }
        if value.lowercased().hasPrefix("bearer") {
            let remainder = value.dropFirst("bearer".count)
            if remainder.isEmpty {
                return ""
            }
            if let firstScalar = remainder.unicodeScalars.first,
               isIgnorableCredentialScalar(firstScalar) || firstScalar == ":" {
                value = String(remainder.drop(while: { ch in
                    ch == ":" || ch.unicodeScalars.allSatisfy(isIgnorableCredentialScalar)
                }))
                value = strippingPairedOuterQuotes(value)
            }
        }
        let filtered = value.unicodeScalars.filter { !isIgnorableCredentialScalar($0) }
        return String(String.UnicodeScalarView(filtered))
    }

    /// 规范化清洗模型标识（providerModel / pinnedModelVersion）：去首尾空白与成对引号，
    /// 并移除内部换行符、空白、控制字符与零宽字符。
    static func sanitizedModelIdentifier(_ raw: String) -> String {
        let value = strippingPairedOuterQuotes(raw)
        let filtered = value.unicodeScalars.filter { !isIgnorableCredentialScalar($0) }
        return String(String.UnicodeScalarView(filtered))
    }

    static func sanitizedModelIdentifier(_ raw: String, style: IOSJevAPIStyle) -> String {
        let model = sanitizedModelIdentifier(raw)
        if style == .geminiDecisions, model.hasPrefix("models/") {
            return String(model.dropFirst("models/".count))
        }
        return model
    }

    /// confidence 必须是有限 0~1 数值，否则视为缺失（不伪造）。
    private static func sanitizedConfidence(_ raw: Double?) -> Double? {
        guard let value = raw, value.isFinite, (0.0...1.0).contains(value) else { return nil }
        return value
    }

    /// 缺题、未知候选、非有限数值都不得成为有效结果。逐题校验并丢弃非法题，
    /// 返回合法答案；调用方以题目数判断可用性。
    static func validatedAnswers(
        for questions: [IOSJevQuestion],
        rawAnswers: [String: RawAnswer]
    ) -> [IOSJevAnswer] {
        var results: [IOSJevAnswer] = []
        for question in questions {
            guard let raw = rawAnswers[question.id] else { continue }
            switch (question.type, raw.type) {
            case ("noul", "noul"):
                guard let value = raw.noul, value.isFinite, (0.0...1.0).contains(value) else { continue }
                results.append(IOSJevAnswer(
                    id: question.id,
                    type: "noul",
                    noul: value,
                    confidence: sanitizedConfidence(raw.confidence)
                ))
            case ("score", "score"):
                // Score 分数落在 0..级数-1（概率加权可落在两级之间）。
                let maxLevel: Double
                if case .levels(let levels)? = question.criteria, levels.count >= 2 {
                    maxLevel = Double(levels.count - 1)
                } else {
                    maxLevel = 1.0
                }
                guard let value = raw.score, value.isFinite, (0.0...maxLevel).contains(value) else { continue }
                results.append(IOSJevAnswer(id: question.id, type: "score", confidence: sanitizedConfidence(raw.confidence), score: value))
            case ("choice", "choice"):
                guard let choice = raw.choice, !choice.isEmpty else { continue }
                guard let options = question.criteria, case .options(let map) = options, map[choice] != nil || map.keys.contains(choice) else { continue }
                results.append(IOSJevAnswer(id: question.id, type: "choice", choice: choice, confidence: sanitizedConfidence(raw.confidence)))
            case ("box", "box"):
                guard let box = raw.box, box.isValid else { continue }
                results.append(IOSJevAnswer(id: question.id, type: "box", confidence: sanitizedConfidence(raw.confidence), box: box))
            default:
                continue
            }
        }
        return results
    }

    struct RawAnswer: Decodable {
        var type: String
        var noul: Double?
        var choice: String?
        var score: Double?
        var confidence: Double?
        var box: IOSJevBox?
    }

    private struct RawResponse: Decodable {
        var model: String?
        var answers: [String: RawAnswer]?
        var usage: RawUsage?
    }

    private struct RawUsage: Decodable {
        var inputTokens: Int?
        var outputTokens: Int?

        private enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
        }
    }

    private struct RequestBody<Question: Encodable>: Encodable {
        var model: String
        var state: String
        var questions: [String: Question]
        var assets: [String: IOSJevImageAsset]?
        var image: [String: String]?
    }

    // MARK: vercelGateway（Vercel AI Gateway decision-model，@ai-sdk/gateway 契约）

    // https://github.com/vercel/ai/blob/8a5233b15b1e69573d63faee6cd0014559252ee4/packages/gateway/src/gateway-decision-model.ts

    /// Gateway 线上题型：SDK 对外统一 choice/score/boolean，boolean 由 Gateway
    /// 映射到 TypeSafe 原生 noul。criteria 形状与 IOSJevQuestion.JevCriteria
    /// 同构（choice = 选项 map，score = 有序等级数组），直接复用编码。
    private struct GatewayQuestion: Encodable {
        var type: String
        var criteria: IOSJevQuestion.JevCriteria?
        var instructions: String?

        init(_ question: IOSJevQuestion) {
            type = question.type == "noul" ? "boolean" : question.type
            criteria = question.criteria
            instructions = question.instructions
        }
    }

    private struct GatewayStatePart: Encodable {
        var type: String
        var text: String?
        var mediaType: String?
        var data: FileData?

        struct FileData: Encodable {
            let type = "data"
            var data: String
        }

        init(text: String) {
            type = "text"
            self.text = text
        }

        init(image: IOSJevImageAsset) {
            type = "file"
            mediaType = image.format == "png" ? "image/png" : "image/jpeg"
            data = FileData(data: image.data.base64EncodedString())
        }
    }

    /// 模型不在 body（走 ai-model-id header）；文件字节通过有序 stateParts 发送。
    private struct GatewayDecisionBody: Encodable {
        var stateParts: [GatewayStatePart]
        var questions: [String: GatewayQuestion]
    }

    private struct GatewayDecisionResponse: Decodable {
        var model: String?
        var answers: [String: GatewayAnswer]?
        var usage: GatewayUsage?
        var providerMetadata: [String: GatewayProviderMetadata]?

        struct GatewayAnswer: Decodable {
            var type: String
            var choice: String?
            var score: Double?
            var probability: Double?
        }

        /// Gateway usage 是 camelCase（与 systemone 的 snake_case 不同）。
        struct GatewayUsage: Decodable {
            var inputTokens: Int?
            var outputTokens: Int?
        }

        /// typesafe provider 的 Choice/Score confidence 经 providerMetadata
        /// .typesafe.confidence[questionId] 下发（noul 无 confidence 概念）。
        struct GatewayProviderMetadata: Decodable {
            var confidence: [String: Double]?
        }
    }

    // MARK: geminiDecisions（Google 原生 Gemini Decisions API 契约）

    // Gemini 题键仅允许 1...64 个 ASCII 字母、数字、下划线或连字符。
    // 每个请求按原题序编号，预算、发送、还原共用，避免分组前缀与长工具名冲突。
    private static func geminiKeys(_ questions: [IOSJevQuestion]) -> [String] {
        questions.indices.map { "q\($0)" }
    }

    /// Gemini 与百炼的题目 ID 只放在字典键中，选项描述必须编码为字符串。
    private struct DecisionQuestion: Encodable {
        var type: String
        var instructions: String?
        var criteria: IOSJevQuestion.JevCriteria?

        init(_ question: IOSJevQuestion, style: IOSJevAPIStyle) throws {
            type = question.type
            instructions = question.instructions
            let gemini = style == .geminiDecisions
            if gemini, instructions?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                throw IOSJevRequestError.invalidRequest("missing instructions")
            }
            switch (type, question.criteria) {
            case ("noul", nil):
                criteria = nil
            case ("choice", .options(let options)):
                guard ((gemini ? 2 : 1)...255).contains(options.count) else {
                    throw IOSJevRequestError.invalidRequest("invalid choice count")
                }
                var descriptions = [String: String]()
                for (key, value) in options {
                    if gemini, !Self.validOption(key) {
                        throw IOSJevRequestError.invalidRequest("invalid choice key")
                    }
                    descriptions[key] = value ?? (gemini ? "" : key)
                }
                criteria = .options(descriptions)
            case ("score", .levels(let levels)):
                guard (2...255).contains(levels.count),
                      levels.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw IOSJevRequestError.invalidRequest("invalid score levels")
                }
                criteria = .levels(levels)
            default:
                throw IOSJevRequestError.invalidRequest("invalid question type or criteria")
            }
        }

        private static func validOption(_ key: String) -> Bool {
            (1...128).contains(key.unicodeScalars.count) && key.utf8.count <= 512
                && !key.hasPrefix(" ") && !key.hasSuffix(" ")
                && key.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0) && (!$0.properties.isWhitespace || $0 == " ")
                }
        }
    }

    private struct GeminiDecisionInputContent: Encodable {
        var type: String
        var text: String?
        var data: String?
        var mimeType: String?

        private enum CodingKeys: String, CodingKey {
            case type, text, data
            case mimeType = "mime_type"
        }

        init(text: String) {
            type = "text"
            self.text = text
        }

        init(image: IOSJevImageAsset) {
            type = "image"
            data = image.data.base64EncodedString()
            mimeType = image.format == "png" ? "image/png" : "image/jpeg"
        }
    }

    private enum GeminiDecisionInput: Encodable {
        case text(String)
        case contents([GeminiDecisionInputContent])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let value):
                try container.encode(value)
            case .contents(let contents):
                try container.encode(contents)
            }
        }
    }

    private struct GeminiDecisionBody: Encodable {
        var model: String
        var input: GeminiDecisionInput
        var questions: [String: DecisionQuestion]
    }

    private struct GeminiDecisionResponse: Decodable {
        var model: String?
        var answers: [String: RawAnswer]?
        var usage: GeminiUsage?
        var promptFeedback: PromptFeedback?

        private enum CodingKeys: String, CodingKey {
            case model, answers, usage
            case promptFeedback = "prompt_feedback"
        }

        struct GeminiUsage: Decodable {
            var totalInputTokens: Int?
            var totalOutputTokens: Int?

            private enum CodingKeys: String, CodingKey {
                case totalInputTokens = "total_input_tokens"
                case totalOutputTokens = "total_output_tokens"
            }
        }

        struct PromptFeedback: Decodable {
            var blockReason: String?

            private enum CodingKeys: String, CodingKey {
                case blockReason = "block_reason"
            }
        }
    }

    private enum InlineStateSegment {
        case text(String)
        case image(IOSJevImageAsset)
    }

    /// Keep the wire bytes paired with the input used for headers and answer validation.
    struct PreparedRequest {
        fileprivate let input: RequestInput
        let body: Data

        init(_ input: RequestInput) throws {
            self.input = input
            body = try IOSJevClient.encodedRequestBody(
                model: input.model, state: input.state,
                questions: input.questions, style: input.style, assets: input.assets
            )
        }
    }

    /// Shared with callers that fit a bounded batch to the actual wire byte budget.
    static func encodedRequestBody(
        model: String,
        state: String,
        questions: [IOSJevQuestion],
        style: IOSJevAPIStyle,
        assets: [String: IOSJevImageAsset] = [:]
    ) throws -> Data {
        guard Set(questions.map(\.id)).count == questions.count else {
            throw IOSJevRequestError.invalidRequest("duplicate question id")
        }
        let model = sanitizedModelIdentifier(model, style: style)
        try validateImageInput(state: state, questions: questions, style: style, assets: assets)
        let keys = style == .geminiDecisions ? geminiKeys(questions) : questions.map(\.id)
        let questionMap = Dictionary(uniqueKeysWithValues: zip(keys, questions))
        let encoder = JSONEncoder()
        do {
            switch style.contract {
            case .systemone:
                if style == .bailianSystemone {
                    guard !questions.isEmpty, questions.count <= 16, assets.count <= 1 else {
                        throw IOSJevRequestError.invalidRequest("Bailian requires 1...16 questions and at most one screenshot")
                    }
                    // https://help.aliyun.com/zh/model-studio/decision-model-api
                    // 单图通过 image.url 共享，避免把内部引用当作图片位置。
                    var body = RequestBody(model: model, state: state, questions: try questionMap.mapValues {
                        try DecisionQuestion($0, style: style)
                    })
                    if let (reference, asset) = assets.first {
                        let mime = asset.format == "png" ? "image/png" : "image/jpeg"
                        body.image = ["url": "data:\(mime);base64,\(asset.data.base64EncodedString())"]
                        body.state = state.replacingOccurrences(of: reference, with: "image")
                    }
                    return try encoder.encode(body)
                }
                return try encoder.encode(RequestBody(
                    model: model, state: state, questions: questionMap,
                    assets: assets.isEmpty ? nil : assets
                ))
            case .vercelDecisionModel:
                let stateParts = try gatewayStateParts(state: state, assets: assets)
                return try encoder.encode(GatewayDecisionBody(
                    stateParts: stateParts, questions: questionMap.mapValues(GatewayQuestion.init)
                ))
            case .geminiDecisions:
                guard !model.isEmpty, (1...1000).contains(questions.count),
                      !state.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw IOSJevRequestError.invalidRequest("invalid Gemini model, input or question count")
                }
                let decisionInput: GeminiDecisionInput = assets.isEmpty
                    ? .text(state)
                    : .contents(try geminiInputContents(state: state, assets: assets))
                return try encoder.encode(GeminiDecisionBody(
                    model: model,
                    input: decisionInput,
                    questions: try questionMap.mapValues { try DecisionQuestion($0, style: style) }
                ))
            }
        } catch let error as IOSJevRequestError {
            throw error
        } catch {
            throw IOSJevRequestError.invalidRequest("encode failed: \(error.localizedDescription)")
        }
    }

    private static func validateImageInput(
        state: String,
        questions: [IOSJevQuestion],
        style: IOSJevAPIStyle,
        assets: [String: IOSJevImageAsset]
    ) throws {
        guard style.supportsBoxQuestions || !questions.contains(where: { $0.type == "box" }) else {
            throw IOSJevRequestError.invalidRequest("box questions require native API")
        }
        // 未实现图片编码的供应商（Perplexity / Liquid）必须拒收 assets，否则会以
        // systemone 形状把图片发到不支持它的服务，换来一个 400。
        guard assets.isEmpty || style.supportsImages else {
            throw IOSJevRequestError.invalidRequest("images unsupported by provider")
        }
        guard !assets.isEmpty else { return }
        var questionValues: [String] = []
        for question in questions {
            if let instructions = question.instructions { questionValues.append(instructions) }
            switch question.criteria {
            case .options(let options): questionValues.append(contentsOf: options.values.compactMap { $0 })
            case .levels(let levels): questionValues.append(contentsOf: levels)
            case nil: break
            }
        }
        for (reference, asset) in assets {
            guard !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IOSJevRequestError.invalidRequest("empty image reference")
            }
            guard !asset.data.isEmpty else {
                throw IOSJevRequestError.invalidRequest("empty image data")
            }
            guard ["jpg", "jpeg", "png"].contains(asset.format) else {
                throw IOSJevRequestError.invalidRequest("unsupported image format")
            }
            let referencedInQuestion = questionValues.contains(where: { $0.contains(reference) })
            guard state.contains(reference) || referencedInQuestion else {
                throw IOSJevRequestError.invalidRequest("unreferenced image asset")
            }
            if style.contract == .vercelDecisionModel || style.contract == .geminiDecisions || style == .bailianSystemone {
                guard !referencedInQuestion else {
                    throw IOSJevRequestError.invalidRequest("inline image references are only supported in state")
                }
                guard let occurrence = state.range(of: reference),
                      state.range(of: reference, range: occurrence.upperBound..<state.endIndex) == nil else {
                    throw IOSJevRequestError.invalidRequest("inline image reference must occur once in state")
                }
            }
        }
    }

    /// Replace each state image reference in place, retaining the surrounding text as context.
    private static func inlineStateSegments(
        state: String,
        assets: [String: IOSJevImageAsset]
    ) throws -> [InlineStateSegment] {
        guard !assets.isEmpty else { return [.text(state)] }
        let images = try assets.map { reference, asset -> (range: Range<String.Index>, asset: IOSJevImageAsset) in
            guard let range = state.range(of: reference) else {
                throw IOSJevRequestError.invalidRequest("unreferenced image asset")
            }
            return (range, asset)
        }.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var segments: [InlineStateSegment] = []
        var cursor = state.startIndex
        for image in images {
            guard cursor <= image.range.lowerBound else {
                throw IOSJevRequestError.invalidRequest("overlapping inline image references")
            }
            if cursor < image.range.lowerBound {
                segments.append(.text(String(state[cursor..<image.range.lowerBound])))
            }
            segments.append(.image(image.asset))
            cursor = image.range.upperBound
        }
        if cursor < state.endIndex {
            segments.append(.text(String(state[cursor...])))
        }
        return segments
    }

    private static func gatewayStateParts(
        state: String,
        assets: [String: IOSJevImageAsset]
    ) throws -> [GatewayStatePart] {
        try inlineStateSegments(state: state, assets: assets).map { segment in
            switch segment {
            case .text(let text): GatewayStatePart(text: text)
            case .image(let asset): GatewayStatePart(image: asset)
            }
        }
    }

    private static func geminiInputContents(
        state: String,
        assets: [String: IOSJevImageAsset]
    ) throws -> [GeminiDecisionInputContent] {
        try inlineStateSegments(state: state, assets: assets).compactMap { segment in
            switch segment {
            case .text(let text):
                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : GeminiDecisionInputContent(text: text)
            case .image(let asset): GeminiDecisionInputContent(image: asset)
            }
        }
    }

    // MARK: Execute

    /// 单次判断。超限分块由调用方负责；这里做请求级硬校验并抛错。
    /// cacheKey 为 nil 时不缓存（网页动作等）。
    func decide(
        _ input: RequestInput,
        policy: IOSJevPolicy,
        deadlineMs: Int? = nil,
        cacheKey: String? = nil
    ) async throws -> IOSJevDecision {
        try await decide(input, preparedBody: nil, policy: policy, deadlineMs: deadlineMs, cacheKey: cacheKey)
    }

    func decide(_ request: PreparedRequest, policy: IOSJevPolicy, deadlineMs: Int) async throws -> IOSJevDecision {
        try await decide(request.input, preparedBody: request.body, policy: policy, deadlineMs: deadlineMs, cacheKey: nil)
    }

    private func decide(
        _ input: RequestInput, preparedBody: Data?, policy basePolicy: IOSJevPolicy, deadlineMs: Int?, cacheKey: String?
    ) async throws -> IOSJevDecision {
        let policy = basePolicy.resolved(for: input.style)
        let apiKey = Self.sanitizedAPIKey(input.apiKey)
        guard !apiKey.isEmpty else { throw IOSJevRequestError.missingKey }
        let model = Self.sanitizedModelIdentifier(input.model, style: input.style)
        // 空模型 slug 一律出站前拒绝（vercel 未配模型时不发无意义请求）。
        guard !model.isEmpty else {
            throw IOSJevRequestError.invalidRequest("empty model")
        }
        guard input.questions.count <= policy.maxQuestions else {
            throw IOSJevRequestError.invalidRequest("too many questions: \(input.questions.count)")
        }
        guard Set(input.questions.map(\.id)).count == input.questions.count else {
            throw IOSJevRequestError.invalidRequest("duplicate question id")
        }
        try Self.validateImageInput(
            state: input.state, questions: input.questions, style: input.style, assets: input.assets
        )
        let deadline = TimeInterval(deadlineMs ?? policy.deadlineMs) / 1_000

        if let cacheKey, let cached = cachedDecision(cacheKey: cacheKey) {
            return cached
        }

        let bodyData = try preparedBody ?? PreparedRequest(input).body
        let maxRequestBytes = input.assets.isEmpty ? policy.maxRequestBytes : IOSJevPolicy.maxImageRequestBytes(for: input.style)
        guard bodyData.count <= maxRequestBytes else {
            throw IOSJevRequestError.requestTooLarge(bytes: bodyData.count)
        }
        guard input.state.utf8.count <= policy.maxStateBytes else {
            throw IOSJevRequestError.stateTooLarge(bytes: input.state.utf8.count)
        }

        if input.style == .bailianSystemone, input.endpoint == IOSJevProvider.bailian.endpoint {
            throw IOSJevRequestError.invalidRequest(IOSJevSettings.missingWorkspace)
        }
        var request = URLRequest(url: input.endpoint)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        switch input.style.contract {
        case .geminiDecisions:
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        case .systemone:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            if input.style == .systemone,
               !input.assets.isEmpty || input.questions.contains(where: { $0.type == "box" }) {
                request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
            }
        case .vercelDecisionModel:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            // 按契约而非供应商身份分支：将来若有第二家走 decision-model 契约，
            // 协议头不会静默丢失。
            // @ai-sdk/gateway decision-model 协议头：模型 ID 与 spec 版本
            // 走 header，protocol-version/auth-method 与 SDK 一致。
            request.setValue("0.0.1", forHTTPHeaderField: "ai-gateway-protocol-version")
            request.setValue("api-key", forHTTPHeaderField: "ai-gateway-auth-method")
            request.setValue("4", forHTTPHeaderField: "ai-decision-model-specification-version")
            request.setValue(model, forHTTPHeaderField: "ai-model-id")
        }
        request.timeoutInterval = max(deadline + 0.5, 1.0)

        let startedAt = now()
        let (data, _) = try await executeWithRetry(
            request: request,
            deadline: startedAt.addingTimeInterval(deadline)
        )
        let latencyMs = Int(now().timeIntervalSince(startedAt) * 1_000)
        guard data.count <= policy.maxResponseBytes else {
            throw IOSJevRequestError.invalidResponse("response too large: \(data.count)")
        }

        let parsed = try parseAnswers(data: data, input: input)
        let answers = Self.validatedAnswers(for: input.questions, rawAnswers: parsed.rawAnswers)
        guard !answers.isEmpty else {
            throw IOSJevRequestError.invalidResponse("no valid answers")
        }
        let decision = IOSJevDecision(
            answers: answers,
            usage: parsed.usage,
            modelVersion: parsed.model ?? model,
            latencyMs: latencyMs,
            requestBytes: bodyData.count,
            responseBytes: data.count
        )
        if let cacheKey {
            storeCachedDecision(
                cacheKey: cacheKey,
                decision: decision,
                ttlSeconds: policy.cacheTTLSeconds,
                maxEntries: policy.cacheMaxEntries
            )
        }
        return decision
    }

    /// 按出站形态解析响应，统一回 (rawAnswers, usage, model)。
    /// systemone：顶层 answers map；vercelGateway：顶层 answers map（题型
    /// boolean 译回 noul、probability→noul 字段，Choice/Score confidence 从
    /// providerMetadata.typesafe.confidence[qid] 注入），usage 是 camelCase
    /// inputTokens/outputTokens。Gateway 未回显 model 时用出站 slug。
    private func parseAnswers(
        data: Data,
        input: RequestInput
    ) throws -> (rawAnswers: [String: RawAnswer], usage: IOSJevUsage?, model: String?) {
        switch input.style.contract {
        case .systemone:
            let raw: RawResponse
            do {
                raw = try JSONDecoder().decode(RawResponse.self, from: data)
            } catch {
                throw IOSJevRequestError.invalidResponse("decode failed: \(error.localizedDescription)")
            }
            guard let answers = raw.answers else {
                throw IOSJevRequestError.invalidResponse("missing answers map")
            }
            let usage = raw.usage.flatMap { rawUsage -> IOSJevUsage? in
                let outputTokens = rawUsage.outputTokens ?? 0
                guard let inputTokens = rawUsage.inputTokens, inputTokens >= 0, outputTokens >= 0 else { return nil }
                return IOSJevUsage(inputTokens: inputTokens, outputTokens: outputTokens)
            }
            return (answers, usage, raw.model)

        case .vercelDecisionModel:
            let raw: GatewayDecisionResponse
            do {
                raw = try JSONDecoder().decode(GatewayDecisionResponse.self, from: data)
            } catch {
                throw IOSJevRequestError.invalidResponse("decode failed: \(error.localizedDescription)")
            }
            guard let answers = raw.answers else {
                throw IOSJevRequestError.invalidResponse("missing answers map")
            }
            let confidence = raw.providerMetadata?["typesafe"]?.confidence
            var mapped: [String: RawAnswer] = [:]
            for (id, answer) in answers {
                switch answer.type {
                case "boolean":
                    mapped[id] = RawAnswer(type: "noul", noul: answer.probability, choice: nil, score: nil, confidence: nil)
                case "choice":
                    mapped[id] = RawAnswer(type: "choice", noul: nil, choice: answer.choice, score: nil, confidence: confidence?[id])
                case "score":
                    mapped[id] = RawAnswer(type: "score", noul: nil, choice: nil, score: answer.score, confidence: confidence?[id])
                default:
                    continue // 未知题型不伪造，由 validatedAnswers 丢弃。
                }
            }
            let usage = raw.usage.flatMap { rawUsage -> IOSJevUsage? in
                guard let inputTokens = rawUsage.inputTokens,
                      let outputTokens = rawUsage.outputTokens,
                      inputTokens >= 0, outputTokens >= 0 else { return nil }
                return IOSJevUsage(inputTokens: inputTokens, outputTokens: outputTokens)
            }
            return (mapped, usage, raw.model)

        case .geminiDecisions:
            let raw: GeminiDecisionResponse
            do {
                raw = try JSONDecoder().decode(GeminiDecisionResponse.self, from: data)
            } catch {
                throw IOSJevRequestError.invalidResponse("decode failed: \(error.localizedDescription)")
            }
            if let reason = raw.promptFeedback?.blockReason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                throw IOSJevRequestError.invalidResponse("blocked: \(reason)")
            }
            guard let answers = raw.answers else {
                throw IOSJevRequestError.invalidResponse("missing answers map")
            }
            let usage = raw.usage.flatMap { rawUsage -> IOSJevUsage? in
                let outputTokens = rawUsage.totalOutputTokens ?? 0
                guard let inputTokens = rawUsage.totalInputTokens, inputTokens >= 0, outputTokens >= 0 else { return nil }
                return IOSJevUsage(inputTokens: inputTokens, outputTokens: outputTokens)
            }
            var restored: [String: RawAnswer] = [:]
            for (key, question) in zip(Self.geminiKeys(input.questions), input.questions) {
                restored[question.id] = answers[key]
            }
            return (restored, usage, raw.model.map { Self.sanitizedModelIdentifier($0, style: input.style) })
        }
    }

    // MARK: Retry（400/401/403/422 不重试；暂时性错误最多一次且需剩余 deadline；429 尊重 Retry-After）

    private func executeWithRetry(
        request: URLRequest,
        deadline: Date
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await executeWithinDeadline(request: request, deadline: deadline)
        } catch let error as IOSJevRequestError {
            guard now() < deadline else { throw error }
            switch error {
            case .http(let status, let retryAfter, _):
                guard status == 429 || status == 529 || (500...599).contains(status) else { throw error }
                // 429：只在 Retry-After 完整落在剩余 deadline 内时等待后重试一次。
                if status == 429, let retryAfter {
                    guard now().addingTimeInterval(retryAfter) < deadline else { throw error }
                    try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
                }
            case .timeout, .transport:
                break
            case .missingKey, .cancelled, .invalidRequest, .invalidResponse, .stateTooLarge, .requestTooLarge:
                throw error
            }
            return try await executeWithinDeadline(request: request, deadline: deadline)
        }
    }

    // 服务器可能在错误消息中回显凭据、题目、截图或用户输入。只提取已知诊断，
    // 不把任意字符串（包括未识别的 status）带到 UI、指标或系统日志。
    static func httpDetail(_ data: Data) -> String? {
        guard data.count <= 64 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let error = body["error"] as? [String: Any]
        let message = (error?["message"] as? String ?? body["message"] as? String ?? "").lowercased()
        let status = error?["status"] as? String ?? error?["code"] as? String ?? body["code"] as? String
        let known = ["INVALID_ARGUMENT", "UNAUTHENTICATED", "PERMISSION_DENIED", "NOT_FOUND",
                     "RESOURCE_EXHAUSTED", "FAILED_PRECONDITION", "INTERNAL", "UNAVAILABLE", "DEADLINE_EXCEEDED",
                     "safety", "image_safety", "prohibited_content", "blocklist", "content_blocked",
                     "InvalidApiKey", "InvalidParameter", "ModelNotFound", "ValidationError", "AccessDenied"]
        let reason: String?
        if message.contains("api key not valid") || message.contains("invalid api key") {
            reason = "API key not valid"
        } else if message.contains("user location") || message.contains("region is not supported") {
            reason = "User location is not supported"
        } else if message.contains("model") && (message.contains("not found") || message.contains("does not exist")) {
            reason = "Model not found"
        } else if message.contains("model") && message.contains("not supported") {
            reason = "Model not supported"
        } else if message.contains("question key") || message.contains("question id") {
            reason = "Invalid question key"
        } else if message.contains("option key") || message.contains("option id") {
            reason = "Invalid option key"
        } else if message.contains("criteria") {
            reason = "Invalid criteria"
        } else if message.contains("instructions") {
            reason = "Invalid instructions"
        } else if message.contains("quota") {
            reason = "Quota exceeded"
        } else if message.contains("safety") {
            reason = "Blocked by safety filters"
        } else {
            reason = nil
        }
        let summary = [status.flatMap { known.contains($0) ? $0 : nil }, reason].compactMap { $0 }.joined(separator: " · ")
        return summary.isEmpty ? nil : String(summary.prefix(160))
    }

    private func executeWithinDeadline(
        request: URLRequest,
        deadline: Date
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let remaining = deadline.timeIntervalSince(now())
        guard remaining > 0 else { throw IOSJevRequestError.timeout }
        // 只捕获 Sendable 局部量（transport/request），self 不进子任务闭包。
        let transport = self.transport

        // 结构化竞速：超时分支退出时组取消会一并取消实际网络任务，
        // 不因底层未结束而继续等待。
        return try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask { try await transport.data(for: request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(remaining, 0.01) * 1_000_000_000))
                throw IOSJevRequestError.timeout
            }
            guard let (data, http) = try await group.next() else {
                throw IOSJevRequestError.transport("no result")
            }
            group.cancelAll()
            guard (200...299).contains(http.statusCode) else {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                let detail = Self.httpDetail(data)
                if let detail {
                    Logger(subsystem: "app.amber", category: "Jev").error("HTTP \(http.statusCode) \(detail, privacy: .public)")
                }
                throw IOSJevRequestError.http(status: http.statusCode, retryAfterSeconds: retryAfter, detail: detail)
            }
            return (data, http)
        }
    }
}

extension IOSJevClient {
    /// Let the host omit low-priority rows without cutting evidence or image references.
    /// Measure the actual wire format and reuse the fitted bytes for transport.
    static func fitRequest(
        _ input: RequestInput, policy: IOSJevPolicy, state: (Int) -> String?
    ) throws -> PreparedRequest {
        let limits = policy.resolved(for: input.style)
        let limit = input.assets.isEmpty ? limits.maxRequestBytes : IOSJevPolicy.maxImageRequestBytes(for: input.style)
        var budget = limits.maxStateBytes
        var input = input
        var lastSize: Int?
        for _ in 0..<6 {
            guard budget > 0, let text = state(budget), text.utf8.count <= budget else { break }
            input.state = text
            let request = try PreparedRequest(input)
            if request.body.count <= limit { return request }
            lastSize = request.body.count
            budget = text.utf8.count - (request.body.count - limit)
        }
        if let lastSize { throw IOSJevRequestError.requestTooLarge(bytes: lastSize) }
        throw IOSJevRequestError.invalidRequest("required state does not fit")
    }
}
