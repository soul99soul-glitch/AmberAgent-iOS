import Foundation

enum DesktopProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI = "openai"
    case responses, claude, gemini
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openAI: "OpenAI 兼容"
        case .responses: "OpenAI Responses"
        case .claude: "Anthropic Claude"
        case .gemini: "Google Gemini"
        }
    }
    var defaultBaseURL: String {
        switch self {
        case .openAI, .responses: "https://api.openai.com/v1"
        case .claude: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        }
    }
}

enum DesktopProviderAuthMode: String, Codable, Sendable {
    case apiKey, codexOAuth, chatgptSiwc, antigravityOAuth, grokOAuth
    case zhipuCodingPlan, kimiCodingPlan, mimoCodingPlan, minimaxTokenPlan

    var isPlan: Bool { [.zhipuCodingPlan, .kimiCodingPlan, .mimoCodingPlan, .minimaxTokenPlan].contains(self) }
    /// Plan endpoints are fixed by the vendor (mirrors KMP OpenAIAuthMode.fixedBaseUrl).
    var planBaseURL: String? {
        switch self {
        case .zhipuCodingPlan: "https://open.bigmodel.cn/api/coding/paas/v4"
        case .kimiCodingPlan: "https://api.kimi.com/coding/v1"
        case .mimoCodingPlan: "https://token-plan-cn.xiaomimimo.com/v1"
        case .minimaxTokenPlan: "https://api.minimaxi.com/v1"
        default: nil
        }
    }
}

struct DesktopProviderConfiguration: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var kind: DesktopProviderKind
    var baseURL: String
    var models: [DesktopModelConfiguration]
    var selectedModelID: UUID?
    var authMode: DesktopProviderAuthMode
    /// Claude only: send `cache_control` so a stable prefix can be reused. Off by default (cache writes are billed).
    var promptCaching = false

    var selectedModel: DesktopModelConfiguration? {
        models.first { $0.id == selectedModelID && $0.enabled } ?? models.first { $0.enabled }
    }

    var modelID: String {
        get { selectedModel?.modelID ?? "" }
        set {
            if let index = models.firstIndex(where: { $0.id == selectedModel?.id }) { models[index].modelID = newValue }
            else {
                let model = DesktopModelConfiguration(modelID: newValue)
                models.append(model)
                selectedModelID = model.id
            }
        }
    }

    init(id: UUID = UUID(), name: String, kind: DesktopProviderKind, baseURL: String, modelID: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        let model = DesktopModelConfiguration(modelID: modelID)
        models = [model]
        selectedModelID = model.id
        authMode = .apiKey
    }

    init(id: UUID = UUID(), name: String, kind: DesktopProviderKind, baseURL: String,
         models: [DesktopModelConfiguration], selectedModelID: UUID? = nil,
         authMode: DesktopProviderAuthMode = .apiKey, promptCaching: Bool = false) {
        self.id = id; self.name = name; self.kind = kind; self.baseURL = baseURL
        self.models = models
        self.selectedModelID = selectedModelID ?? models.first(where: \.enabled)?.id
        self.authMode = authMode; self.promptCaching = promptCaching
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, modelID, models, selectedModelID, authMode, promptCaching
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        kind = try values.decode(DesktopProviderKind.self, forKey: .kind)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        if let decoded = try values.decodeIfPresent([DesktopModelConfiguration].self, forKey: .models) {
            models = decoded
        } else {
            models = [DesktopModelConfiguration(modelID: try values.decodeIfPresent(String.self, forKey: .modelID) ?? "")]
        }
        selectedModelID = try values.decodeIfPresent(UUID.self, forKey: .selectedModelID) ?? models.first(where: \.enabled)?.id
        authMode = try values.decodeIfPresent(DesktopProviderAuthMode.self, forKey: .authMode) ?? .apiKey
        promptCaching = try values.decodeIfPresent(Bool.self, forKey: .promptCaching) ?? false
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(name, forKey: .name)
        try values.encode(kind, forKey: .kind); try values.encode(baseURL, forKey: .baseURL)
        try values.encode(models, forKey: .models); try values.encodeIfPresent(selectedModelID, forKey: .selectedModelID)
        try values.encode(authMode, forKey: .authMode)
        if promptCaching { try values.encode(true, forKey: .promptCaching) }
        try values.encode(modelID, forKey: .modelID)
    }
}

enum DesktopMessageRole: String, Codable, Sendable { case user, assistant, system, tool }
enum DesktopMessageState: String, Codable, Sendable {
    case complete, streaming, cancelled, failed

    static func agentProjection(role: DesktopMessageRole, isLast: Bool) -> Self {
        role == .assistant && isLast ? .streaming : .complete
    }
}

struct DesktopMessageImage: Codable, Equatable, Sendable {
    let url: String
    let name: String?
    var title: String? = nil
    var sourceURL: String? = nil

    init(url: String, name: String? = nil, title: String? = nil, sourceURL: String? = nil) {
        self.url = url
        self.name = name
        self.title = title
        self.sourceURL = sourceURL
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let parsed = URL(string: url), !parsed.lastPathComponent.isEmpty, parsed.lastPathComponent != "/" {
            return parsed.lastPathComponent
        }
        return "图片"
    }
}

struct DesktopVideoMedia: Codable, Equatable, Sendable {
    let url: String
    var title: String? = nil
    var posterURL: String? = nil
    var sourceURL: String? = nil

    init(url: String, title: String? = nil, posterURL: String? = nil, sourceURL: String? = nil) {
        self.url = url
        self.title = title
        self.posterURL = posterURL
        self.sourceURL = sourceURL
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let parsed = URL(string: url), !parsed.lastPathComponent.isEmpty, parsed.lastPathComponent != "/" {
            return parsed.lastPathComponent
        }
        return "视频"
    }
}

struct DesktopAudioMedia: Codable, Equatable, Sendable {
    let url: String
    var fileName: String = ""
    var title: String? = nil

    init(url: String, fileName: String = "", title: String? = nil) {
        self.url = url
        self.fileName = fileName
        self.title = title
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        let trimmedFile = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFile.isEmpty { return trimmedFile }
        if let parsed = URL(string: url), !parsed.lastPathComponent.isEmpty, parsed.lastPathComponent != "/" {
            return parsed.lastPathComponent
        }
        return "音频"
    }
}

