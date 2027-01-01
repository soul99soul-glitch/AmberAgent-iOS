import Foundation
#if os(iOS)
@preconcurrency import Shared
#endif

/// Supported TTS engine kinds on iOS.
/// Note: `localNeural` is intentionally reserved for a future on-device neural engine (e.g. Pocket TTS / ONNX).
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
/// Real API keys live exclusively in `IOSCredentialSideTable` (Keychain) or are reused
/// live from an already-configured OpenAI-compatible chat provider.
struct TtsEngineProfile: Codable, Equatable, Identifiable, Sendable {
    static let systemProfileId = "system"

    var id: String
    var name: String
    var provider: TtsProviderKind
    var baseUrl: String
    /// Keychain side-table key reference (never a raw API key).
    var apiKeyRef: String?
    /// Optional ID of an existing `ProviderSetting.OpenAI` chat provider to reuse its Base URL and Key.
    var linkedChatProviderId: String?
    /// Optional MiniMax GroupId.
    var groupId: String?
    var model: String
    var voiceId: String
    var speed: Double
    /// Optional style/emotion prompt (e.g. for `gpt-4o-mini-tts`).
    var instructions: String
    var streaming: Bool
    var miniMaxPronunciationRules: [String]? = nil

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
        case .headphonesOnly: "佩戴耳机自动插话打断；外放时点击屏幕即可打断"
        case .pushToTalk: "嘈杂环境防误触，按住或点击按钮开始说话"
        }
    }
}

/// Speech recognition track during voice calls.
enum IOSVoiceASRMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case onDevicePreferred = "on_device_preferred"
    case geminiTranscribeLive = "gemini_transcribe_live"
    case qwenAudio4ASR = "qwen_audio_4_asr"
    case cloudOpenAI = "cloud_openai"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? Self.onDevicePreferred.rawValue
        self = Self(rawValue: raw) ?? .onDevicePreferred
    }

    static func selectableCases(current: IOSVoiceASRMode) -> [IOSVoiceASRMode] {
        var cases: [IOSVoiceASRMode] = [.onDevicePreferred, .geminiTranscribeLive, .qwenAudio4ASR]
        if current == .cloudOpenAI {
            cases.append(.cloudOpenAI)
        }
        return cases
    }

    var title: String {
        switch self {
        case .onDevicePreferred: "系统识别"
        case .geminiTranscribeLive: "Gemini Transcribe Live 1"
        case .qwenAudio4ASR: "Qwen-Audio-4-ASR"
        case .cloudOpenAI: "云端高精度转写（Whisper）"
        }
    }

    var detail: String {
        switch self {
        case .onDevicePreferred: "本机实时识别，默认"
        case .geminiTranscribeLive: "高精度多语种流式识别"
        case .qwenAudio4ASR: "百炼流式高精度识别（153 语种）"
        case .cloudOpenAI: "停顿切段后上传 /v1/audio/transcriptions，中英混读更准"
        }
    }
}

/// Selectable voice call transport mode.
enum IOSVoiceCallEngineMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case cascaded = "cascaded"
    case codexRealtime = "codex_realtime"
    case geminiLive = "gemini_live"
    case dashscopeRealtime = "dashscope_realtime"

    var id: String { rawValue }

    var isRealtime: Bool {
        self != .cascaded
    }

    var usesRealtimePCM: Bool {
        self == .geminiLive || self == .dashscopeRealtime
    }

    var title: String {
        switch self {
        case .cascaded: "全能模式（任意模型 + 流式 TTS）"
        case .codexRealtime: "ChatGPT 极速语音"
        case .geminiLive: "Gemini Live 实时语音"
        case .dashscopeRealtime: "阿里云百炼实时语音"
        }
    }

    var shortBadge: String {
        switch self {
        case .cascaded: "全能"
        case .codexRealtime: "极速"
        case .geminiLive: "Gemini"
        case .dashscopeRealtime: "百炼"
        }
    }

    var detail: String {
        switch self {
        case .cascaded:
            #if os(macOS)
            "兼容任意已配置聊天模型与云端流式 TTS，直接沿用当前对话与本地/MCP/工作区完整能力"
            #else
            "兼容任意已配置聊天模型与云端流式 TTS，直接沿用当前对话与本地/Mac/云端完整能力"
            #endif
        case .codexRealtime:
            "WebRTC 直连 ChatGPT 语音通道（gpt-live-1.2-codex），超低延迟全双工真人语音，遇工具自动委派给 Amber 主脑"
        case .geminiLive:
            "Gemini Live 实时对话，复杂任务交给 Amber 主脑"
        case .dashscopeRealtime:
            "百炼实时语音，复杂任务交给 Amber 主脑"
        }
    }
}

