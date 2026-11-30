import Foundation

/// Supported TTS engine kinds on macOS (aligned with iOS `TtsEngineProfile.swift`).
enum TtsProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case openaiCompatible = "openai_compatible"
    case minimax = "minimax"
    case cosyvoice = "cosyvoice"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: "系统语音"
        case .openaiCompatible: "OpenAI 兼容"
        case .minimax: "MiniMax Speech"
        case .cosyvoice: "CosyVoice"
        }
    }

    var subtitle: String {
        switch self {
        case .system: "离线零延迟兜底，无需网络和 Key"
        case .openaiCompatible: "复用 OpenAI / 中转站 /v1/audio/speech"
        case .minimax: "中文情感与呼吸韵律顶配（T2A v2）"
        case .cosyvoice: "阿里云 DashScope / 硅基流动高性价比流式"
        }
    }

    var defaultBaseUrl: String {
        switch self {
        case .system: ""
        case .openaiCompatible: "https://api.openai.com/v1"
        case .minimax: "https://api.minimaxi.com/v1"
        case .cosyvoice: "https://api.siliconflow.cn/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .system: "system"
        case .openaiCompatible: "gpt-4o-mini-tts"
        case .minimax: "speech-2.6-turbo"
        case .cosyvoice: "FunAudioLLM/CosyVoice2-0.5B"
        }
    }

    var modelPresets: [String] {
        switch self {
        case .system: ["system"]
        case .openaiCompatible: ["gpt-4o-mini-tts", "tts-1", "tts-1-hd"]
        case .minimax: ["speech-2.6-turbo", "speech-2.8-hd", "speech-2.6-hd"]
        case .cosyvoice: ["FunAudioLLM/CosyVoice2-0.5B", "cosyvoice-v2", "cosyvoice-v3-flash"]
        }
    }

    var voicePresets: [(id: String, label: String)] {
        switch self {
        case .system:
            return [("system", "跟随系统语言")]
        case .openaiCompatible:
            return [
                ("coral", "Coral（自然温暖）"),
                ("alloy", "Alloy（中性清晰）"),
                ("nova", "Nova（轻快女声）"),
                ("shimmer", "Shimmer（柔和女声）"),
                ("echo", "Echo（沉稳男声）"),
                ("sage", "Sage（知性沉静）")
            ]
        case .minimax:
            return [
                ("female-shaonv", "少女音色"),
                ("female-yujie", "御姐音色"),
                ("female-tianmei", "甜美女声"),
                ("male-qn-qingse", "青涩青年"),
                ("male-qn-jingying", "精英青年"),
                ("presenter_female", "播报女声")
            ]
        case .cosyvoice:
            return [
                ("FunAudioLLM/CosyVoice2-0.5B:alex", "Alex（硅基流动）"),
                ("FunAudioLLM/CosyVoice2-0.5B:anna", "Anna（硅基流动）"),
                ("FunAudioLLM/CosyVoice2-0.5B:bella", "Bella（硅基流动）"),
                ("longxiaochun_v2", "龙小淳（DashScope v2）"),
                ("longanyang", "龙安洋（DashScope v3）")
            ]
        }
    }

    var defaultVoiceId: String {
        voicePresets.first?.id ?? ""
    }
}

/// Unified TTS engine profile persisted in UserDefaults WITHOUT any raw API key.
/// Real API keys live exclusively in macOS Keychain (`IOSCredentialSideTable`) or are reused
/// live from an already-configured OpenAI-compatible chat provider.
struct TtsEngineProfile: Codable, Equatable, Identifiable, Sendable {
    static let systemProfileId = "system"

    var id: String
    var name: String
    var provider: TtsProviderKind
    var baseUrl: String
    /// Keychain side-table key reference (never a raw API key).
    var apiKeyRef: String?
    /// Optional ID of an existing OpenAI-compatible chat provider to reuse its Base URL and Key.
    var linkedChatProviderId: String?
    /// Optional MiniMax GroupId.
    var groupId: String?
    var model: String
    var voiceId: String
    var speed: Double
    /// Optional style/emotion prompt (e.g. for `gpt-4o-mini-tts`).
    var instructions: String
    var streaming: Bool