/// Display projection of one tool call; the canonical part stays in `canonicalJSON`.
struct DesktopToolCall: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case running, pending, complete, denied }
    let id: String
    let name: String
    var input = ""
    var output = ""
    var status: Status = .complete
    var images: [DesktopMessageImage] = []
    var videos: [DesktopVideoMedia] = []
    var audios: [DesktopAudioMedia] = []

    init(id: String, name: String, input: String = "", output: String = "", status: Status = .complete,
         images: [DesktopMessageImage] = [], videos: [DesktopVideoMedia] = [], audios: [DesktopAudioMedia] = []) {
        self.id = id
        self.name = name
        self.input = input
        self.output = output
        self.status = status
        self.images = images
        self.videos = videos
        self.audios = audios
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, input, output, status, images, videos, audios
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        input = try container.decodeIfPresent(String.self, forKey: .input) ?? ""
        output = try container.decodeIfPresent(String.self, forKey: .output) ?? ""
        status = try container.decodeIfPresent(Status.self, forKey: .status) ?? .complete
        images = try container.decodeIfPresent([DesktopMessageImage].self, forKey: .images) ?? []
        videos = try container.decodeIfPresent([DesktopVideoMedia].self, forKey: .videos) ?? []
        audios = try container.decodeIfPresent([DesktopAudioMedia].self, forKey: .audios) ?? []
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(input, forKey: .input)
        try container.encode(output, forKey: .output)
        try container.encode(status, forKey: .status)
        if !images.isEmpty { try container.encode(images, forKey: .images) }
        if !videos.isEmpty { try container.encode(videos, forKey: .videos) }
        if !audios.isEmpty { try container.encode(audios, forKey: .audios) }
    }
}

struct DesktopMessageContentPart: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case text, reasoning, image, video, audio, tool
    }
    var kind: Kind
    var text: String? = nil
    var image: DesktopMessageImage? = nil
    var video: DesktopVideoMedia? = nil
    var audio: DesktopAudioMedia? = nil
    var tool: DesktopToolCall? = nil

    static func text(_ value: String) -> Self { Self(kind: .text, text: value) }
    static func reasoning(_ value: String) -> Self { Self(kind: .reasoning, text: value) }
    static func image(_ value: DesktopMessageImage) -> Self { Self(kind: .image, image: value) }
    static func video(_ value: DesktopVideoMedia) -> Self { Self(kind: .video, video: value) }
    static func audio(_ value: DesktopAudioMedia) -> Self { Self(kind: .audio, audio: value) }
    static func tool(_ value: DesktopToolCall) -> Self { Self(kind: .tool, tool: value) }
}

enum DesktopMessageDisplayBlock: Equatable, Sendable {
    case text(String)
    case images([DesktopMessageImage])
    case video(DesktopVideoMedia)
    case audio(DesktopAudioMedia)
    case tool(DesktopToolCall)
}

struct DesktopMessageOriginRef: Codable, Equatable, Hashable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var eventId: String

    var isValid: Bool {
        !conversationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !originLedgerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !eventId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isLocalLedger: Bool {
        originLedgerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("local:")
    }

    var canonicalKey: String {
        [conversationId, originLedgerId, eventId].map { "\($0.utf8.count):\($0)" }.joined()
    }
}

struct DesktopReplyTo: Codable, Equatable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var eventId: String
    var role: String
    var preview: String
    var unavailable: Bool = false

    init(
        conversationId: String,
        originLedgerId: String,
        eventId: String,
        role: String,
        preview: String,
        unavailable: Bool = false
    ) {
        self.conversationId = conversationId
        self.originLedgerId = originLedgerId
        self.eventId = eventId
        self.role = role
        self.preview = unavailable ? "" : preview
        self.unavailable = unavailable
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, originLedgerId, eventId, role, preview, unavailable
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId) ?? ""
        originLedgerId = try c.decodeIfPresent(String.self, forKey: .originLedgerId) ?? ""
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId) ?? ""
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "user"
        unavailable = try c.decodeIfPresent(Bool.self, forKey: .unavailable) ?? false
        preview = unavailable ? "" : (try c.decodeIfPresent(String.self, forKey: .preview) ?? "")
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(conversationId, forKey: .conversationId)
        try c.encode(originLedgerId, forKey: .originLedgerId)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(role, forKey: .role)
        try c.encode(unavailable ? "" : preview, forKey: .preview)
        if unavailable {
            try c.encode(true, forKey: .unavailable)
        }
    }

    var originRef: DesktopMessageOriginRef {
        DesktopMessageOriginRef(conversationId: conversationId, originLedgerId: originLedgerId, eventId: eventId)
    }

    static func sanitizedPreview(from raw: String, maxCharacters: Int = 80) -> String {
        let stripped = stripAssistantBubbleSplitMarkers(text: raw)
        let collapsed = stripped
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxCharacters { return collapsed }
        return String(collapsed.prefix(max(0, maxCharacters - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}

enum DesktopMessageReactionConstants {
    static let actorUser = "user"
    static let actorAgent = "agent"
    static let regularWhitelist: [String] = ["👍", "🫶", "🎉", "❤️"]
    static let proactiveWhitelist: [String] = ["👍", "👎", "🫶", "🎉", "❤️"]
    static let dialogueFeaturesHeader = "X-Amber-Dialogue-Features"
    static let featureReplyRefV1 = "reply-ref-v1"
    static let featureReactionV1 = "reaction-v1"
    static let featureAttachmentsV1 = "attachments-v1"
    static let defaultFeaturesHeaderValue = "reply-ref-v1,reaction-v1,attachments-v1"
}

struct DesktopDialogueAttachmentInput: Codable, Equatable, Sendable {
    var relayId: String? = nil
    var mimeType: String
    var filename: String? = nil
    var dataBase64: String? = nil
    var caption: String? = nil
    var byteSize: Int64? = nil
    var text: String? = nil
}

struct DesktopDialogueAttachmentMeta: Codable, Equatable, Sendable {
    var relayId: String? = nil
    var mimeType: String
    var filename: String? = nil
    var byteSize: Int64 = 0
    var caption: String? = nil
}

struct DesktopDialogueFeatureSupport: Codable, Equatable, Sendable {
    var negotiated: Bool = false
    var replyRef: Bool = false
    var reaction: Bool = false
    var attachments: Bool = false
    var raw: [String] = []

    init(negotiated: Bool = false, replyRef: Bool = false, reaction: Bool = false, attachments: Bool = false, raw: [String] = []) {
        self.negotiated = negotiated
        self.replyRef = replyRef
        self.reaction = reaction
        self.attachments = attachments
        self.raw = raw
    }

    private enum CodingKeys: String, CodingKey { case negotiated, replyRef, reaction, attachments, raw }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(negotiated: try values.decode(Bool.self, forKey: .negotiated),
                  replyRef: try values.decode(Bool.self, forKey: .replyRef),
                  reaction: try values.decode(Bool.self, forKey: .reaction),
                  attachments: try values.decodeIfPresent(Bool.self, forKey: .attachments) ?? false,
                  raw: try values.decode([String].self, forKey: .raw))
    }

    static func parse(_ headerValue: String?) -> DesktopDialogueFeatureSupport {
        guard let trimmed = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return DesktopDialogueFeatureSupport()
        }
        var seen = Set<String>()
        var tokens: [String] = []
        for part in trimmed.split(separator: ",") {
            let tok = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !tok.isEmpty, seen.insert(tok).inserted {
                tokens.append(tok)
            }
        }
        return DesktopDialogueFeatureSupport(
            negotiated: true,
            replyRef: seen.contains(DesktopMessageReactionConstants.featureReplyRefV1),
            reaction: seen.contains(DesktopMessageReactionConstants.featureReactionV1),
            attachments: seen.contains(DesktopMessageReactionConstants.featureAttachmentsV1),
            raw: tokens.sorted()
        )
    }
}

struct DesktopMessageReactionState: Codable, Equatable, Sendable {
    var emoji: String
    var seq: Int64 = 0
    var updatedAtMs: Int64 = 0
    var sourceLedgerId: String = ""
}

struct DesktopMessageReactionRequest: Codable, Equatable, Sendable {
    var conversationId: String
    var originLedgerId: String
    var requestId: String
    var baseSeq: Int64
    var emoji: String?

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(conversationId, forKey: .conversationId)
        try c.encode(originLedgerId, forKey: .originLedgerId)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(baseSeq, forKey: .baseSeq)
        if let emoji {
            try c.encode(emoji, forKey: .emoji)
        } else {
            try c.encodeNil(forKey: .emoji)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, originLedgerId, requestId, baseSeq, emoji
    }
}

struct DesktopMessageReactionResult: Codable, Equatable, Sendable {
    var target: DesktopMessageOriginRef? = nil
    var conversationId: String = ""
    var originLedgerId: String = ""
    var eventId: String = ""
    var actor: String = DesktopMessageReactionConstants.actorUser
    var emoji: String? = nil
    var seq: Int64 = 0
    var updatedAtMs: Int64 = 0
    var replayed: Bool = false
    var unchanged: Bool = false
    var conflict: Bool = false
    var reactionEventId: String? = nil

    var resolvedTarget: DesktopMessageOriginRef {
        if let target, target.isValid { return target }
        return DesktopMessageOriginRef(conversationId: conversationId, originLedgerId: originLedgerId, eventId: eventId)
    }

    private enum CodingKeys: String, CodingKey {
        case target, conversationId, originLedgerId, eventId, actor, emoji, seq, updatedAtMs, replayed, unchanged, conflict, reactionEventId
    }

    init(
        target: DesktopMessageOriginRef? = nil,
        conversationId: String = "",
        originLedgerId: String = "",
        eventId: String = "",
        actor: String = DesktopMessageReactionConstants.actorUser,
        emoji: String? = nil,
        seq: Int64 = 0,
        updatedAtMs: Int64 = 0,
        replayed: Bool = false,
        unchanged: Bool = false,
        conflict: Bool = false,
        reactionEventId: String? = nil
    ) {
        self.target = target
        self.conversationId = conversationId
        self.originLedgerId = originLedgerId
        self.eventId = eventId
        self.actor = actor
        self.emoji = emoji
        self.seq = seq
        self.updatedAtMs = updatedAtMs
        self.replayed = replayed
        self.unchanged = unchanged
        self.conflict = conflict
        self.reactionEventId = reactionEventId
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        target = try c.decodeIfPresent(DesktopMessageOriginRef.self, forKey: .target)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId) ?? target?.conversationId ?? ""
        originLedgerId = try c.decodeIfPresent(String.self, forKey: .originLedgerId) ?? target?.originLedgerId ?? ""
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId) ?? target?.eventId ?? ""
        actor = try c.decodeIfPresent(String.self, forKey: .actor) ?? DesktopMessageReactionConstants.actorUser
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji)
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        replayed = try c.decodeIfPresent(Bool.self, forKey: .replayed) ?? false
        unchanged = try c.decodeIfPresent(Bool.self, forKey: .unchanged) ?? false
        conflict = try c.decodeIfPresent(Bool.self, forKey: .conflict) ?? false
        reactionEventId = try c.decodeIfPresent(String.self, forKey: .reactionEventId)
    }
}