/// Official Gemini Live native voices.
enum GeminiLiveVoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case fola = "Fola"
    case kore = "Kore"
    case puck = "Puck"
    case charon = "Charon"
    case fenrir = "Fenrir"
    case aoede = "Aoede"
    case leda = "Leda"
    case zephyr = "Zephyr"
    case orus = "Orus"

    static let defaultVoice: GeminiLiveVoice = .fola

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fola: "Fola（默认）"
        case .kore: "Kore（沉稳清晰）"
        case .puck: "Puck（轻快活泼）"
        case .charon: "Charon（低沉稳重）"
        case .fenrir: "Fenrir（温暖有力）"
        case .aoede: "Aoede（清亮柔和）"
        case .leda: "Leda（温和知性）"
        case .zephyr: "Zephyr（清爽自然）"
        case .orus: "Orus（笃定从容）"
        }
    }
}

/// Selectable Gemini Live model IDs.
enum GeminiLiveModel: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard = "gemini-live-1"
    case extendedThinking = "gemini-live-1-extended-thinking"
    case duplex = "gemini-live-duplex-1"

    static let defaultModel: GeminiLiveModel = .standard
    var id: String { rawValue }
    var wireID: String { self == .duplex ? rawValue : Self.standard.rawValue }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "gemini-3.8-live": self = .standard
        case "gemini-3.8-live-extended-thinking": self = .extendedThinking
        default: self = Self(rawValue: value) ?? .standard
        }
    }

    var displayName: String {
        switch self {
        case .standard: "Gemini Live 1 · 标准低延迟"
        case .extendedThinking: "Gemini Live 1 · 深度思考"
        case .duplex: "Gemini Live Duplex 1 · 实验"
        }
    }

    var shortLabel: String {
        switch self {
        case .standard: "Live 1"
        case .extendedThinking: "Live 1 思考"
        case .duplex: "Duplex 1"
        }
    }

    static func isReplica(_ name: String) -> Bool {
        let value = name.lowercased()
        return value.hasPrefix("voice_") || value.hasPrefix("voicekey_")
    }

    func voiceName(_ preset: GeminiLiveVoice, custom: String) -> String {
        let name = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return preset.rawValue }
        if self == .duplex && Self.isReplica(name) {
            return GeminiLiveVoice.defaultVoice.rawValue
        }
        return name
    }
}

enum DashScopeVAD: String, Codable, CaseIterable, Sendable {
    case semantic = "semantic_vad"
    case server = "server_vad"
}

struct DashScopeVoiceOptions: Codable, Equatable, Sendable {
    static let defaultModel = "qwen-audio-3.1-realtime-flash"
    static let liveModel = "qwen-audio-4.0-realtime-preview"
    static let liveService = "qwen-audio-3.1-live"
    static let models = [defaultModel, "qwen3.8-omni-flash-realtime", liveModel]
    enum Region: String, Codable, CaseIterable {
        case beijing = "cn-beijing", singapore = "ap-southeast-1"
    }

    var model = defaultModel {
        didSet { voice = effectiveVoice }
    }
    var voice = ""
    var vad: DashScopeVAD = .semantic
    var workspaceID: String?
    var region: Region?