    static func systemDefault(speed: Double = 1.0) -> TtsEngineProfile {
        TtsEngineProfile(
            id: systemProfileId,
            name: "系统语音",
            provider: .system,
            baseUrl: "",
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: "system",
            voiceId: "system",
            speed: speed,
            instructions: "",
            streaming: false
        )
    }

    var clampedSpeed: Double {
        min(max(speed, 0.5), 2.0)
    }
}

/// Barge-in interruption strategy during full-duplex voice calls.
/// Shares type name with iOS `VoiceCallState.swift` so pure-Swift call policies are reused verbatim.
enum IOSVoiceCallInterruptMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case headphonesOnly = "headphones_only"
    case pushToTalk = "push_to_talk"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "自动打断（推荐）"
        case .headphonesOnly: "仅耳机自动打断"
        case .pushToTalk: "点按说话"
        }
    }

    var detail: String {
        switch self {
        case .auto: "开口约 0.22 秒即平滑掐断播报，外放依赖硬件回声消除"
        case .headphonesOnly: "佩戴耳机自动插话打断；外放时点击按钮即可打断"
        case .pushToTalk: "嘈杂环境防误触，点击按钮开始或结束说话"
        }
    }
}

typealias DesktopVoiceCallInterruptMode = IOSVoiceCallInterruptMode

/// Speech recognition track during voice calls.
enum IOSVoiceASRMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case onDevicePreferred = "on_device_preferred"
    case cloudOpenAI = "cloud_openai"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onDevicePreferred: "系统实时识别（端侧优先）"
        case .cloudOpenAI: "云端高精度转写（Whisper）"
        }
    }

    var detail: String {
        switch self {
        case .onDevicePreferred: "零费用、零首字延迟，支持实时字幕与离线优先"
        case .cloudOpenAI: "停顿切段后上传 /v1/audio/transcriptions，中英混读更准"
        }
    }
}

typealias DesktopVoiceASRMode = IOSVoiceASRMode

/// Selectable voice call transport mode.
enum DesktopVoiceCallEngineMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case cascaded = "cascaded"
    case codexRealtime = "codex_realtime"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cascaded: "全能模式（任意模型 + 流式 TTS）"
        case .codexRealtime: "ChatGPT 极速语音"
        }
    }

    var shortBadge: String {
        switch self {
        case .cascaded: "全能"
        case .codexRealtime: "极速"
        }
    }

    var detail: String {
        switch self {
        case .cascaded:
            "兼容任意已配置聊天模型与云端流式 TTS，直接沿用当前对话与本地/MCP/工作区完整能力"
        case .codexRealtime:
            "WebRTC 直连 ChatGPT 语音通道（gpt-live-1.1-codex），超低延迟全双工真人语音，遇工具自动委派给 Amber 主脑"
        }
    }
}

/// Official ChatGPT / Codex Realtime v3 voices (`gpt-live-1.1-codex`).
enum CodexRealtimeVoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case cove
    case juniper
    case maple
    case spruce
    case ember
    case vale
    case breeze
    case arbor
    case sol

    static let defaultVoice: CodexRealtimeVoice = .cove

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cove: "Cove（沉稳自然）"
        case .juniper: "Juniper（清亮开朗）"
        case .maple: "Maple（温暖亲切）"
        case .spruce: "Spruce（温和低沉）"
        case .ember: "Ember（明亮热情）"
        case .vale: "Vale（柔和细腻）"
        case .breeze: "Breeze（轻快灵动）"
        case .arbor: "Arbor（从容稳重）"
        case .sol: "Sol（阳光清晰）"
        }
    }
}