struct DesktopMessageReactionConflictEnvelope: Codable, Equatable, Sendable {
    var error: String
    var current: DesktopMessageReactionResult
}

struct DesktopFoldedReactionEntry: Codable, Equatable, Sendable {
    var target: DesktopMessageOriginRef
    var actor: String
    var emoji: String?
    var seq: Int64
    var updatedAtMs: Int64
    var sourceLedgerId: String
}

/// Dual-ledger isolated reaction folding store (§5.2):
/// - Keys by `(conversationId, originLedgerId, eventId)` + `actor`, preventing same-eventId collision across ledgers.
/// - Overwrites only when `seq` increases within the same `sourceLedgerId` (never compares seq across independent ledgers).
/// - Holds folded reactions for targets not yet loaded in the viewport so they attach automatically when the message arrives.
/// - Tracks newly arrived visible events separately from history replay so only fresh visible reactions animate.
struct DesktopReactionFoldingLedger: Codable, Equatable, Sendable {
    var entries: [String: DesktopFoldedReactionEntry] = [:]
    var cursor: Int64 = 0
    var seenReactionEventIDs: [String] = []

    private enum CodingKeys: String, CodingKey {
        case entries, cursor, seenReactionEventIDs
    }

    static func key(target: DesktopMessageOriginRef, actor: String) -> String {
        "\(target.canonicalKey)|\(actor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    @discardableResult
    mutating func apply(
        reactionEventId: String?,
        target: DesktopMessageOriginRef,
        actor rawActor: String,
        emoji rawEmoji: String?,
        seq: Int64,
        updatedAtMs: Int64,
        sourceLedgerId: String,
        allowEqualSeq: Bool = false
    ) -> Bool {
        guard target.isValid else { return false }
        let eventKey = reactionEventId.map { "\(sourceLedgerId.utf8.count):\(sourceLedgerId)\($0)" }
        if let eventKey, seenReactionEventIDs.contains(eventKey) {
            return false
        }
        let actor = rawActor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard actor == "user" || actor == "agent", sourceLedgerId == target.originLedgerId else { return false }
        let emoji = rawEmoji?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let emoji, !DesktopMessageReactionConstants.proactiveWhitelist.contains(emoji) { return false }
        let storageKey = Self.key(target: target, actor: actor)
        if let existing = entries[storageKey] {
            if existing.sourceLedgerId == sourceLedgerId {
                if allowEqualSeq {
                    if seq < existing.seq { return false }
                } else {
                    if seq <= existing.seq { return false }
                }
            } else if updatedAtMs < existing.updatedAtMs {
                return false
            }
        }
        entries[storageKey] = DesktopFoldedReactionEntry(
            target: target,
            actor: actor,
            emoji: emoji,
            seq: seq,
            updatedAtMs: updatedAtMs,
            sourceLedgerId: sourceLedgerId
        )
        if let eventKey {
            seenReactionEventIDs.append(eventKey)
            if seenReactionEventIDs.count > 500 {
                seenReactionEventIDs.removeFirst(seenReactionEventIDs.count - 500)
            }
        }
        return true
    }

    func reactions(for target: DesktopMessageOriginRef) -> [String: DesktopMessageReactionState] {
        guard target.isValid else { return [:] }
        var out: [String: DesktopMessageReactionState] = [:]
        for actor in [DesktopMessageReactionConstants.actorUser, DesktopMessageReactionConstants.actorAgent] {
            if let entry = entries[Self.key(target: target, actor: actor)],
               let emoji = entry.emoji?.trimmingCharacters(in: .whitespacesAndNewlines),
               !emoji.isEmpty {
                out[actor] = DesktopMessageReactionState(
                    emoji: emoji,
                    seq: entry.seq,
                    updatedAtMs: entry.updatedAtMs,
                    sourceLedgerId: entry.sourceLedgerId
                )
            }
        }
        return out
    }

    func currentSeq(for target: DesktopMessageOriginRef, actor: String = DesktopMessageReactionConstants.actorUser) -> Int64 {
        entries[Self.key(target: target, actor: actor)]?.seq ?? 0
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct DesktopMessageInteractionMetadata: Codable, Equatable, Sendable {
    var originRef: DesktopMessageOriginRef? = nil
    var replyTo: DesktopReplyTo? = nil
    var reactions: [String: DesktopMessageReactionState] = [:]
    var botRelay: DesktopBotRelayMetadata? = nil

    var isEmpty: Bool { originRef == nil && replyTo == nil && reactions.isEmpty && botRelay == nil }
}

/// Atomic sidecar persisting `originRef`, `replyTo`, and `reactions` per `(conversationID, messageID)`
/// alongside KMP conversation storage without altering KMP `Shared.framework` ABI.
final class DesktopMessageInteractionSidecarStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var cache: [String: [String: DesktopMessageInteractionMetadata]]?

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("message-interactions-v1.json")
    }

    func record(conversation: DesktopConversation) throws {
        lock.lock()
        defer { lock.unlock() }
        var root = loadLocked()
        let convKey = conversation.id.uuidString.lowercased()
        let variantKeys = Set(conversation.messages.flatMap(\.variantIDs).map { $0.uuidString.lowercased() })
        let prior = root[convKey] ?? [:]
        var byMessage = prior.filter { variantKeys.contains($0.key) }
        for message in conversation.messages {
            let meta = DesktopMessageInteractionMetadata(
                originRef: message.originRef,
                replyTo: message.replyTo,
                reactions: message.reactions,
                botRelay: message.botRelay
            )
            byMessage[message.id.uuidString.lowercased()] = meta.isEmpty ? nil : meta
        }
        guard byMessage != prior else { return }
        if byMessage.isEmpty {
            root.removeValue(forKey: convKey)
        } else {
            root[convKey] = byMessage
        }
        try persistLocked(root)
    }

    func hydrate(_ conversation: DesktopConversation) -> DesktopConversation {
        lock.lock()
        defer { lock.unlock() }
        let root = loadLocked()
        let convKey = conversation.id.uuidString.lowercased()
        guard let byMessage = root[convKey], !byMessage.isEmpty else { return conversation }
        var copy = conversation
        for idx in copy.messages.indices {
            let msgKey = copy.messages[idx].id.uuidString.lowercased()
            guard let meta = byMessage[msgKey] else { continue }
            if copy.messages[idx].originRef == nil { copy.messages[idx].originRef = meta.originRef }
            if copy.messages[idx].replyTo == nil { copy.messages[idx].replyTo = meta.replyTo }
            if copy.messages[idx].reactions.isEmpty { copy.messages[idx].reactions = meta.reactions }
            if copy.messages[idx].botRelay == nil { copy.messages[idx].botRelay = meta.botRelay }
        }
        return copy
    }

    func removeConversation(_ id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var root = loadLocked()
        let convKey = id.uuidString.lowercased()
        if root.removeValue(forKey: convKey) != nil {
            try persistLocked(root)
        }
    }

    private func loadLocked() -> [String: [String: DesktopMessageInteractionMetadata]] {
        if let cache { return cache }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [String: DesktopMessageInteractionMetadata]].self, from: data) else {
            cache = [:]
            return [:]
        }
        cache = decoded
        return decoded
    }

    private func persistLocked(_ root: [String: [String: DesktopMessageInteractionMetadata]]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(root).write(to: fileURL, options: .atomic)
        cache = root
    }
}