    var modelID: String {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? Self.defaultModel : id
    }
    var isOmni38: Bool { modelID.lowercased().hasPrefix("qwen3.8-omni") }
    var isLive: Bool { [Self.liveModel, "qwen-audio-4-live", Self.liveService].contains(modelID.lowercased()) }
    private static let liveVoices = ["yunshu", "zhixia", "xiaoman", "wanfeng", "qingyou", "poxiao", "maiya", "wulong", "xuesong"]
    private static let omniVoices = ["Tina", "Cindy", "Raymond", "Serena", "longanlingxin"]
    private static let audioVoices = ["longanqian_v3.1"]
    var voices: [String] { isLive ? Self.liveVoices : (isOmni38 ? Self.omniVoices : Self.audioVoices) }
    var defaultVoice: String { voices[0] }
    var effectiveVoice: String {
        let name = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return defaultVoice }
        let preset = Self.liveVoices.contains(name) || Self.omniVoices.contains(name) || Self.audioVoices.contains(name)
        return preset && !voices.contains(name) ? defaultVoice : name
    }
    var detection: String {
        if isLive { return "duplex" }
        if vad == .server { return "server_vad" }
        return modelID.lowercased().hasPrefix("qwen-audio-3.1-") ? "smart_turn_v2" : "semantic_vad"
    }
}

extension DashScopeVoiceOptions {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? Self.defaultModel
        voice = try values.decodeIfPresent(String.self, forKey: .voice) ?? ""
        vad = (try? values.decodeIfPresent(DashScopeVAD.self, forKey: .vad)) ?? .semantic
        workspaceID = try values.decodeIfPresent(String.self, forKey: .workspaceID)
        region = try? values.decodeIfPresent(Region.self, forKey: .region)
        if !voice.isEmpty { voice = effectiveVoice }
    }
}

/// Resolved Gemini API Key & Base URL reused from the user's configured Gemini provider.
private struct IOSGeminiLiveCredentials: Codable {
    let apiKey: String
    let baseUrl: String
}

struct IOSGeminiLiveConfiguration: Equatable, Sendable {
    let providerId: String
    let providerName: String
    let apiKey: String
    let baseUrl: String

    var hostLabel: String {
        if let url = URL(string: baseUrl), let host = url.host, !host.isEmpty {
            return host == "generativelanguage.googleapis.com" ? "官方 API" : host
        }
        return "官方 API"
    }
}

/// ChatGPT account voices first, followed by the additional GPT-Live API voices.
enum CodexRealtimeVoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case wutong, yulan
    case breeze, ember, juniper, cove, sol, spruce, bubbie, maple
    case arbor, vale
    case bailin, tanyang
    case halo, vesper, pearl, quartz, ripple, willow, stone, aabha

    static let defaultVoice: CodexRealtimeVoice = .cove
    var id: String { rawValue }

    enum Group: String, CaseIterable {
        case mandarin = "普通话"
        case american = "英语（美国）"
        case english = "英语（英国）"
        case additional = "更多中英文音色"

        var voices: [CodexRealtimeVoice] { CodexRealtimeVoice.allCases.filter { $0.group == self } }
    }

    var group: Group {
        switch self {
        case .wutong, .yulan: .mandarin
        case .breeze, .ember, .juniper, .cove, .sol, .spruce, .bubbie, .maple: .american
        case .arbor, .vale: .english
        case .bailin, .tanyang, .halo, .vesper, .pearl, .quartz, .ripple, .willow, .stone, .aabha: .additional
        }
    }

    var requiresLive12: Bool { group == .mandarin || group == .additional }

    var shortLabel: String {
        switch self {
        case .wutong: "梧桐"
        case .yulan: "玉兰"
        default: rawValue.capitalized
        }
    }

    private var detail: String {
        switch self {
        case .wutong, .yulan: "普通话"
        case .breeze: "轻快灵动"
        case .ember: "明亮热情"
        case .juniper: "清亮开朗"
        case .cove: "沉稳自然"
        case .sol: "阳光清晰"
        case .spruce: "温和低沉"
        case .bubbie: "美式英语"
        case .maple: "温暖亲切"
        case .arbor: "从容稳重"
        case .vale: "柔和细腻"
        case .bailin: "中文女声 · 自然"
        case .tanyang: "中文男声 · 自然"
        case .halo: "英式女声"
        case .vesper: "英式男声"
        case .pearl: "澳式女声"
        case .quartz: "澳式女声 · 清亮"
        case .ripple: "澳式男声"
        case .willow: "爱尔兰女声"
        case .stone: "爱尔兰男声"
        case .aabha: "印式英语女声"
        }
    }

    var displayName: String { "\(shortLabel)（\(detail)）" }
    var pickerLabel: String { group == .additional ? "\(shortLabel) · \(detail)" : shortLabel }
}