/// Dedicated Keychain slot for Codex realtime voice authorization, isolated from chat providers.
enum DesktopCodexVoiceAuthSlot {
    static let providerId = "__amber_codex_voice__"
}

/// Summary of an already signed-in Codex / ChatGPT subscription provider for voice calls.
struct DesktopCodexVoiceAccountSummary: Equatable, Sendable {
    let providerId: String
    let providerName: String
    let email: String?
    let planType: String?
    let accountId: String?

    var displayLabel: String {
        if let email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let planType, !planType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(email) · \(planType)"
            }
            return email
        }
        return providerName
    }
}

struct DesktopOpenAICompatibleProviderSummary: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let baseUrl: String
    let hasApiKey: Bool
}

/// Versioned macOS voice & TTS preferences (contains zero plaintext secrets).
struct DesktopVoiceSettings: Codable, Equatable, Sendable {
    var activeTtsProfileId: String = TtsEngineProfile.systemProfileId
    var systemSpeechSpeed: Double = 1.0
    var profiles: [TtsEngineProfile] = []
    var callEngineMode: DesktopVoiceCallEngineMode = .cascaded
    var codexRealtimeVoice: CodexRealtimeVoice = .cove
    var callInterruptMode: IOSVoiceCallInterruptMode = .auto
    var asrMode: IOSVoiceASRMode = .onDevicePreferred
    var cloudAsrBaseUrl: String = ""
    var cloudAsrModel: String = "whisper-1"
    var cloudAsrLinkedProviderId: String? = nil
    var cloudAsrApiKeyRef: String? = nil
    var showLiveTranscriptInCall: Bool = true

    enum CodingKeys: String, CodingKey {
        case activeTtsProfileId
        case systemSpeechSpeed
        case profiles
        case callEngineMode
        case codexRealtimeVoice
        case callInterruptMode
        case asrMode
        case cloudAsrBaseUrl
        case cloudAsrModel
        case cloudAsrLinkedProviderId
        case cloudAsrApiKeyRef
        case showLiveTranscriptInCall
    }

    init(
        activeTtsProfileId: String = TtsEngineProfile.systemProfileId,
        systemSpeechSpeed: Double = 1.0,
        profiles: [TtsEngineProfile] = [],
        callEngineMode: DesktopVoiceCallEngineMode = .cascaded,
        codexRealtimeVoice: CodexRealtimeVoice = .cove,
        callInterruptMode: IOSVoiceCallInterruptMode = .auto,
        asrMode: IOSVoiceASRMode = .onDevicePreferred,
        cloudAsrBaseUrl: String = "",
        cloudAsrModel: String = "whisper-1",
        cloudAsrLinkedProviderId: String? = nil,
        cloudAsrApiKeyRef: String? = nil,
        showLiveTranscriptInCall: Bool = true
    ) {
        self.activeTtsProfileId = activeTtsProfileId
        self.systemSpeechSpeed = systemSpeechSpeed
        self.profiles = profiles
        self.callEngineMode = callEngineMode
        self.codexRealtimeVoice = codexRealtimeVoice
        self.callInterruptMode = callInterruptMode
        self.asrMode = asrMode
        self.cloudAsrBaseUrl = cloudAsrBaseUrl
        self.cloudAsrModel = cloudAsrModel
        self.cloudAsrLinkedProviderId = cloudAsrLinkedProviderId
        self.cloudAsrApiKeyRef = cloudAsrApiKeyRef
        self.showLiveTranscriptInCall = showLiveTranscriptInCall
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activeTtsProfileId = try container.decodeIfPresent(String.self, forKey: .activeTtsProfileId) ?? TtsEngineProfile.systemProfileId
        systemSpeechSpeed = try container.decodeIfPresent(Double.self, forKey: .systemSpeechSpeed) ?? 1.0
        profiles = try container.decodeIfPresent([TtsEngineProfile].self, forKey: .profiles) ?? []
        callEngineMode = try container.decodeIfPresent(DesktopVoiceCallEngineMode.self, forKey: .callEngineMode) ?? .cascaded
        codexRealtimeVoice = try container.decodeIfPresent(CodexRealtimeVoice.self, forKey: .codexRealtimeVoice) ?? .cove
        callInterruptMode = try container.decodeIfPresent(IOSVoiceCallInterruptMode.self, forKey: .callInterruptMode) ?? .auto
        asrMode = try container.decodeIfPresent(IOSVoiceASRMode.self, forKey: .asrMode) ?? .onDevicePreferred
        cloudAsrBaseUrl = try container.decodeIfPresent(String.self, forKey: .cloudAsrBaseUrl) ?? ""
        cloudAsrModel = try container.decodeIfPresent(String.self, forKey: .cloudAsrModel) ?? "whisper-1"
        cloudAsrLinkedProviderId = try container.decodeIfPresent(String.self, forKey: .cloudAsrLinkedProviderId)
        cloudAsrApiKeyRef = try container.decodeIfPresent(String.self, forKey: .cloudAsrApiKeyRef)
        showLiveTranscriptInCall = try container.decodeIfPresent(Bool.self, forKey: .showLiveTranscriptInCall) ?? true
    }
}

