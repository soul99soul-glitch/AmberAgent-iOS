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
    var isMagpieGateway: Bool?
    var lanPrimaryURL: String?
    var lanBackupURL: String?
    var publicTunnelURL: String?

    var usesMagpie: Bool {
        guard kind == .openAI, authMode == .apiKey else { return false }
        // Recognize the former preset without opting arbitrary custom providers on port 3425 in.
        return isMagpieGateway ?? (name == "Magpie（本机网关）" || baseURL == "http://127.0.0.1:3425/v1")
    }

    private var firstChatModel: DesktopModelConfiguration? {
        models.first { $0.enabled && !$0.hidden && $0.effectiveModelType == .chat }
    }

    // Preserve explicit task routes and legacy selections. Only chat is an implicit default.
    var selectedModel: DesktopModelConfiguration? {
        models.first { $0.id == selectedModelID && $0.enabled } ?? firstChatModel
    }

    mutating func repairChatSelection() {
        let current = selectedModel
        selectedModelID = current?.effectiveModelType == .chat ? current?.id : firstChatModel?.id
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
            repairChatSelection()
        }
    }

    init(id: UUID = UUID(), name: String, kind: DesktopProviderKind, baseURL: String, modelID: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        let model = DesktopModelConfiguration(modelID: modelID)
        models = [model]
        selectedModelID = model.effectiveModelType == .chat ? model.id : nil
        authMode = .apiKey
    }

    init(id: UUID = UUID(), name: String, kind: DesktopProviderKind, baseURL: String,
         models: [DesktopModelConfiguration], selectedModelID: UUID? = nil,
         authMode: DesktopProviderAuthMode = .apiKey, promptCaching: Bool = false) {
        self.id = id; self.name = name; self.kind = kind; self.baseURL = baseURL
        self.models = models
        self.selectedModelID = selectedModelID
        self.authMode = authMode; self.promptCaching = promptCaching
        repairChatSelection()
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, modelID, models, selectedModelID, authMode, promptCaching
        case isMagpieGateway, lanPrimaryURL, lanBackupURL, publicTunnelURL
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
        selectedModelID = try values.decodeIfPresent(UUID.self, forKey: .selectedModelID)
        authMode = try values.decodeIfPresent(DesktopProviderAuthMode.self, forKey: .authMode) ?? .apiKey
        promptCaching = try values.decodeIfPresent(Bool.self, forKey: .promptCaching) ?? false
        isMagpieGateway = try values.decodeIfPresent(Bool.self, forKey: .isMagpieGateway)
        lanPrimaryURL = try values.decodeIfPresent(String.self, forKey: .lanPrimaryURL)
        lanBackupURL = try values.decodeIfPresent(String.self, forKey: .lanBackupURL)
        publicTunnelURL = try values.decodeIfPresent(String.self, forKey: .publicTunnelURL)
        if selectedModelID == nil { selectedModelID = firstChatModel?.id }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(name, forKey: .name)
        try values.encode(kind, forKey: .kind); try values.encode(baseURL, forKey: .baseURL)
        try values.encode(models, forKey: .models); try values.encodeIfPresent(selectedModelID, forKey: .selectedModelID)
        try values.encode(authMode, forKey: .authMode)
        if promptCaching { try values.encode(true, forKey: .promptCaching) }
        try values.encodeIfPresent(isMagpieGateway, forKey: .isMagpieGateway)
        try values.encodeIfPresent(lanPrimaryURL, forKey: .lanPrimaryURL)
        try values.encodeIfPresent(lanBackupURL, forKey: .lanBackupURL)
        try values.encodeIfPresent(publicTunnelURL, forKey: .publicTunnelURL)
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
    var mimeType: String? = nil
    var fileSizeBytes: Int64? = nil
    var durationSeconds: Double? = nil

    init(
        url: String,
        title: String? = nil,
        posterURL: String? = nil,
        sourceURL: String? = nil,
        mimeType: String? = nil,
        fileSizeBytes: Int64? = nil,
        durationSeconds: Double? = nil
    ) {
        self.url = url
        self.title = title
        self.posterURL = posterURL
        self.sourceURL = sourceURL
        self.mimeType = mimeType
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if !url.hasPrefix("data:"), let parsed = URL(string: url), !parsed.lastPathComponent.isEmpty, parsed.lastPathComponent != "/" {
            return parsed.lastPathComponent
        }
        return "视频"
    }
}