/// Dedicated Keychain slot for Codex realtime voice authorization, isolated from chat providers.
enum IOSCodexVoiceAuthSlot {
    static let providerId = "__amber_codex_voice__"
}

/// Summary of an already signed-in Codex / ChatGPT subscription provider for voice calls.
struct IOSCodexVoiceAccountSummary: Equatable, Sendable {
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

enum MediaASRMode: String, Codable, CaseIterable, Sendable {
    case onlineFirst = "online_first"
    case localFirst = "local_first"
    case localOnly = "local_only"

    var label: String {
        switch self {
        case .onlineFirst: "在线优先"
        case .localFirst: "本机优先"
        case .localOnly: "仅本机"
        }
    }
}

/// Versioned iOS voice & TTS preferences (contains zero plaintext secrets).
struct IOSVoiceSettings: Codable, Equatable, Sendable {
    var activeTtsProfileId: String = TtsEngineProfile.systemProfileId
    var systemSpeechSpeed: Double = 1.0
    var profiles: [TtsEngineProfile] = []
    var callEngineMode: IOSVoiceCallEngineMode = .cascaded
    var codexRealtimeVoice: CodexRealtimeVoice = .cove
    var geminiLiveVoice: GeminiLiveVoice = .fola
    var geminiLiveModel: GeminiLiveModel = .standard
    var dashScopeVoice = DashScopeVoiceOptions()
    var companionNearFieldMode: CompanionNearFieldMode = .nearFieldGate
    var callInterruptMode: IOSVoiceCallInterruptMode = .auto
    var mediaAsrMode: MediaASRMode = .onlineFirst
    var asrMode: IOSVoiceASRMode = .onDevicePreferred
    var cloudAsrBaseUrl: String = ""
    var cloudAsrModel: String = "whisper-1"
    var cloudAsrLinkedProviderId: String? = nil
    var cloudAsrApiKeyRef: String? = nil
    var showLiveTranscriptInCall: Bool = true
    var customVocabulary: [String] = []

    enum CodingKeys: String, CodingKey {
        case activeTtsProfileId
        case systemSpeechSpeed
        case profiles
        case callEngineMode
        case codexRealtimeVoice
        case geminiLiveVoice
        case geminiLiveModel, dashScopeVoice
        case callInterruptMode, companionNearFieldMode
        case asrMode, mediaAsrMode
        case cloudAsrBaseUrl
        case cloudAsrModel
        case cloudAsrLinkedProviderId
        case cloudAsrApiKeyRef
        case showLiveTranscriptInCall
        case customVocabulary
    }