/// Keychain secret store seam for TTS/ASR keys so tests never hit the system Keychain.
protocol DesktopVoiceSecretStore: Sendable {
    func load(key: String) -> String?
    @discardableResult func store(key: String, value: String) -> Bool
    @discardableResult func delete(key: String) -> Bool
}

struct DesktopKeychainVoiceSecretStore: DesktopVoiceSecretStore {
    func load(key: String) -> String? { IOSCredentialSideTable.load(key: key) }
    @discardableResult func store(key: String, value: String) -> Bool { IOSCredentialSideTable.store(key: key, value: value) }
    @discardableResult func delete(key: String) -> Bool { IOSCredentialSideTable.delete(key: key) }
}

final class DesktopMemoryVoiceSecretStore: DesktopVoiceSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func load(key: String) -> String? {
        lock.withLock { storage[key] }
    }

    @discardableResult
    func store(key: String, value: String) -> Bool {
        guard !value.isEmpty else { return false }
        lock.withLock { storage[key] = value }
        return true
    }

    @discardableResult
    func delete(key: String) -> Bool {
        lock.withLock { _ = storage.removeValue(forKey: key) }
        return true
    }
}

extension DesktopSettings {
    static let voiceSettingsDefaultsKey = "app.amber.macos.voiceSettings.v1"

    func activeTtsProfile() -> TtsEngineProfile {
        let current = voiceSettings
        if current.activeTtsProfileId != TtsEngineProfile.systemProfileId,
           let matched = current.profiles.first(where: { $0.id == current.activeTtsProfileId }) {
            return matched
        }
        return TtsEngineProfile.systemDefault(speed: current.systemSpeechSpeed)
    }

    func selectActiveTtsProfile(id: String) {
        var updated = voiceSettings
        if id == TtsEngineProfile.systemProfileId || updated.profiles.contains(where: { $0.id == id }) {
            updated.activeTtsProfileId = id
            voiceSettings = updated
        }
    }

    func setSystemSpeechSpeed(_ speed: Double) {
        var updated = voiceSettings
        updated.systemSpeechSpeed = min(max(speed, 0.5), 2.0)
        voiceSettings = updated
    }