struct DesktopMessage: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var role: DesktopMessageRole
    var text: String
    var reasoning = ""
    var state: DesktopMessageState = .complete
    var canonicalJSON: String? {
        didSet { hasVoiceCallKey = Self.containsVoiceCallKey(canonicalJSON) }
    }
    // Ordinary history rows have no call metadata. Check once when their source changes.
    private var hasVoiceCallKey: Bool
    var unsupportedPartCount = 0
    var variantIDs: [UUID] = []
    var editableTextPartIndex: Int?
    var editableText: String?
    var estimatedTokens: Int?
    var images: [DesktopMessageImage] = []
    var videos: [DesktopVideoMedia] = []
    var audios: [DesktopAudioMedia] = []
    var tools: [DesktopToolCall] = []
    var parts: [DesktopMessageContentPart] = []
    func resolvedOrigin(in conversationID: UUID) -> DesktopMessageOriginRef {
        let localID = conversationID.uuidString.lowercased()
        return originRef ?? DesktopMessageOriginRef(
            conversationId: localID, originLedgerId: "local:\(localID)", eventId: id.uuidString.lowercased()
        )
    }

    var originRef: DesktopMessageOriginRef? = nil
    var replyTo: DesktopReplyTo? = nil
    var reactions: [String: DesktopMessageReactionState] = [:]
    var botRelay: DesktopBotRelayMetadata? = nil
    /// Marks internal user trigger messages (such as Codex Realtime main-brain delegations)
    /// that stay in LLM context while remaining hidden from the visible chat transcript.
    var isHiddenFromTimeline = false

    private static let voiceDelegationKey = "amber.voice_delegation_item_id"
    private static let voiceCallIDKey = "amber.voice_call_id"
    private static let voiceCallKindKey = "amber.voice_call_kind"
    private static let voiceCallTimestampKey = "amber.voice_call_ts"
    private static let voiceCallDurationKey = "amber.voice_call_duration_seconds"
    private static let voiceCallTurnCountKey = "amber.voice_call_turn_count"
    private static let voiceCallPreviewKey = "amber.voice_call_preview_lines"
    private static let voiceCallTranscriptKind = "transcript"
    private static let voiceCallSummaryKind = "summary_card"

    mutating func markVoiceDelegation(itemId: String) throws {
        // Provider-generated triggers are single text messages. Keep the marker in the
        // canonical text part so KMP storage, exports and iOS all see the same metadata.
        var root: [String: Any] = ["id": id.uuidString.lowercased(), "role": "user"]
        if let canonicalJSON {
            guard let decoded = try JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any] else {
                throw DesktopRuntimeError.message("无法保存语音委派消息。")
            }
            root = decoded
        }
        var parts = root["parts"] as? [[String: Any]] ?? [["type": "text", "text": text]]
        guard let index = parts.firstIndex(where: { $0["type"] as? String == "text" }) else {
            throw DesktopRuntimeError.message("语音委派缺少文本。")
        }
        var metadata = parts[index]["metadata"] as? [String: Any] ?? [:]
        metadata[Self.voiceDelegationKey] = itemId
        parts[index]["metadata"] = metadata
        root["parts"] = parts
        canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
        isHiddenFromTimeline = true
    }

    mutating func markVoiceCallTranscript(callID: String, timestamp: Date = Date()) {
        let trimmedCallID = callID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCallID.isEmpty else { return }
        let tsMs = String(Int64((timestamp.timeIntervalSince1970 * 1000).rounded()))
        applyCanonicalTextMetadata([
            Self.voiceCallIDKey: trimmedCallID,
            Self.voiceCallKindKey: Self.voiceCallTranscriptKind,
            Self.voiceCallTimestampKey: tsMs
        ])
    }

    mutating func markCascadedSpokenReply(callID: String) {
        guard role == .assistant, tools.isEmpty, images.isEmpty, videos.isEmpty,
              audios.isEmpty, unsupportedPartCount == 0,
              !IOSIntelligentUIPayloadDetector.mayContainTaskUI(in: text) else { return }
        markVoiceCallTranscript(callID: callID)
    }

    mutating func updateTextPreservingVoiceCallMetadata(_ newText: String) {
        let existingCallID = voiceCallTranscriptID
        let existingTimestamp = voiceCallTranscriptTimestamp
        parts = [.text(newText)]
        editableText = newText
        text = newText
        if let existingCallID {
            canonicalJSON = nil
            markVoiceCallTranscript(callID: existingCallID, timestamp: existingTimestamp ?? Date())
        } else {
            canonicalJSON = nil
        }
    }

    static func voiceCallSummaryMessage(
        id: UUID = UUID(),
        summary: DesktopVoiceCallSummary
    ) -> DesktopMessage {
        var message = DesktopMessage(
            id: id,
            role: .assistant,
            text: summary.fallbackTimelineText,
            state: .complete
        )
        message.applyVoiceCallSummary(summary)
        return message
    }

    mutating func applyVoiceCallSummary(_ summary: DesktopVoiceCallSummary) {
        let fallbackText = summary.fallbackTimelineText
        text = fallbackText
        editableText = fallbackText
        parts = [.text(fallbackText)]
        canonicalJSON = nil
        let previewJSON: String
        if let data = try? JSONEncoder().encode(summary.previewLines),
           let encoded = String(data: data, encoding: .utf8) {
            previewJSON = encoded
        } else {
            previewJSON = "[]"
        }
        applyCanonicalTextMetadata([
            Self.voiceCallIDKey: summary.callID,
            Self.voiceCallKindKey: Self.voiceCallSummaryKind,
            Self.voiceCallDurationKey: String(max(0, summary.durationSeconds)),
            Self.voiceCallTurnCountKey: String(max(0, summary.turnCount)),
            Self.voiceCallPreviewKey: previewJSON
        ])
    }

    var voiceCallTranscriptID: String? {
        guard let meta = canonicalVoiceCallMetadata(),
              meta[Self.voiceCallKindKey] as? String == Self.voiceCallTranscriptKind,
              let callID = (meta[Self.voiceCallIDKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !callID.isEmpty else {
            return nil
        }
        return callID
    }

    var isVoiceCallTranscript: Bool { voiceCallTranscriptID != nil }

    var voiceCallTranscriptTimestamp: Date? {
        guard let meta = canonicalVoiceCallMetadata(),
              let raw = meta[Self.voiceCallTimestampKey] as? String,
              let ms = Double(raw) else {
            return nil
        }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }

    var voiceCallSummary: DesktopVoiceCallSummary? {
        guard let meta = canonicalVoiceCallMetadata(),
              let kind = meta[Self.voiceCallKindKey] as? String,
              kind == Self.voiceCallSummaryKind || kind == "summary",
              let callID = (meta[Self.voiceCallIDKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !callID.isEmpty else {
            return nil
        }
        let durationSeconds = (meta[Self.voiceCallDurationKey] as? String).flatMap(Int.init)
            ?? (meta[Self.voiceCallDurationKey] as? Int)
            ?? 0
        let turnCount = (meta[Self.voiceCallTurnCountKey] as? String).flatMap(Int.init)
            ?? (meta[Self.voiceCallTurnCountKey] as? Int)
            ?? 0
        let previewLines: [DesktopVoiceCallPreviewLine]
        if let rawPreview = (meta[Self.voiceCallPreviewKey] ?? meta["amber.voice_call_preview"]) as? String,
           let data = rawPreview.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([DesktopVoiceCallPreviewLine].self, from: data) {
            previewLines = decoded
        } else {
            previewLines = []
        }
        return DesktopVoiceCallSummary(
            callID: callID,
            durationSeconds: max(0, durationSeconds),
            turnCount: max(0, turnCount),
            previewLines: previewLines
        )
    }

    var isVoiceCallSummary: Bool { voiceCallSummary != nil }

    static func crossDeviceCardMessage(
        id: UUID = UUID(),
        card: CrossDeviceCard
    ) -> DesktopMessage {
        var message = DesktopMessage(
            id: id,
            role: .assistant,
            text: card.agentReadableText(),
            state: .complete
        )
        message.applyCrossDeviceCard(card)
        return message
    }

    mutating func applyCrossDeviceCard(_ card: CrossDeviceCard) {
        text = card.agentReadableText()
        parts = [.text(text)]
        if let json = card.encodedJSONString() {
            applyCanonicalTextMetadata([CrossDeviceCard.metadataKey: json])
        }
    }

    var crossDeviceCard: CrossDeviceCard? {
        guard let canonicalJSON,
              canonicalJSON.contains(CrossDeviceCard.metadataKey),
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        for part in parts where part["type"] as? String == "text" {
            if let metadata = part["metadata"] as? [String: Any],
               let raw = metadata[CrossDeviceCard.metadataKey] as? String,
               let card = CrossDeviceCard.decode(fromJSONString: raw) {
                return card
            }
        }
        return nil
    }

    var isCrossDeviceCard: Bool { crossDeviceCard != nil || orchestrationCard != nil }

    static func crossDeviceScreenVideoMessage(
        id: UUID = UUID(),
        card: CrossDeviceCard,
        video: DesktopScreenCardVideoPayload
    ) -> DesktopMessage {
        var message = DesktopMessage(
            id: id,
            role: .assistant,
            text: Self.screenVideoAgentReadableText(card: card, video: video),
            state: .complete
        )
        message.applyCrossDeviceScreenVideoCard(card, video: video)
        return message
    }

    mutating func applyCrossDeviceScreenVideoCard(_ card: CrossDeviceCard, video: DesktopScreenCardVideoPayload) {
        text = Self.screenVideoAgentReadableText(card: card, video: video)
        parts = [.text(text)]
        if let json = DesktopScreenCardVideoPayload.encodeMergedScreenCardJSON(card: card, video: video) {
            applyCanonicalTextMetadata([CrossDeviceCard.metadataKey: json])
        }
    }

    var crossDeviceScreenVideoPayload: DesktopScreenCardVideoPayload? {
        guard let canonicalJSON,
              canonicalJSON.contains(CrossDeviceCard.metadataKey),
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        for part in parts where part["type"] as? String == "text" {
            if let metadata = part["metadata"] as? [String: Any],
               let raw = metadata[CrossDeviceCard.metadataKey] as? String,
               let video = DesktopScreenCardVideoPayload.decode(fromCardJSON: raw) {
                return video
            }
        }
        return nil
    }

    private static func screenVideoAgentReadableText(card: CrossDeviceCard, video: DesktopScreenCardVideoPayload) -> String {
        var lines = ["[跨设备屏幕录制 · \(card.sourceDeviceName)] \(card.title)"]
        if let ms = video.durationMs, ms > 0 {
            let secs = max(1, Int((Double(ms) / 1_000.0).rounded()))
            lines.append("时长：\(secs) 秒")
        }
        if let ref = video.videoRef, !ref.isEmpty {
            lines.append("视频：\(ref)")
        }
        if let poster = video.posterRef, !poster.isEmpty {
            lines.append("封面：\(poster)")
        }
        return lines.joined(separator: "\n")
    }

    static func orchestrationCardMessage(
        id: UUID = UUID(),
        card: DesktopOrchestrationCard
    ) -> DesktopMessage {
        var message = DesktopMessage(
            id: id,
            role: .assistant,
            text: card.agentReadableText(),
            state: .complete
        )
        message.applyOrchestrationCard(card)
        return message
    }

    mutating func applyOrchestrationCard(_ card: DesktopOrchestrationCard) {
        text = card.agentReadableText()
        parts = [.text(text)]
        if let json = card.encodedJSONString() {
            applyCanonicalTextMetadata([CrossDeviceCard.metadataKey: json])
        }
    }

    var orchestrationCard: DesktopOrchestrationCard? {
        guard let canonicalJSON,
              canonicalJSON.contains(CrossDeviceCard.metadataKey),
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        for part in parts where part["type"] as? String == "text" {
            if let metadata = part["metadata"] as? [String: Any],
               let raw = metadata[CrossDeviceCard.metadataKey] as? String,
               let card = DesktopOrchestrationCard.decode(fromJSONString: raw) {
                return card
            }
        }
        return nil
    }

    var isOrchestrationCard: Bool { orchestrationCard != nil }

    private static func containsVoiceCallKey(_ json: String?) -> Bool {
        json?.contains(voiceCallIDKey) == true
    }

    private func canonicalVoiceCallMetadata() -> [String: Any]? {
        guard hasVoiceCallKey, let canonicalJSON,
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        for part in parts where part["type"] as? String == "text" {
            if let metadata = part["metadata"] as? [String: Any], metadata[Self.voiceCallIDKey] != nil {
                return metadata
            }
        }
        return nil
    }

    private mutating func applyCanonicalTextMetadata(_ entries: [String: String]) {
        var root: [String: Any] = ["id": id.uuidString.lowercased(), "role": role.rawValue]
        if let canonicalJSON,
           let decoded = (try? JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8))) as? [String: Any] {
            root = decoded
        }
        var rawParts = root["parts"] as? [[String: Any]] ?? [["type": "text", "text": text]]
        let textIndex: Int
        if let existing = rawParts.firstIndex(where: { $0["type"] as? String == "text" }) {
            textIndex = existing
        } else {
            rawParts.insert(["type": "text", "text": text], at: 0)
            textIndex = 0
        }
        var metadata = rawParts[textIndex]["metadata"] as? [String: Any] ?? [:]
        for (key, value) in entries {
            metadata[key] = value
        }
        rawParts[textIndex]["metadata"] = metadata
        root["parts"] = rawParts
        if let data = try? JSONSerialization.data(withJSONObject: root) {
            canonicalJSON = String(decoding: data, as: UTF8.self)
        }
    }

    var variantIndex: Int { variantIDs.firstIndex(of: id) ?? 0 }
    var variantCount: Int { max(1, variantIDs.count) }
    var canEdit: Bool { role == .user && (editableTextPartIndex != nil || canonicalJSON == nil) }
    var textForEditing: String { editableText ?? text }

    init(id: UUID = UUID(), role: DesktopMessageRole, text: String, reasoning: String = "",
         state: DesktopMessageState = .complete, canonicalJSON: String? = nil, unsupportedPartCount: Int = 0,
         variantIDs: [UUID] = [], editableTextPartIndex: Int? = nil, editableText: String? = nil,
         estimatedTokens: Int? = nil, images: [DesktopMessageImage] = [], videos: [DesktopVideoMedia] = [],
         audios: [DesktopAudioMedia] = [], tools: [DesktopToolCall] = [],
         parts: [DesktopMessageContentPart] = [],
         originRef: DesktopMessageOriginRef? = nil,
         replyTo: DesktopReplyTo? = nil,
         reactions: [String: DesktopMessageReactionState] = [:],
         botRelay: DesktopBotRelayMetadata? = nil,
         isHiddenFromTimeline: Bool = false) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.state = state
        self.canonicalJSON = canonicalJSON
        hasVoiceCallKey = Self.containsVoiceCallKey(canonicalJSON)
        self.unsupportedPartCount = unsupportedPartCount
        self.variantIDs = variantIDs
        self.editableTextPartIndex = editableTextPartIndex
        self.editableText = editableText
        self.estimatedTokens = estimatedTokens
        self.images = images
        self.videos = videos
        self.audios = audios
        self.tools = tools
        self.parts = parts
        self.originRef = originRef
        self.replyTo = replyTo
        self.reactions = reactions
        self.botRelay = botRelay
        self.isHiddenFromTimeline = isHiddenFromTimeline
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, text, reasoning, state, canonicalJSON, unsupportedPartCount
        case variantIDs, editableTextPartIndex, editableText, estimatedTokens
        case images, videos, audios, tools, parts, originRef, replyTo, reactions, botRelay
        case isHiddenFromTimeline
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(DesktopMessageRole.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        reasoning = try container.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
        state = try container.decodeIfPresent(DesktopMessageState.self, forKey: .state) ?? .complete
        canonicalJSON = try container.decodeIfPresent(String.self, forKey: .canonicalJSON)
        hasVoiceCallKey = Self.containsVoiceCallKey(canonicalJSON)
        unsupportedPartCount = try container.decodeIfPresent(Int.self, forKey: .unsupportedPartCount) ?? 0
        variantIDs = try container.decodeIfPresent([UUID].self, forKey: .variantIDs) ?? []
        editableTextPartIndex = try container.decodeIfPresent(Int.self, forKey: .editableTextPartIndex)
        editableText = try container.decodeIfPresent(String.self, forKey: .editableText)
        estimatedTokens = try container.decodeIfPresent(Int.self, forKey: .estimatedTokens)
        images = try container.decodeIfPresent([DesktopMessageImage].self, forKey: .images) ?? []
        videos = try container.decodeIfPresent([DesktopVideoMedia].self, forKey: .videos) ?? []
        audios = try container.decodeIfPresent([DesktopAudioMedia].self, forKey: .audios) ?? []
        tools = try container.decodeIfPresent([DesktopToolCall].self, forKey: .tools) ?? []
        parts = try container.decodeIfPresent([DesktopMessageContentPart].self, forKey: .parts) ?? []
        originRef = try container.decodeIfPresent(DesktopMessageOriginRef.self, forKey: .originRef)
        replyTo = try container.decodeIfPresent(DesktopReplyTo.self, forKey: .replyTo)
        reactions = try container.decodeIfPresent([String: DesktopMessageReactionState].self, forKey: .reactions) ?? [:]
        botRelay = try container.decodeIfPresent(DesktopBotRelayMetadata.self, forKey: .botRelay)
        isHiddenFromTimeline = try container.decodeIfPresent(Bool.self, forKey: .isHiddenFromTimeline) ?? false
        if role == .user, let canonicalJSON, canonicalJSON.contains(Self.voiceDelegationKey),
           let root = try? JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any],
           let parts = root["parts"] as? [[String: Any]] {
            isHiddenFromTimeline = isHiddenFromTimeline || parts.contains { part in
                guard part["type"] as? String == "text",
                      let value = (part["metadata"] as? [String: Any])?[Self.voiceDelegationKey] as? String else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(text, forKey: .text)
        try container.encode(reasoning, forKey: .reasoning)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(canonicalJSON, forKey: .canonicalJSON)
        try container.encode(unsupportedPartCount, forKey: .unsupportedPartCount)
        try container.encode(variantIDs, forKey: .variantIDs)
        try container.encodeIfPresent(editableTextPartIndex, forKey: .editableTextPartIndex)
        try container.encodeIfPresent(editableText, forKey: .editableText)
        try container.encodeIfPresent(estimatedTokens, forKey: .estimatedTokens)
        try container.encode(images, forKey: .images)
        if !videos.isEmpty { try container.encode(videos, forKey: .videos) }
        if !audios.isEmpty { try container.encode(audios, forKey: .audios) }
        try container.encode(tools, forKey: .tools)
        if !parts.isEmpty { try container.encode(parts, forKey: .parts) }
        try container.encodeIfPresent(originRef, forKey: .originRef)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        if !reactions.isEmpty { try container.encode(reactions, forKey: .reactions) }
        try container.encodeIfPresent(botRelay, forKey: .botRelay)
        if isHiddenFromTimeline { try container.encode(true, forKey: .isHiddenFromTimeline) }
    }

    /// Ordered content parts preserving the exact sequence of text, images, media, and tools across
    /// streaming updates (`canonicalJSON`) and persistence reloads.
    var orderedContentParts: [DesktopMessageContentPart] {
        if let canonicalJSON,
           let parsed = Self.parseCanonicalParts(from: canonicalJSON, fallbackTools: tools),
           !parsed.isEmpty {
            let joinedText = parsed.compactMap { $0.kind == .text ? $0.text : nil }.joined()
            if joinedText == text || text.isEmpty {
                return parsed
            }
        }
        if !parts.isEmpty {
            let joinedText = parts.compactMap { $0.kind == .text ? $0.text : nil }.joined()
            if joinedText == text || text.isEmpty {
                return parts
            }
        }
        var fallback: [DesktopMessageContentPart] = []
        if !reasoning.isEmpty { fallback.append(.reasoning(reasoning)) }
        if !text.isEmpty { fallback.append(.text(text)) }
        for tool in tools { fallback.append(.tool(tool)) }
        for image in images { fallback.append(.image(image)) }
        for video in videos { fallback.append(.video(video)) }
        for audio in audios { fallback.append(.audio(audio)) }
        return fallback
    }

    private static func parseCanonicalParts(from jsonString: String, fallbackTools: [DesktopToolCall]) -> [DesktopMessageContentPart]? {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawParts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        var toolsByID: [String: DesktopToolCall] = [:]
        for tool in fallbackTools where toolsByID[tool.id] == nil {
            toolsByID[tool.id] = tool
        }
        var result: [DesktopMessageContentPart] = []
        for part in rawParts {
            guard let type = part["type"] as? String else { continue }
            let metadata = part["metadata"] as? [String: Any]
            switch type {
            case "text":
                if let textValue = part["text"] as? String, !textValue.isEmpty {
                    result.append(.text(textValue))
                }
                for image in parseSearchMetadataImages(metadata) {
                    result.append(.image(image))
                }
            case "reasoning":
                if let reasoningValue = part["reasoning"] as? String, !reasoningValue.isEmpty {
                    result.append(.reasoning(reasoningValue))
                }
            case "image":
                if let url = part["url"] as? String, !url.isEmpty {
                    result.append(.image(DesktopMessageImage(
                        url: url,
                        name: metadataString(metadata, "fileName"),
                        title: metadataString(metadata, "app.amber.media.title"),
                        sourceURL: metadataString(metadata, "app.amber.media.sourceURL")
                    )))
                }
            case "video":
                if let url = part["url"] as? String, !url.isEmpty {
                    result.append(.video(DesktopVideoMedia(
                        url: url,
                        title: metadataString(metadata, "app.amber.media.title") ?? metadataString(metadata, "fileName"),
                        posterURL: metadataString(metadata, "app.amber.media.posterURL"),
                        sourceURL: metadataString(metadata, "app.amber.media.sourceURL")
                    )))
                }
            case "audio":
                if let url = part["url"] as? String, !url.isEmpty {
                    let fileName = (part["fileName"] as? String) ?? ""
                    result.append(.audio(DesktopAudioMedia(
                        url: url,
                        fileName: fileName,
                        title: metadataString(metadata, "app.amber.media.title") ?? (fileName.isEmpty ? nil : fileName)
                    )))
                }
            case "tool":
                let callID = (part["toolCallId"] as? String) ?? ""
                if let existing = toolsByID[callID] {
                    result.append(.tool(existing))
                } else {
                    let toolName = (part["toolName"] as? String) ?? ""
                    let input = (part["input"] as? String) ?? ""
                    let rawOutputs = (part["output"] as? [[String: Any]]) ?? []
                    var outputLines: [String] = []
                    var toolImages: [DesktopMessageImage] = []
                    var toolVideos: [DesktopVideoMedia] = []
                    var toolAudios: [DesktopAudioMedia] = []
                    for out in rawOutputs {
                        let outType = (out["type"] as? String) ?? ""
                        let outMeta = out["metadata"] as? [String: Any]
                        switch outType {
                        case "text":
                            if let t = out["text"] as? String { outputLines.append(t) }
                            toolImages.append(contentsOf: parseSearchMetadataImages(outMeta))
                        case "image":
                            outputLines.append("[图片]")
                            if let url = out["url"] as? String, !url.isEmpty {
                                toolImages.append(DesktopMessageImage(
                                    url: url,
                                    name: metadataString(outMeta, "fileName"),
                                    title: metadataString(outMeta, "app.amber.media.title"),
                                    sourceURL: metadataString(outMeta, "app.amber.media.sourceURL")
                                ))
                            }
                        case "video":
                            outputLines.append("[附件]")
                            if let url = out["url"] as? String, !url.isEmpty {
                                toolVideos.append(DesktopVideoMedia(
                                    url: url,
                                    title: metadataString(outMeta, "app.amber.media.title"),
                                    posterURL: metadataString(outMeta, "app.amber.media.posterURL"),
                                    sourceURL: metadataString(outMeta, "app.amber.media.sourceURL")
                                ))
                            }
                        case "audio":
                            outputLines.append("[附件]")
                            if let url = out["url"] as? String, !url.isEmpty {
                                let fn = (out["fileName"] as? String) ?? ""
                                toolAudios.append(DesktopAudioMedia(
                                    url: url,
                                    fileName: fn,
                                    title: metadataString(outMeta, "app.amber.media.title")
                                ))
                            }
                        default:
                            outputLines.append("[附件]")
                        }
                    }
                    result.append(.tool(DesktopToolCall(
                        id: callID,
                        name: toolName,
                        input: input,
                        output: outputLines.joined(separator: "\n"),
                        status: rawOutputs.isEmpty ? .running : .complete,
                        images: toolImages,
                        videos: toolVideos,
                        audios: toolAudios
                    )))
                }
            default:
                break
            }
        }
        return result
    }

    private static func metadataString(_ metadata: [String: Any]?, _ key: String) -> String? {
        guard let raw = metadata?[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseSearchMetadataImages(_ metadata: [String: Any]?) -> [DesktopMessageImage] {
        guard let raw = metadataString(metadata, "app.amber.media.images"),
              let data = raw.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { item in
            guard let url = metadataString(item, "url") else { return nil }
            return DesktopMessageImage(
                url: url,
                name: metadataString(item, "name") ?? metadataString(item, "alt"),
                title: metadataString(item, "title") ?? metadataString(item, "alt"),
                sourceURL: metadataString(item, "sourceURL")
            )
        }
    }
}

struct DesktopConversation: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var title = "新对话"
    var updatedAt = Date()
    var messages: [DesktopMessage] = []
    var isPinned = false
    var canonicalJSON: String?
}

struct DesktopConversationExport: Codable {
    var format = "amber.mac.conversation.v1"
    var conversation: DesktopConversation
}

enum DesktopRuntimeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

enum DesktopJSON {
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, from value: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: Data(value.utf8))
    }
}

// MARK: - Voice Call Summary Card & Transcript Models

struct DesktopVoiceCallPreviewLine: Codable, Equatable, Sendable {
    var role: DesktopMessageRole
    var text: String

    private enum CodingKeys: String, CodingKey { case role = "speaker", text }
}

extension DesktopVoiceCallPreviewLine {
    init(from decoder: Decoder) throws {
        enum LegacyKey: String, CodingKey { case role }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let speaker = try values.decodeIfPresent(DesktopMessageRole.self, forKey: .role) {
            role = speaker
        } else {
            role = try decoder.container(keyedBy: LegacyKey.self).decode(DesktopMessageRole.self, forKey: .role)
        }
        text = try values.decode(String.self, forKey: .text)
    }
}

struct DesktopVoiceCallSummary: Codable, Equatable, Identifiable, Sendable {
    var callID: String
    var durationSeconds: Int
    var turnCount: Int
    var previewLines: [DesktopVoiceCallPreviewLine]

    var id: String { callID }

    var formattedDuration: String {
        let clamped = max(0, durationSeconds)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    var fallbackTimelineText: String {
        "📞 语音通话 · \(formattedDuration)"
    }
}

struct DesktopVoiceCallTranscriptEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: DesktopMessageRole
    let text: String
    let timestamp: Date?
}

enum DesktopVoiceCallCardModel {
    /// Collects all persisted spoken transcript utterances belonging to `callID` in chronological order.
    static func transcriptEntries(
        forCallID callID: String,
        in messages: [DesktopMessage]
    ) -> [DesktopVoiceCallTranscriptEntry] {
        let trimmedID = callID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return [] }
        return messages.compactMap { message in
            guard message.voiceCallTranscriptID == trimmedID else { return nil }
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return DesktopVoiceCallTranscriptEntry(
                id: message.id,
                role: message.role,
                text: trimmed,
                timestamp: message.voiceCallTranscriptTimestamp
            )
        }
    }

    /// Builds up to `maxLines` truncated original-text preview lines without calling any model.
    static func previewLines(
        from entries: [DesktopVoiceCallTranscriptEntry],
        maxLines: Int = 2,
        maxCharsPerLine: Int = 72
    ) -> [DesktopVoiceCallPreviewLine] {
        guard maxLines > 0 else { return [] }
        return entries.prefix(maxLines).map { entry in
            let collapsed = entry.text
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped: String
            if collapsed.count > maxCharsPerLine {
                clipped = String(collapsed.prefix(max(1, maxCharsPerLine - 1))).trimmingCharacters(in: .whitespaces) + "…"
            } else {
                clipped = collapsed
            }
            return DesktopVoiceCallPreviewLine(role: entry.role, text: clipped)
        }
    }

    static func resolvedTurnCount(
        entries: [DesktopVoiceCallTranscriptEntry],
        reportedTurnCount: Int
    ) -> Int {
        let userTurns = entries.filter { $0.role == .user }.count
        let inferred = userTurns > 0 ? userTurns : (entries.isEmpty ? 0 : 1)
        return max(reportedTurnCount, inferred)
    }
}

extension DesktopMessage {
    /// Visible plain/markdown text with explicit assistant bubble split markers cleanly stripped.
    var plainDisplayText: String {
        role == .assistant
            ? stripAssistantBubbleSplitMarkers(text: text, stripIncompleteStreamingTail: state == .streaming)
            : text
    }
}