    init(
        activeTtsProfileId: String = TtsEngineProfile.systemProfileId,
        systemSpeechSpeed: Double = 1.0,
        profiles: [TtsEngineProfile] = [],
        callEngineMode: IOSVoiceCallEngineMode = .cascaded,
        codexRealtimeVoice: CodexRealtimeVoice = .cove,
        geminiLiveVoice: GeminiLiveVoice = .fola,
        geminiLiveModel: GeminiLiveModel = .standard,
        callInterruptMode: IOSVoiceCallInterruptMode = .auto,
        asrMode: IOSVoiceASRMode = .onDevicePreferred,
        cloudAsrBaseUrl: String = "",
        cloudAsrModel: String = "whisper-1",
        cloudAsrLinkedProviderId: String? = nil,
        cloudAsrApiKeyRef: String? = nil,
        showLiveTranscriptInCall: Bool = true,
        customVocabulary: [String] = []
    ) {
        self.activeTtsProfileId = activeTtsProfileId
        self.systemSpeechSpeed = systemSpeechSpeed
        self.profiles = profiles
        self.callEngineMode = callEngineMode
        self.codexRealtimeVoice = codexRealtimeVoice
        self.geminiLiveVoice = geminiLiveVoice
        self.geminiLiveModel = geminiLiveModel
        self.callInterruptMode = callInterruptMode
        self.asrMode = asrMode
        self.cloudAsrBaseUrl = cloudAsrBaseUrl
        self.cloudAsrModel = cloudAsrModel
        self.cloudAsrLinkedProviderId = cloudAsrLinkedProviderId
        self.cloudAsrApiKeyRef = cloudAsrApiKeyRef
        self.showLiveTranscriptInCall = showLiveTranscriptInCall
        self.customVocabulary = customVocabulary
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activeTtsProfileId = try container.decodeIfPresent(String.self, forKey: .activeTtsProfileId) ?? TtsEngineProfile.systemProfileId
        systemSpeechSpeed = try container.decodeIfPresent(Double.self, forKey: .systemSpeechSpeed) ?? 1.0
        profiles = try container.decodeIfPresent([TtsEngineProfile].self, forKey: .profiles) ?? []
        callEngineMode = (try? container.decodeIfPresent(IOSVoiceCallEngineMode.self, forKey: .callEngineMode)) ?? .cascaded
        codexRealtimeVoice = try container.decodeIfPresent(String.self, forKey: .codexRealtimeVoice)
            .flatMap(CodexRealtimeVoice.init(rawValue:)) ?? .defaultVoice
        geminiLiveVoice = (try? container.decodeIfPresent(GeminiLiveVoice.self, forKey: .geminiLiveVoice)) ?? .fola
        dashScopeVoice = (try? container.decodeIfPresent(DashScopeVoiceOptions.self, forKey: .dashScopeVoice)) ?? .init()
        geminiLiveModel = (try? container.decodeIfPresent(GeminiLiveModel.self, forKey: .geminiLiveModel)) ?? .standard
        companionNearFieldMode = (try? container.decode(CompanionNearFieldMode.self, forKey: .companionNearFieldMode)) ?? .nearFieldGate
        callInterruptMode = try container.decodeIfPresent(IOSVoiceCallInterruptMode.self, forKey: .callInterruptMode) ?? .auto
        mediaAsrMode = try container.decodeIfPresent(MediaASRMode.self, forKey: .mediaAsrMode) ?? .onlineFirst
        asrMode = try container.decodeIfPresent(IOSVoiceASRMode.self, forKey: .asrMode) ?? .onDevicePreferred
        cloudAsrBaseUrl = try container.decodeIfPresent(String.self, forKey: .cloudAsrBaseUrl) ?? ""
        cloudAsrModel = try container.decodeIfPresent(String.self, forKey: .cloudAsrModel) ?? "whisper-1"
        cloudAsrLinkedProviderId = try container.decodeIfPresent(String.self, forKey: .cloudAsrLinkedProviderId)
        cloudAsrApiKeyRef = try container.decodeIfPresent(String.self, forKey: .cloudAsrApiKeyRef)
        showLiveTranscriptInCall = try container.decodeIfPresent(Bool.self, forKey: .showLiveTranscriptInCall) ?? true
        customVocabulary = try container.decodeIfPresent([String].self, forKey: .customVocabulary) ?? []
    }
}

struct IOSOpenAICompatibleProviderSummary: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let baseUrl: String
    let hasApiKey: Bool
}

#if os(iOS)
extension IOSSharedSettingsStore {
    static let voiceSettingsChanged = Notification.Name("Amber.voiceSettingsChanged")
    static let voiceSettingsDefaultsKey = "app.amber.ios.voiceSettings.v1"