    /// Saves or updates a cloud TTS profile. Any non-empty `apiKey` is persisted solely
    /// in the Keychain side-table (`IOSCredentialSideTable`), never in UserDefaults.
    @discardableResult
    func upsertTtsProfile(_ profile: TtsEngineProfile, apiKey: String?, activate: Bool = false) -> TtsEngineProfile? {
        var updated = profile
        let keyRef = IOSCredentialSideTable.ttsApiKey(profileId: updated.id)
        if updated.linkedChatProviderId != nil {
            guard updated.provider == .openaiCompatible, resolvedTtsApiKey(for: updated) != nil else { return nil }
        } else if let rawKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            guard !DesktopHistoryRedaction.isPlaceholderCredential(rawKey),
                  voiceSecrets.store(key: keyRef, value: rawKey) else { return nil }
            updated.apiKeyRef = keyRef
        } else if updated.apiKeyRef == nil, voiceSecrets.load(key: keyRef) != nil {
            updated.apiKeyRef = keyRef
        }

        var settings = voiceSettings
        if let idx = settings.profiles.firstIndex(where: { $0.id == updated.id }) {
            settings.profiles[idx] = updated
        } else {
            settings.profiles.append(updated)
        }
        if activate {
            settings.activeTtsProfileId = updated.id
        }
        voiceSettings = settings
        return updated
    }

    @discardableResult
    func deleteTtsProfile(id: String) -> Bool {
        var settings = voiceSettings
        guard let idx = settings.profiles.firstIndex(where: { $0.id == id }) else { return true }
        let removed = settings.profiles[idx]
        let keyRef = removed.apiKeyRef ?? IOSCredentialSideTable.ttsApiKey(profileId: removed.id)
        if removed.apiKeyRef != nil || voiceSecrets.load(key: keyRef) != nil {
            guard voiceSecrets.delete(key: keyRef) else { return false }
        }
        settings.profiles.remove(at: idx)
        if settings.activeTtsProfileId == id {
            settings.activeTtsProfileId = TtsEngineProfile.systemProfileId
        }
        voiceSettings = settings
        return true
    }

    func hasStoredTtsApiKey(for profile: TtsEngineProfile) -> Bool {
        guard let key = resolvedTtsApiKey(for: profile) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func resolvedTtsApiKey(for profile: TtsEngineProfile) -> String? {
        if let linkedId = profile.linkedChatProviderId {
            guard profile.provider == .openaiCompatible,
                  let openAI = openAICompatibleChatProvider(byId: linkedId),
                  CloudTTSClient.httpEndpoint(baseUrl: openAI.baseURL, appending: "/audio/speech") != nil,
                  let key = try? apiKey(for: openAI.id) else { return nil }
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(trimmed) ? nil : trimmed
        }
        let keyRef = profile.apiKeyRef ?? IOSCredentialSideTable.ttsApiKey(profileId: profile.id)
        let loaded = voiceSecrets.load(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let loaded, !loaded.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(loaded) {
            return loaded
        }
        return nil
    }

    func resolvedTtsBaseUrl(for profile: TtsEngineProfile) -> String {
        if let linkedId = profile.linkedChatProviderId, profile.provider == .openaiCompatible,
           let openAI = openAICompatibleChatProvider(byId: linkedId) {
            return openAI.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let explicit = profile.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return explicit
        }
        return profile.provider.defaultBaseUrl
    }

    func setCloudAsrApiKey(_ apiKey: String?) {
        var settings = voiceSettings
        let keyRef = IOSCredentialSideTable.voiceAsrApiKey()
        if let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            if !DesktopHistoryRedaction.isPlaceholderCredential(trimmed),
               voiceSecrets.store(key: keyRef, value: trimmed) {
                settings.cloudAsrApiKeyRef = keyRef
            }
        } else {
            _ = voiceSecrets.delete(key: keyRef)
            settings.cloudAsrApiKeyRef = nil
        }
        voiceSettings = settings
    }

    func resolvedCloudAsrConfiguration() -> (baseUrl: String, apiKey: String?, model: String) {
        let settings = voiceSettings
        let model = settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "whisper-1"
            : settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines)

        if let linkedId = settings.cloudAsrLinkedProviderId, !linkedId.isEmpty {
            guard let openAI = openAICompatibleChatProvider(byId: linkedId) else { return ("", nil, model) }
            let key = (try? apiKey(for: openAI.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let validKey = key.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(key) ? nil : key
            return (openAI.baseURL, validKey, model)
        }

        if let keyRef = settings.cloudAsrApiKeyRef,
           let key = voiceSecrets.load(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            return (url.isEmpty ? "https://api.openai.com/v1" : url, key, model)
        }

        let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty, let fallback = firstOpenAICompatibleChatProviderWithKey() {
            return (fallback.baseURL, fallback.apiKey, model)
        }

        return (url.isEmpty ? "https://api.openai.com/v1" : url, nil, model)
    }

    func availableOpenAICompatibleChatProviders() -> [DesktopOpenAICompatibleProviderSummary] {
        providers.compactMap { provider in
            guard (provider.kind == .openAI || provider.kind == .responses),
                  provider.authMode == .apiKey || provider.authMode.isPlan else { return nil }
            let key = (try? apiKey(for: provider.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return DesktopOpenAICompatibleProviderSummary(
                id: provider.id.uuidString.lowercased(),
                name: name.isEmpty ? "OpenAI" : name,
                baseUrl: provider.baseURL,
                hasApiKey: !key.isEmpty && !DesktopHistoryRedaction.isPlaceholderCredential(key)
            )
        }
    }

    func signedInCodexVoiceAccount() -> DesktopCodexVoiceAccountSummary? {
        let codexProviders = providers.filter { $0.authMode == .codexOAuth }
        let ordered = codexProviders.sorted { lhs, rhs in
            if lhs.id == selectedProviderID { return true }
            if rhs.id == selectedProviderID { return false }
            return lhs.models.contains(where: \.enabled) && !rhs.models.contains(where: \.enabled)
        }
        for provider in ordered {
            let key = provider.id.uuidString.lowercased()
            if let tokens = loadCodexTokens(key) {
                let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return DesktopCodexVoiceAccountSummary(
                    providerId: key,
                    providerName: name.isEmpty ? "ChatGPT / Codex" : name,
                    email: tokens.email,
                    planType: tokens.planType,
                    accountId: tokens.accountId
                )
            }
        }
        if let tokens = loadCodexTokens(DesktopCodexVoiceAuthSlot.providerId) {
            return DesktopCodexVoiceAccountSummary(
                providerId: DesktopCodexVoiceAuthSlot.providerId,
                providerName: "ChatGPT 语音通道",
                email: tokens.email,
                planType: tokens.planType,
                accountId: tokens.accountId
            )
        }
        return nil
    }

    func signedInChatGptSiwcEmail() -> String? {
        let siwcProviders = providers.filter { $0.authMode == .chatgptSiwc }
        let ordered = siwcProviders.sorted { lhs, rhs in
            if lhs.id == selectedProviderID { return true }
            if rhs.id == selectedProviderID { return false }
            return lhs.models.contains(where: \.enabled) && !rhs.models.contains(where: \.enabled)
        }
        for provider in ordered {
            let key = provider.id.uuidString.lowercased()
            guard let credentials = loadSIWCCredentials(key) else { continue }
            for candidate in [credentials.email, credentials.name, provider.name] {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    return trimmed
                }
            }
            return "ChatGPT"
        }
        return nil
    }

    private func openAICompatibleChatProvider(byId id: String) -> DesktopProviderConfiguration? {
        providers.first {
            ($0.kind == .openAI || $0.kind == .responses)
                && ($0.authMode == .apiKey || $0.authMode.isPlan)
                && $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private func firstOpenAICompatibleChatProviderWithKey() -> (baseURL: String, apiKey: String)? {
        for provider in providers where (provider.kind == .openAI || provider.kind == .responses)
            && (provider.authMode == .apiKey || provider.authMode.isPlan) {
            let key = (try? apiKey(for: provider.id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !key.isEmpty && !DesktopHistoryRedaction.isPlaceholderCredential(key) {
                return (provider.baseURL, key)
            }
        }
        return nil
    }
}