struct DesktopAudioMedia: Codable, Equatable, Sendable {
    var voiceTranscript: String?
    var voice: VoiceClip? {
        guard let text = voiceTranscript, let durationSeconds, (1...60).contains(durationSeconds),
              let url = URL(string: url) else { return nil }
        return VoiceClip(url: url, seconds: Int(durationSeconds), transcript: text)
    }
    let url: String
    var fileName: String = ""
    var title: String? = nil
    var mimeType: String? = nil
    var fileSizeBytes: Int64? = nil
    var durationSeconds: Double? = nil

    init(
        url: String,
        fileName: String = "",
        title: String? = nil,
        mimeType: String? = nil,
        fileSizeBytes: Int64? = nil,
        durationSeconds: Double? = nil
    ) {
        self.url = url
        self.fileName = fileName
        self.title = title
        self.mimeType = mimeType
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        let trimmedFile = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFile.isEmpty { return trimmedFile }
        if !url.hasPrefix("data:"), let parsed = URL(string: url), !parsed.lastPathComponent.isEmpty, parsed.lastPathComponent != "/" {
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
    var genUiSurfaceJSON: String? = nil

    init(id: String, name: String, input: String = "", output: String = "", status: Status = .complete,
         images: [DesktopMessageImage] = [], videos: [DesktopVideoMedia] = [], audios: [DesktopAudioMedia] = [],
         genUiSurfaceJSON: String? = nil) {
        self.id = id
        self.name = name
        self.input = input
        self.output = output
        self.status = status
        self.images = images
        self.videos = videos
        self.audios = audios
        self.genUiSurfaceJSON = genUiSurfaceJSON
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, input, output, status, images, videos, audios, genUiSurfaceJSON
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
        genUiSurfaceJSON = try container.decodeIfPresent(String.self, forKey: .genUiSurfaceJSON)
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
        if let genUiSurfaceJSON { try container.encode(genUiSurfaceJSON, forKey: .genUiSurfaceJSON) }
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
    var genUiSurfaceJSON: String? = nil
    var genUiEventJSON: String? = nil

    static func text(_ value: String, genUiSurfaceJSON: String? = nil, genUiEventJSON: String? = nil) -> Self {
        Self(kind: .text, text: value, genUiSurfaceJSON: genUiSurfaceJSON, genUiEventJSON: genUiEventJSON)
    }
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
    case genUiSurface(surfaceJSON: String, fallback: String, toolCallID: String?)
}

struct DesktopMessage: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var role: DesktopMessageRole
    var text: String
    var reasoning = ""
    /// Variants share a timeline slot and its presentation state.
    var rowIdentity: UUID { variantIDs.first ?? id }
    var state: DesktopMessageState = .complete
    // Display projection only. Preserve the text boundary when removing hidden tools.
    var hasTrailingHiddenTool = false
    var canonicalJSON: String? {
        didSet {
            scheduledSurface = Self.scheduledSurface(in: canonicalJSON, id: id)
            canonicalFlags = CanonicalFlags.scan(canonicalJSON)
            parsedCanonicalCreatedAt = Self.parseCanonicalCreatedAt(canonicalJSON)
        }
    }
    // Derived only from canonicalJSON. Normal rows skip repeated metadata scans during projection.
    private var canonicalFlags: CanonicalFlags
    var hasScheduledCard: Bool { canonicalFlags.contains(.schedule) }
    private(set) var scheduledSurface: GenUINativeSurface?

    private static let scheduledRunKey = "amber.schedule.run"
    private static func scheduledSurface(in raw: String?, id: UUID) -> GenUINativeSurface? {
        guard let raw, raw.contains(scheduledRunKey),
              let root = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else { return nil }
        for part in parts where part["type"] as? String == "text" {
            guard let meta = part["metadata"] as? [String: Any], meta[scheduledRunKey] != nil,
                  let encoded = metadataRawJSON(meta, GenUINativeSurface.metadataKey) else { continue }
            return ScheduledCardTemplate.snapshot(encoded, messageID: id.uuidString)
        }
        return nil
    }

    func scheduledReceipt(for run: ScheduledCardRun) -> ScheduledCardReceipt? {
        guard role == .assistant, let canonicalJSON, canonicalJSON.contains(ScheduledCardReceipt.key),
              let root = try? JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else { return nil }
        for part in parts where part["type"] as? String == "tool" && part["toolName"] as? String == GenUINativeSurface.renderNativeToolName {
            guard let callID = part["toolCallId"] as? String, let outputs = part["output"] as? [[String: Any]] else { continue }
            for out in outputs {
                guard let metadata = out["metadata"] as? [String: Any],
                      metadata[ScheduledCardReceipt.terminalKey] as? String == run.runID,
                      let raw = Self.metadataRawJSON(metadata, ScheduledCardReceipt.key),
                      let receipt = ScheduledCardReceipt.read(raw, taskID: run.taskID, runID: run.runID, callID: callID)
                else { continue }
                return receipt
            }
        }
        return nil
    }

    // A plain response can still contain an interactive fence, even without the render tool.
    mutating func markScheduledMarkdown(runID: String) {
        guard role == .assistant, !hasScheduledCard, IOSIntelligentUIPayloadDetector.mayContainTaskUI(in: text) else { return }
        applyCanonicalTextMetadata([Self.scheduledRunKey: runID])
    }

    mutating func attachScheduledCard(_ receipt: ScheduledCardReceipt) -> Bool {
        guard role == .assistant, state == .complete, let raw = receipt.snapshotJSON(messageID: id.uuidString) else { return false }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = receipt.surface.fallback }
        applyCanonicalTextMetadata([Self.scheduledRunKey: receipt.runID, GenUINativeSurface.metadataKey: raw])
        guard scheduledSurface != nil else { return false }
        parts = Self.parseCanonicalParts(from: canonicalJSON ?? "", fallbackTools: tools) ?? parts
        return true
    }

    private struct CanonicalFlags: OptionSet, Sendable {
        let rawValue: UInt8
        static let voice = Self(rawValue: 1 << 0)
        static let card = Self(rawValue: 1 << 1)
        static let remote = Self(rawValue: 1 << 2)
        static let submission = Self(rawValue: 1 << 3)
        static let event = Self(rawValue: 1 << 4)
        static let schedule = Self(rawValue: 1 << 5)

        private static let keys: [(Data, Self)] = [
            (Data(voiceCallIDKey.utf8), .voice),
            (Data(CrossDeviceCard.metadataKey.utf8), .card),
            (Data(remoteSourceLabelKey.utf8), .remote),
            (Data(DesktopIntelligentUISubmission.metadataKey.utf8), .submission),
            (Data(scheduledRunKey.utf8), .schedule),
            (Data(GenUINativeSurface.eventMetadataKey.utf8), .event)
        ]

        static func scan(_ json: String?) -> Self {
            guard let json, !json.isEmpty else { return [] }
            let bytes = Data(json.utf8)
            var flags: Self = []
            for (key, flag) in keys where bytes.range(of: key) != nil {
                flags.insert(flag)
            }
            return flags
        }
    }

    var mayHaveSubmission: Bool { canonicalFlags.contains(.submission) }
    var mayHaveNativeEvent: Bool { canonicalFlags.contains(.event) }
    var createdAt: Date?
    private var parsedCanonicalCreatedAt: Date?
    var effectiveCreatedAt: Date? {
        createdAt ?? parsedCanonicalCreatedAt ?? voiceCallTranscriptTimestamp
    }
    var unsupportedPartCount = 0
    var nodeID: String? = nil
    var variantIDs: [UUID] = []
    var discardedCandidateID: UUID?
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
    private static let remoteSourceLabelKey = "amber.remote_source_label"
    private static let remoteResultIDKey = "amber.remote_result_id"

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

    // Delegation can flush provisional text to disk before turn.done. Backfill must also ignore it.
    var isProvisionalVoiceTranscript: Bool { canonicalTextMetadataValue(forKey: "amber.voice_provisional") == "1" }

    mutating func markProvisionalVoiceTranscript() {
        applyCanonicalTextMetadata(["amber.voice_provisional": "1"])
    }

    // Assistant replies continuing a local-only autonomy note must never upload via immediate sync or 7-day backfill.
    var isLocalOnlyAutonomyReply: Bool { canonicalTextMetadataValue(forKey: "amber.autonomy.local_only_reply") == "1" }

    mutating func markLocalOnlyAutonomyReply() {
        applyCanonicalTextMetadata(["amber.autonomy.local_only_reply": "1"])
    }

    /// Scheduled execution prompts (which may append event trigger context) must never be mistaken
    /// for direct user chat utterances during sync, autonomous history projection, or delegated approval.
    var isScheduledExecutionPrompt: Bool {
        canonicalTextMetadataValue(forKey: "scope") == "schedule"
            && canonicalTextMetadataValue(forKey: "messageKind") == "scheduled_prompt"
    }

    mutating func markScheduledPrompt(taskID: UUID, runID: UUID) {
        applyCanonicalTextMetadata([
            "scope": "schedule",
            "messageKind": "scheduled_prompt",
            "amber.schedule.task_id": taskID.uuidString.lowercased(),
            "amber.schedule.run_id": runID.uuidString.lowercased()
        ])
    }

    /// Explicitly marks a genuine user-authored direct chat utterance at creation time so delegated
    /// approval can verify provenance without guessing from text formatting.
    mutating func markDirectUserInput() {
        guard role == .user else { return }
        let hadCanonical = canonicalJSON != nil
        applyCanonicalTextMetadata([
            "scope": "chat",
            "messageKind": "user_direct"
        ])
        if !hadCanonical, editableTextPartIndex == nil {
            editableTextPartIndex = 0
            editableText = editableText ?? text
        }
    }

    /// Verifiable local provenance required for autonomy delegated-approval mandates.
    /// Legacy untagged messages with neither `scope/messageKind` nor a local ledger `originRef`
    /// cannot be reliably distinguished from historical scheduled execution prompts appended to
    /// main chat and therefore return `false` (escalating to human confirmation).
    var hasVerifiedDirectUserProvenance: Bool {
        guard role == .user, ordinaryChatKind == "user_direct", !isScheduledExecutionPrompt else {
            return false
        }
        let scope = canonicalTextMetadataValue(forKey: "scope")
        let kind = canonicalTextMetadataValue(forKey: "messageKind")
        if scope == "chat" && kind == "user_direct" {
            return true
        }
        if scope == nil && kind == nil, let ref = originRef, ref.isValid, ref.isLocalLedger {
            return true
        }
        return false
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
        var fields = [
            Self.voiceCallIDKey: summary.callID,
            Self.voiceCallKindKey: Self.voiceCallSummaryKind,
            Self.voiceCallDurationKey: String(max(0, summary.durationSeconds)),
            Self.voiceCallTurnCountKey: String(max(0, summary.turnCount)),
            Self.voiceCallPreviewKey: previewJSON
        ]
        fields[VoiceCallMinutes.metadataKey] = summary.minutes?.encoded
        applyCanonicalTextMetadata(fields)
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
        let legacy = (meta["amber.voice_call_summary_points"] as? String).flatMap {
            try? JSONDecoder().decode([String].self, from: Data($0.utf8))
        } ?? []
        let raw = meta[VoiceCallMinutes.metadataKey] as? String
        return DesktopVoiceCallSummary(
            callID: callID,
            durationSeconds: max(0, durationSeconds),
            turnCount: max(0, turnCount),
            previewLines: previewLines,
            minutes: raw == nil && legacy.isEmpty ? nil : .read(raw, legacy: legacy)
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
        guard canonicalFlags.contains(.card), let canonicalJSON,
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
        guard canonicalFlags.contains(.card), let canonicalJSON,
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
        guard canonicalFlags.contains(.card), let canonicalJSON,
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

    static func remoteAssistantReply(
        id: UUID = UUID(),
        resultID: String,
        sourceLabel: String,
        text: String,
        images: [DesktopMessageImage] = []
    ) -> DesktopMessage {
        let trimmedSource = sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = trimmedSource.isEmpty ? "另一台设备" : trimmedSource
        var contentParts: [DesktopMessageContentPart] = []
        if !text.isEmpty {
            contentParts.append(.text(text))
        }
        for image in images {
            contentParts.append(.image(image))
        }
        var message = DesktopMessage(
            id: id,
            role: .assistant,
            text: text,
            state: .complete,
            images: images,
            parts: contentParts
        )
        var rawParts: [[String: Any]] = [[
            "type": "text",
            "text": text,
            "metadata": [
                Self.remoteSourceLabelKey: resolvedSource,
                Self.remoteResultIDKey: resultID
            ]
        ]]
        for image in images {
            var part: [String: Any] = ["type": "image", "url": image.url]
            if let name = image.name, !name.isEmpty { part["name"] = name }
            if let title = image.title, !title.isEmpty { part["title"] = title }
            rawParts.append(part)
        }
        let root: [String: Any] = [
            "id": id.uuidString.lowercased(),
            "role": DesktopMessageRole.assistant.rawValue,
            "parts": rawParts
        ]
        if let data = try? JSONSerialization.data(withJSONObject: root) {
            message.canonicalJSON = String(decoding: data, as: UTF8.self)
        }
        return message
    }

    /// §5.3: Incoming cross-device roundtrip user message reusing existing `rawParts` metadata keys, zero schema change.
    static func remoteIncomingUserMessage(
        id: UUID = UUID(),
        roundtripId: String,
        sourceLabel: String,
        text: String,
        images: [DesktopMessageImage] = []
    ) -> DesktopMessage {
        let trimmedSource = sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = trimmedSource.isEmpty ? "另一台设备" : trimmedSource
        var contentParts: [DesktopMessageContentPart] = []
        if !text.isEmpty {
            contentParts.append(.text(text))
        }
        for image in images {
            contentParts.append(.image(image))
        }
        var message = DesktopMessage(
            id: id,
            role: .user,
            text: text,
            state: .complete,
            images: images,
            parts: contentParts
        )
        var rawParts: [[String: Any]] = [[
            "type": "text",
            "text": text,
            "metadata": [
                Self.remoteSourceLabelKey: resolvedSource,
                Self.remoteResultIDKey: "roundtrip:in:\(roundtripId)"
            ]
        ]]
        for image in images {
            var part: [String: Any] = ["type": "image", "url": image.url]
            if let name = image.name, !name.isEmpty { part["name"] = name }
            if let title = image.title, !title.isEmpty { part["title"] = title }
            rawParts.append(part)
        }
        let root: [String: Any] = [
            "id": id.uuidString.lowercased(),
            "role": DesktopMessageRole.user.rawValue,
            "parts": rawParts
        ]
        if let data = try? JSONSerialization.data(withJSONObject: root) {
            message.canonicalJSON = String(decoding: data, as: UTF8.self)
        }
        return message
    }

    /// Legacy local chat has no envelope. A known non-chat source always wins over wire metadata.
    var ordinaryChatKind: String? {
        guard state == .complete, !isHiddenFromTimeline, !isCrossDeviceCard, !isVoiceCallSummary,
              !isProvisionalVoiceTranscript, !isLocalOnlyAutonomyReply, !isScheduledExecutionPrompt,
              botRelay == nil, originRef?.isLocalLedger != false,
              remoteSourceLabel == nil, remoteResultID == nil,
              tools.allSatisfy({ $0.status != .pending && $0.status != .running }) else { return nil }
        let expected: String
        switch role {
        case .user: expected = "user_direct"
        case .assistant: expected = "final"
        default: return nil
        }
        let scope = canonicalTextMetadataValue(forKey: "scope")
        let kind = canonicalTextMetadataValue(forKey: "messageKind")
        guard (scope == nil && kind == nil) || (scope == "chat" && kind == expected) else { return nil }
        return expected
    }

    mutating func markExecutionOutput(task: String, conversation: UUID) {
        // Keep legacy media/tool parts intact when there is no canonical document yet.
        if canonicalJSON != nil {
            applyCanonicalTextMetadata(["scope": "collaboration", "messageKind": "raw_result"])
        } else {
            originRef = .init(conversationId: conversation.uuidString, originLedgerId: "collaboration:\(task)",
                              eventId: id.uuidString)
        }
    }

    var remoteSourceLabel: String? {
        guard canonicalFlags.contains(.remote) else { return nil }
        return canonicalTextMetadataValue(forKey: Self.remoteSourceLabelKey)
    }

    var remoteResultID: String? {
        canonicalTextMetadataValue(forKey: Self.remoteResultIDKey)
    }

    private func canonicalTextMetadataValue(forKey key: String) -> String? {
        guard let canonicalJSON,
              canonicalJSON.contains(key),
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return nil
        }
        for part in parts where part["type"] as? String == "text" {
            if let metadata = part["metadata"] as? [String: Any],
               let value = (metadata[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// Lightweight ASCII parser for Kotlinx `LocalDateTime` / ISO-8601 `"createdAt":"..."` inside `canonicalJSON`.
    /// Runs once on decode/assignment so scrolling and 30Hz streaming never parse JSON or allocate DateFormatters.
    static func parseCanonicalCreatedAt(_ json: String?) -> Date? {
        guard let json, let keyRange = json.range(of: "\"createdAt\":\"") else { return nil }
        let start = keyRange.upperBound
        guard let end = json[start...].firstIndex(of: "\"") else { return nil }
        let raw = json[start..<end]
        let bytes = Array(raw.utf8)
        guard bytes.count >= 16 else { return nil }
        func digits(_ offset: Int, _ length: Int) -> Int? {
            guard offset + length <= bytes.count else { return nil }
            var value = 0
            for i in offset..<(offset + length) {
                let c = bytes[i]
                guard c >= 48 && c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }
        guard bytes[4] == 45, bytes[7] == 45, (bytes[10] == 84 || bytes[10] == 32), bytes[13] == 58,
              let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2) else {
            return nil
        }
        var second = 0
        var cursor = 16
        if cursor + 3 <= bytes.count, bytes[cursor] == 58, let parsedSec = digits(cursor + 1, 2) {
            second = parsedSec
            cursor += 3
            if cursor < bytes.count, bytes[cursor] == 46 {
                cursor += 1
                while cursor < bytes.count, bytes[cursor] >= 48 && bytes[cursor] <= 57 {
                    cursor += 1
                }
            }
        }
        var timeZone = TimeZone.current
        if cursor < bytes.count {
            let tzChar = bytes[cursor]
            if tzChar == 90 || tzChar == 122 { // 'Z' or 'z'
                timeZone = TimeZone(secondsFromGMT: 0) ?? .current
            } else if tzChar == 43 || tzChar == 45 { // '+' or '-'
                let sign = tzChar == 45 ? -1 : 1
                if let tzH = digits(cursor + 1, 2) {
                    let minOffset = (cursor + 3 < bytes.count && bytes[cursor + 3] == 58) ? cursor + 4 : cursor + 3
                    let tzM = digits(minOffset, 2) ?? 0
                    timeZone = TimeZone(secondsFromGMT: sign * (tzH * 3600 + tzM * 60)) ?? .current
                }
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }

    private func canonicalVoiceCallMetadata() -> [String: Any]? {
        guard canonicalFlags.contains(.voice), let canonicalJSON,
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

    @MainActor private static let chatTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
        return formatter
    }()

    @MainActor mutating func markSynced(key: String, source: String, date: Date) throws {
        let time = Self.chatTimestamp.string(from: date)
        let metadata = [Self.remoteSourceLabelKey: source, Self.remoteResultIDKey: key]
        let part: [String: Any] = ["type": "text", "text": text, "metadata": metadata]
        let root: [String: Any] = ["id": id.uuidString.lowercased(), "role": role.rawValue, "createdAt": time,
                                   "finishedAt": time, "parts": [part]]
        canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    var chatContextMessage: DesktopMessage {
        guard remoteResultID?.hasPrefix("chat.sync:") == true, let source = remoteSourceLabel else { return self }
        var copy = self
        copy.updateTextPreservingVoiceCallMetadata("[来自 \(source)] " + text)
        copy.estimatedTokens = nil
        return copy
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
         nodeID: String? = nil,
         variantIDs: [UUID] = [], editableTextPartIndex: Int? = nil, editableText: String? = nil,
         estimatedTokens: Int? = nil, images: [DesktopMessageImage] = [], videos: [DesktopVideoMedia] = [],
         audios: [DesktopAudioMedia] = [], tools: [DesktopToolCall] = [],
         parts: [DesktopMessageContentPart] = [],
         originRef: DesktopMessageOriginRef? = nil,
         replyTo: DesktopReplyTo? = nil,
         reactions: [String: DesktopMessageReactionState] = [:],
         botRelay: DesktopBotRelayMetadata? = nil,
         isHiddenFromTimeline: Bool = false,
         createdAt: Date? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.state = state
        self.canonicalJSON = canonicalJSON
        scheduledSurface = Self.scheduledSurface(in: canonicalJSON, id: id)
        canonicalFlags = CanonicalFlags.scan(canonicalJSON)
        self.createdAt = createdAt
        parsedCanonicalCreatedAt = Self.parseCanonicalCreatedAt(canonicalJSON)
        self.unsupportedPartCount = unsupportedPartCount
        self.nodeID = nodeID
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
        case id, role, text, reasoning, state, canonicalJSON, unsupportedPartCount, nodeID
        case variantIDs, discardedCandidateID, editableTextPartIndex, editableText, estimatedTokens
        case images, videos, audios, tools, parts, originRef, replyTo, reactions, botRelay
        case isHiddenFromTimeline, createdAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(DesktopMessageRole.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        reasoning = try container.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
        state = try container.decodeIfPresent(DesktopMessageState.self, forKey: .state) ?? .complete
        canonicalJSON = try container.decodeIfPresent(String.self, forKey: .canonicalJSON)
        scheduledSurface = Self.scheduledSurface(in: canonicalJSON, id: id)
        canonicalFlags = CanonicalFlags.scan(canonicalJSON)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        parsedCanonicalCreatedAt = Self.parseCanonicalCreatedAt(canonicalJSON)
        unsupportedPartCount = try container.decodeIfPresent(Int.self, forKey: .unsupportedPartCount) ?? 0
        nodeID = try container.decodeIfPresent(String.self, forKey: .nodeID)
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
        try container.encodeIfPresent(nodeID, forKey: .nodeID)
        try container.encode(variantIDs, forKey: .variantIDs)
        try container.encodeIfPresent(discardedCandidateID, forKey: .discardedCandidateID)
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
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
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
            let textParts = parts.compactMap { $0.kind == .text ? $0.text : nil }
            let joinedTight = textParts.joined()
            let joinedParagraphs = textParts.joined(separator: "\n\n")
            if joinedTight == text || joinedParagraphs == text || text.isEmpty {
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

    static func parseCanonicalParts(from jsonString: String, fallbackTools: [DesktopToolCall]) -> [DesktopMessageContentPart]? {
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
                let surfaceJSON = metadataRawJSON(metadata, GenUINativeSurface.metadataKey)
                let eventJSON = metadataRawJSON(metadata, GenUINativeSurface.eventMetadataKey)
                let textValue = (part["text"] as? String) ?? ""
                if !textValue.isEmpty || surfaceJSON != nil || eventJSON != nil {
                    result.append(.text(textValue, genUiSurfaceJSON: surfaceJSON, genUiEventJSON: eventJSON))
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
                    var audio = DesktopAudioMedia(url: url, fileName: fileName,
                        title: metadataString(metadata, "app.amber.media.title") ?? (fileName.isEmpty ? nil : fileName))
                    if let clip = DesktopAudioMedia.voiceClip(url: url, metadata: metadata) {
                        audio.voiceTranscript = clip.transcript
                        audio.durationSeconds = Double(clip.seconds)
                    }
                    result.append(.audio(audio))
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
                    var toolGenUiSurfaceJSON: String? = nil
                    for out in rawOutputs {
                        let outType = (out["type"] as? String) ?? ""
                        let outMeta = out["metadata"] as? [String: Any]
                        switch outType {
                        case "text":
                            if let t = out["text"] as? String { outputLines.append(t) }
                            toolImages.append(contentsOf: parseSearchMetadataImages(outMeta))
                            if toolGenUiSurfaceJSON == nil {
                                toolGenUiSurfaceJSON = metadataRawJSON(outMeta, GenUINativeSurface.metadataKey)
                            }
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
                        audios: toolAudios,
                        genUiSurfaceJSON: toolGenUiSurfaceJSON
                    )))
                }
            default:
                break
            }
        }
        return result
    }

    private static func metadataRawJSON(_ metadata: [String: Any]?, _ key: String) -> String? {
        guard let value = metadata?[key] else { return nil }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let encoded = String(data: data, encoding: .utf8),
              !encoded.isEmpty else {
            return nil
        }
        return encoded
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
        var seen = Set<String>()
        var output: [DesktopMessageImage] = []
        for item in array {
            guard let url = metadataString(item, "url"),
                  !DesktopSearchImageCurator.isLowQualityImageURL(url) else { continue }
            let key = DesktopSearchURLIdentity.imageDedupeKey(for: url)
            guard seen.insert(key).inserted else { continue }
            output.append(DesktopMessageImage(
                url: url,
                name: metadataString(item, "name") ?? metadataString(item, "alt"),
                title: metadataString(item, "title") ?? metadataString(item, "alt"),
                sourceURL: metadataString(item, "sourceURL")
            ))
        }
        return output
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
    var minutes: VoiceCallMinutes?
    var digest: VoiceCallMinutes { minutes ?? .init(digestStatus: .idle) }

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

/// Decides when to insert a quiet centered timestamp separator in the transcript and formats it
/// in Muse-like natural cadence (e.g. `8:46`, `14:04`, `昨天 21:30`, `12月5日 14:04`).
enum DesktopTranscriptTimestampFormatter {
    static let minimumGapSeconds: TimeInterval = 5 * 60

    static func shouldShowSeparator(
        previous: Date?,
        current: Date?,
        calendar: Calendar = .current
    ) -> Bool {
        guard let current else { return false }
        guard let previous else { return true }
        if !calendar.isDate(current, inSameDayAs: previous) { return true }
        return current.timeIntervalSince(previous) >= minimumGapSeconds
    }

    static func label(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        let clock = "\(hour):\(String(format: "%02d", minute))"
        if calendar.isDate(date, inSameDayAs: now) {
            return clock
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 \(clock)"
        }
        let year = calendar.component(.year, from: date)
        let nowYear = calendar.component(.year, from: now)
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)
        if year == nowYear {
            return "\(month)月\(day)日 \(clock)"
        }
        return "\(year)年\(month)月\(day)日 \(clock)"
    }
}