    static func readVoiceSettings(defaults: UserDefaults = .standard) -> IOSVoiceSettings {
        guard let data = defaults.data(forKey: voiceSettingsDefaultsKey),
              let decoded = try? JSONDecoder().decode(IOSVoiceSettings.self, from: data) else {
            return IOSVoiceSettings()
        }
        return decoded
    }

    var voiceSettings: IOSVoiceSettings {
        get { Self.readVoiceSettings(defaults: defaults) }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.voiceSettingsDefaultsKey)
            notifyVoiceSettingsChanged()
            NotificationCenter.default.post(name: Self.voiceSettingsChanged, object: self)
        }
    }

    func activeTtsProfile() -> TtsEngineProfile {
        let settings = voiceSettings
        if settings.activeTtsProfileId != TtsEngineProfile.systemProfileId,
           let matched = settings.profiles.first(where: { $0.id == settings.activeTtsProfileId }) {
            return matched
        }
        return TtsEngineProfile.systemDefault(speed: settings.systemSpeechSpeed)
    }

    func selectActiveTtsProfile(id: String) {
        var settings = voiceSettings
        if id == TtsEngineProfile.systemProfileId || settings.profiles.contains(where: { $0.id == id }) {
            settings.activeTtsProfileId = id
            voiceSettings = settings
        }
    }

    func setSystemSpeechSpeed(_ speed: Double) {
        var settings = voiceSettings
        settings.systemSpeechSpeed = min(max(speed, 0.5), 2.0)
        voiceSettings = settings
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
            guard storeVoiceCredential(key: keyRef, value: rawKey) else { return nil }
            updated.apiKeyRef = keyRef
        } else if updated.apiKeyRef == nil, loadVoiceCredential(key: keyRef) != nil {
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
        if removed.apiKeyRef != nil || loadVoiceCredential(key: keyRef) != nil {
            guard deleteVoiceCredential(key: keyRef) else { return false }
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
                  let openAI = openAICompatibleProvider(byId: linkedId),
                  CloudTTSClient.httpEndpoint(baseUrl: openAI.baseUrl, appending: "/audio/speech") != nil else { return nil }
            let trimmed = openAI.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed == IOSCredentialRedactor.mask ? nil : trimmed
        }
        let keyRef = profile.apiKeyRef ?? IOSCredentialSideTable.ttsApiKey(profileId: profile.id)
        let loaded = loadVoiceCredential(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let loaded, !loaded.isEmpty, loaded != IOSCredentialRedactor.mask {
            return loaded
        }
        return nil
    }

    func resolvedTtsBaseUrl(for profile: TtsEngineProfile) -> String {
        if let linkedId = profile.linkedChatProviderId, profile.provider == .openaiCompatible,
           let openAI = openAICompatibleProvider(byId: linkedId) {
            return openAI.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let explicit = profile.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return explicit
        }
        return profile.provider.defaultBaseUrl
    }

    @discardableResult
    func setCloudAsrApiKey(_ apiKey: String?) -> Bool {
        var settings = voiceSettings
        let keyRef = IOSCredentialSideTable.voiceAsrApiKey()
        if let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            guard storeVoiceCredential(key: keyRef, value: trimmed),
                  loadVoiceCredential(key: keyRef) == trimmed else { return false }
            settings.cloudAsrApiKeyRef = keyRef
        } else {
            guard deleteVoiceCredential(key: keyRef), loadVoiceCredential(key: keyRef) == nil else { return false }
            settings.cloudAsrApiKeyRef = nil
        }
        voiceSettings = settings
        return voiceSettings.cloudAsrApiKeyRef == settings.cloudAsrApiKeyRef
    }

    func resolvedCloudAsrConfiguration(allowChatProviderFallback: Bool = true) -> (baseUrl: String, apiKey: String?, model: String) {
        let settings = voiceSettings
        let model = settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "whisper-1"
            : settings.cloudAsrModel.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Explicit linked chat provider
        if let linkedId = settings.cloudAsrLinkedProviderId, !linkedId.isEmpty {
            guard let openAI = openAICompatibleProvider(byId: linkedId) else { return ("", nil, model) }
            let key = openAI.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return (openAI.baseUrl, key.isEmpty || key == IOSCredentialRedactor.mask ? nil : key, model)
        }

        // 2. Standalone cloud ASR Keychain key
        if let keyRef = settings.cloudAsrApiKeyRef,
           let key = loadVoiceCredential(key: keyRef)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            return (url.isEmpty ? "https://api.openai.com/v1" : url, key, model)
        }

        // 3. Opportunistically reuse the first enabled OpenAI-compatible provider with a key
        let url = settings.cloudAsrBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowChatProviderFallback, url.isEmpty, let fallback = firstOpenAICompatibleProviderWithKey() {
            return (fallback.baseUrl, fallback.apiKey, model)
        }

        return (url.isEmpty ? "https://api.openai.com/v1" : url, nil, model)
    }

    func signedInCodexVoiceAccount() -> IOSCodexVoiceAccountSummary? {
        let codexProviders = snapshot.providers.compactMap { provider -> ProviderSetting.OpenAI? in
            guard let openAI = provider as? ProviderSetting.OpenAI,
                  IOSCodexProviderResolver.isCodexProvider(openAI) else { return nil }
            return openAI
        }
        let ordered = codexProviders.sorted { lhs, rhs in
            lhs.enabled && !rhs.enabled
        }
        for openAI in ordered {
            let key = IOSCodexProviderResolver.providerKey(openAI)
            if let tokens = IOSCodexAuthStore.load(providerId: key) {
                let name = openAI.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return IOSCodexVoiceAccountSummary(
                    providerId: key,
                    providerName: name.isEmpty ? "ChatGPT / Codex" : name,
                    email: tokens.email,
                    planType: tokens.planType,
                    accountId: tokens.accountId
                )
            }
        }
        if let tokens = IOSCodexAuthStore.load(providerId: IOSCodexVoiceAuthSlot.providerId) {
            return IOSCodexVoiceAccountSummary(
                providerId: IOSCodexVoiceAuthSlot.providerId,
                providerName: "ChatGPT 语音通道",
                email: tokens.email,
                planType: tokens.planType,
                accountId: tokens.accountId
            )
        }
        return nil
    }

    func signedInChatGptSiwcEmail() -> String? {
        let siwcProviders = snapshot.providers.compactMap { provider -> ProviderSetting.OpenAI? in
            guard let openAI = provider as? ProviderSetting.OpenAI,
                  openAI.authMode == OpenAIAuthMode.chatgptSiwc else { return nil }
            return openAI
        }
        let ordered = siwcProviders.sorted { lhs, rhs in
            lhs.enabled && !rhs.enabled
        }
        for openAI in ordered {
            let key = IOSCodexProviderResolver.providerKey(openAI)
            guard let credentials = IOSChatGptSiwcAuthStore.load(providerId: key) else { continue }
            for candidate in [credentials.email, credentials.name, openAI.name] {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    return trimmed
                }
            }
            return "ChatGPT"
        }
        return nil
    }

    // A custom voice may be a replication key. Keep it out of exported settings and app_config.
    var geminiLiveCustomVoice: String {
        loadVoiceCredential(key: IOSCredentialSideTable.geminiLiveCustomVoice) ?? ""
    }

    func saveGeminiLiveCustomVoice(_ value: String) throws {
        let slot = IOSCredentialSideTable.geminiLiveCustomVoice
        let saved = value.isEmpty ? (geminiLiveCustomVoice.isEmpty || deleteVoiceCredential(key: slot))
            : storeVoiceCredential(key: slot, value: value)
        guard saved else { throw GeminiLiveError.setupFailed("音色保存失败") }
        notifyVoiceSettingsChanged()
    }

    func clearGeminiLiveConfiguration() throws {
        let slot = IOSCredentialSideTable.geminiLiveCredentials
        if loadVoiceCredential(key: slot) != nil, !deleteVoiceCredential(key: slot) {
            throw GeminiLiveError.credentialSaveFailed
        }
        notifyVoiceSettingsChanged()
    }

    func saveGeminiLiveConfiguration(apiKey: String, baseUrl: String) throws {
        let input = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = baseUrl.nilIfBlank ?? IOSGeminiConstants.apiKeyDefaultBaseUrl
        guard GeminiLiveWireProtocol.webSocketURL(baseUrl: endpoint, apiKey: "") != nil else {
            throw GeminiLiveError.invalidEndpoint
        }
        let existing = resolvedGeminiLiveConfiguration()
        let key = input.isEmpty && endpoint == existing?.baseUrl ? (existing?.apiKey ?? "") : input
        guard !key.isEmpty, key != IOSCredentialRedactor.mask else {
            throw GeminiLiveError.missingConfiguration
        }
        let data = try JSONEncoder().encode(IOSGeminiLiveCredentials(apiKey: key, baseUrl: endpoint))
        guard storeVoiceCredential(key: IOSCredentialSideTable.geminiLiveCredentials,
                                   value: String(decoding: data, as: UTF8.self)) else {
            throw GeminiLiveError.credentialSaveFailed
        }
        notifyVoiceSettingsChanged()
    }

    /// Resolves the user's configured Gemini API Key & Base URL for Gemini Live voice calls.
    /// Reuses a Gemini chat provider when no dedicated voice credential has been saved.
    func resolvedGeminiLiveConfiguration() -> IOSGeminiLiveConfiguration? {
        if let raw = loadVoiceCredential(key: IOSCredentialSideTable.geminiLiveCredentials),
           let credentials = try? JSONDecoder().decode(IOSGeminiLiveCredentials.self, from: Data(raw.utf8)),
           !credentials.apiKey.isEmpty {
            return IOSGeminiLiveConfiguration(
                providerId: IOSCredentialSideTable.geminiLiveCredentials,
                providerName: "Gemini Live",
                apiKey: credentials.apiKey,
                baseUrl: credentials.baseUrl
            )
        }
        let googleProviders = snapshot.providers.compactMap { provider -> ProviderSetting.Google? in
            guard let google = provider as? ProviderSetting.Google,
                  google.authMode == GoogleAuthMode.apiKey,
                  !google.vertexAI else { return nil }
            return google
        }
        let ordered = googleProviders.sorted { lhs, rhs in
            lhs.enabled && !rhs.enabled
        }
        for google in ordered {
            let apiKey = google.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !apiKey.isEmpty, apiKey != IOSCredentialRedactor.mask else { continue }
            let rawBase = google.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseUrl = rawBase.isEmpty ? IOSGeminiConstants.apiKeyDefaultBaseUrl : rawBase
            let name = google.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return IOSGeminiLiveConfiguration(
                providerId: IOSGeminiProviderResolver.providerKey(google),
                providerName: name.isEmpty ? "Gemini" : name,
                apiKey: apiKey,
                baseUrl: baseUrl
            )
        }
        return nil
    }

    func availableOpenAICompatibleChatProviders() -> [IOSOpenAICompatibleProviderSummary] {
        snapshot.providers.compactMap { provider in
            guard let openAI = provider as? ProviderSetting.OpenAI,
                  openAI.authMode != .chatgptSiwc else { return nil }
            let id = openAI.id.description()
            let key = openAI.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return IOSOpenAICompatibleProviderSummary(
                id: id,
                name: openAI.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "OpenAI" : openAI.name,
                baseUrl: openAI.baseUrl,
                hasApiKey: !key.isEmpty && key != IOSCredentialRedactor.mask
            )
        }
    }

    private func openAICompatibleProvider(byId id: String) -> ProviderSetting.OpenAI? {
        snapshot.providers.compactMap { $0 as? ProviderSetting.OpenAI }.first {
            $0.id.description().caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private func firstOpenAICompatibleProviderWithKey() -> ProviderSetting.OpenAI? {
        snapshot.providers.compactMap { $0 as? ProviderSetting.OpenAI }.first {
            $0.enabled && $0.authMode != .chatgptSiwc && !$0.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
#endif
