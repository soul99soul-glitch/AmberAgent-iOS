import Foundation
import Observation

/// Unified full-duplex voice call state machine with fine-grained speech, tool,
/// interruption, and inline error states.
enum VoiceCallPhase: String, Equatable, Sendable {
    case idle
    case connecting
    /// Automatically reconnecting after a recoverable unexpected drop while preserving call state.
    case reconnecting
    /// Ready and waiting for the user to start speaking.
    case listening
    /// User speech actively detected (VAD / live partial transcript).
    case hearing
    /// Model reasoning / waiting for first response tokens.
    case thinking
    /// Running tools or remote Mac/Cloud tasks during the call.
    case acting
    /// Agent actively speaking streamed TTS audio.
    case speaking
    /// Brief (~1.4s) interruption banner before settling back into listening.
    case interrupted
    /// Inline failure state keeping clear human-readable reason + retry/close controls.
    case failed
    case ended

    var isActive: Bool {
        switch self {
        case .connecting, .reconnecting, .listening, .hearing, .thinking, .acting, .speaking, .interrupted:
            return true
        case .idle, .failed, .ended:
            return false
        }
    }

    /// Whether the TalkBar / voice surface should remain visible in the chat dock.
    var keepsCallSurfaceVisible: Bool {
        isActive || self == .failed
    }

    /// Whether microphone capture is open for user speech input.
    var acceptsUserSpeech: Bool {
        self == .listening || self == .hearing || self == .interrupted
    }

    var title: String {
        switch self {
        case .idle: "未通话"
        case .connecting: "正在接通…"
        case .reconnecting: "正在重连…"
        case .listening: "正在聆听"
        case .hearing: "听见你在说…"
        case .thinking: "正在思考"
        case .acting: "正在处理任务"
        case .speaking: "正在说话"
        case .interrupted: "已打断，请说"
        case .failed: "通话中断"
        case .ended: "通话已结束"
        }
    }

    func displayTitle(isCompanionModeActive: Bool) -> String {
        if self == .listening && isCompanionModeActive {
            return "正在陪聊"
        }
        return title
    }
}

/// Unified Inline Voice presentation modes:
/// - `inlineTalkBar` (default, Poki PR #250 style): composer morphs in-place into TalkBar
///   while the live chat timeline stays visible above with a subtle reactive bottom glow.
/// - `immersiveOrb` (optional): full Amber breathing orb view, toggleable with one tap.
enum VoiceCallPresentationMode: String, Equatable, Sendable {
    case inlineTalkBar
    case immersiveOrb
}

/// Active audio output route during a call.
enum VoiceAudioRoute: String, Equatable, Sendable {
    case speaker
    case receiver
    case bluetooth
    case headphones

    var isHeadworn: Bool {
        self == .bluetooth || self == .headphones
    }

    var title: String {
        switch self {
        case .speaker: "扬声器"
        case .receiver: "听筒"
        case .bluetooth: "蓝牙耳机"
        case .headphones: "耳机"
        }
    }

    var systemImage: String {
        switch self {
        case .speaker: "speaker.wave.2.fill"
        case .receiver: "phone.fill"
        case .bluetooth: "airpodspro"
        case .headphones: "headphones"
        }
    }
}

/// Semantic Endpointing policy:
/// - Regular complete clauses commit after ~1050ms of silence.
/// - Incomplete clauses (trailing comma, ellipsis, or unfinished connector words) wait ~1750ms
///   so the agent does not cut the user off mid-thought.
/// - Rapid barge-in (interrupting while thinking/acting or within 5s of speech onset) widens
///   the silence floor to 2.4s (escalating to 3.2s on consecutive rapid barge-ins).
enum VoiceSemanticEndpointingPolicy {
    static let regularSilenceSeconds: TimeInterval = 1.05
    static let incompleteClauseSilenceSeconds: TimeInterval = 1.75
    static let rapidBargeInSpeakingWindowSeconds: TimeInterval = 5.0
    static let postBargeInPatienceFirstFloorSeconds: TimeInterval = 2.40
    static let postBargeInPatienceEscalatedFloorSeconds: TimeInterval = 3.20

    private static let incompleteTrailingPunctuation: [String] = [
        "，", ",", "、", "：", ":", "…", "...", "—", "-", "；", ";"
    ]

    private static let incompleteTrailingConnectors: [String] = [
        "然后呢", "然后", "但是", "不过", "因为", "所以", "如果", "就是",
        "那个", "嗯", "啊", "还有", "另外", "我想问一下", "我想问",
        "请问一下", "帮我看一下", "麻烦帮我", "顺便", "其实",
        "and", "but", "so", "because", "if", "well", "um", "uh", "like"
    ]

    static func effectiveSilenceDuration(
        baseSeconds: TimeInterval,
        patienceFloorSeconds: TimeInterval
    ) -> TimeInterval {
        max(baseSeconds, max(0, patienceFloorSeconds))
    }

    static func postBargeInPatienceFloor(consecutiveRapidInterruptions: Int) -> TimeInterval {
        switch consecutiveRapidInterruptions {
        case ..<1:
            return 0
        case 1:
            return postBargeInPatienceFirstFloorSeconds
        default:
            return postBargeInPatienceEscalatedFloorSeconds
        }
    }

    static func recommendedSilenceDuration(
        forPartialTranscript text: String,
        patienceFloorSeconds: TimeInterval = 0
    ) -> TimeInterval {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return effectiveSilenceDuration(baseSeconds: regularSilenceSeconds, patienceFloorSeconds: patienceFloorSeconds)
        }

        for suffix in incompleteTrailingPunctuation {
            if trimmed.hasSuffix(suffix) {
                return effectiveSilenceDuration(
                    baseSeconds: incompleteClauseSilenceSeconds,
                    patienceFloorSeconds: patienceFloorSeconds
                )
            }
        }

        let lowered = trimmed.lowercased()
        for connector in incompleteTrailingConnectors {
            if connector.allSatisfy(\.isASCII) {
                if lowered == connector || lowered.hasSuffix(" \(connector)") {
                    return effectiveSilenceDuration(
                        baseSeconds: incompleteClauseSilenceSeconds,
                        patienceFloorSeconds: patienceFloorSeconds
                    )
                }
            } else if lowered.hasSuffix(connector) {
                return effectiveSilenceDuration(
                    baseSeconds: incompleteClauseSilenceSeconds,
                    patienceFloorSeconds: patienceFloorSeconds
                )
            }
        }

        return effectiveSilenceDuration(baseSeconds: regularSilenceSeconds, patienceFloorSeconds: patienceFloorSeconds)
    }
}

/// Apply the wait to the utterance being recognized. Only count it once the
/// transcript is accepted as an interruption, since it may be a backchannel.
struct VoiceBargeInPatience {
    var playbackStartedAt: TimeInterval?
    private var consecutiveCount = 0
    private var pendingCount: Int?

    var detected: Bool { pendingCount != nil }
    var floorSeconds: TimeInterval {
        VoiceSemanticEndpointingPolicy.postBargeInPatienceFloor(
            consecutiveRapidInterruptions: pendingCount ?? consecutiveCount
        )
    }

    mutating func detect(at now: TimeInterval) {
        guard !detected else { return }
        let elapsed = now - (playbackStartedAt ?? now)
        pendingCount = elapsed <= VoiceSemanticEndpointingPolicy.rapidBargeInSpeakingWindowSeconds
            ? min(2, consecutiveCount + 1) : 0
    }

    mutating func confirm(at now: TimeInterval) {
        detect(at: now)
        consecutiveCount = pendingCount ?? 0
        pendingCount = nil
        playbackStartedAt = nil
    }

    mutating func discardDetection() {
        pendingCount = nil
    }

    mutating func resetCount() {
        pendingCount = nil
        consecutiveCount = 0
    }
}

/// Barge-in & backchannel guard policy governing automatic TTS interruption,
/// explicit stop commands, and lightweight acknowledgement filtering.
enum VoiceBargeInPolicy {
    /// Sustained human speech duration required to trigger automatic barge-in (220ms).
    static let sustainedSpeechDuration: TimeInterval = 0.22
    /// Smooth audio fade-out duration on interruption (50ms).
    static let interruptFadeOutMs: Int = 50
    /// Duration the brief `.interrupted` visual pill stays visible before settling to `.listening`.
    static let interruptedBannerDuration: TimeInterval = 1.4

    private static let backchannelTokens: Set<String> = [
        "嗯", "嗯嗯", "哦", "噢", "啊", "好", "好的", "好嘞", "好哒", "行", "行吧",
        "对", "对对", "对的", "是的", "明白", "收到", "了解", "知道了", "继续", "可以",
        "ok", "okay", "yeah", "yep", "yes", "uh-huh", "uh huh", "mm", "mhm", "mm-hmm", "got it", "right"
    ]

    private static let explicitStopPhrases: Set<String> = [
        "停", "停一下", "先停一下", "别说了", "先别说了", "先别发了", "别发了",
        "停止", "暂停", "取消", "算了", "不用了", "打住",
        "stop", "stop it", "cancel", "hold on", "wait stop", "never mind"
    ]

    static func shouldTriggerAutomaticBargeIn(
        mode: IOSVoiceCallInterruptMode,
        route: VoiceAudioRoute
    ) -> Bool {
        switch mode {
        case .auto:
            return true
        case .headphonesOnly:
            return route.isHeadworn
        case .pushToTalk:
            return false
        }
    }

    /// True when the utterance is a very short conversational acknowledgement ("嗯", "好的", "ok")
    /// that should NOT falsely kill an active useful response or trigger a redundant turn.
    static func isLightweightBackchannel(_ text: String) -> Bool {
        let normalized = normalizeDirectiveText(text)
        guard !normalized.isEmpty, normalized.count <= 8 else { return false }
        return backchannelTokens.contains(normalized)
    }

    /// True when the user gives an explicit stop/abort command ("停", "先别发了", "stop").
    static func isExplicitStopCommand(_ text: String) -> Bool {
        let normalized = normalizeDirectiveText(text)
        guard !normalized.isEmpty, normalized.count <= 14 else { return false }
        if explicitStopPhrases.contains(normalized) {
            return true
        }
        return normalized.hasPrefix("先别发") || normalized.hasPrefix("先停") || normalized.hasPrefix("别说了")
    }

    private static func normalizeDirectiveText(_ raw: String) -> String {
        let punctuation = CharacterSet.punctuationCharacters
            .union(.whitespacesAndNewlines)
            .union(.symbols)
        return raw.trimmingCharacters(in: punctuation).lowercased()
    }
}

/// Spoken-style system prompt dynamically injected ONLY while a voice call is active
/// for the current conversation, and immediately revoked upon hang-up.
enum VoiceCallPromptPolicy {
    static let peerDelegation = "查询在线设备、查看最新跨端回执，或让 iPhone、小米、OPPO、鸿蒙、Mac 执行任务时，统一调用 delegate_to_main_brain。异步回执会自动推送到当前通话，收到后简短告知用户，勿重复派发。查询当前位置、附近地点或导航打车时，先调用 delegate_to_main_brain 通过 get_current_location 获取定位，再配合地图或出行工具。"

    static let sectionName = "voiceCall"
    static let realtimeHangupCommand = #"voice_call(action="end")"#
    static let realtimeHangupInstruction = """
    - 当用户明确说“挂了吧”“拜拜”“先这样”或要求结束通话，先简短自然道别，随即发起 client 委派，委派 prompt 只填写 \(realtimeHangupCommand)，请 Amber 主脑执行。挂断交给工具，别假装已经挂断。委派结果已安排挂断时，无需再播报。
    """

    @MainActor static var spokenStylePrompt: String {
        let registry = VoiceCallRuntimeRegistry.shared
        let time = registry.clockContext?() ?? ""
        let companionActive = registry.isCompanionModeActive?() ?? false
        let companionStatus = registry.companionStatusSummary?() ?? "当前陪伴状态：未开启。"
        #if os(iOS)
        let sendInstruction = "本通话里需要文字交付时必须先调用 `send_to_chat` 把完整资料与链接发到主对话流，收到 visible=true 后才能告知已发送。"
            + "调用 `set_voice_companion_mode` 开关或续时陪伴（传 enabled，可选 durationMinutes、intervalSeconds、nextInSeconds 与 contextHint），调用 `get_voice_companion_status` 查询当前真实陪伴状态与剩余时长（也兼容 voice_call 工具）。"
        #else
        let sendInstruction = ""
        #endif
        return baseStyle(companionActive: companionActive)
            + "\n" + time
            + "\n" + companionStatus
            + "\n" + VoiceCompanionRequest.guidance
            + "\n" + sendInstruction
    }

    static let baseStyle = baseStyle(companionActive: false)

    static func baseStyle(companionActive: Bool) -> String {
        let pacingRule = companionActive
            ? "2. 当前处于主动陪伴模式：不必受限于 1–3 句短话，可以按聊天气氛与人设自然展开，把故事、经历或话题讲完整、讲生动，再自然留出停顿让对方接话或由你稍后继续接着聊。"
            : "2. 普通通话时先直接给核心结论，控制在 1–3 句短话内，留出对方接话和追问的呼吸感。开启主动陪伴后，可以自然讲完整个故事或话题。"
        return """
        【语音通话模式（仅本通电话生效）】
        你正在与用户进行实时语音通话。请遵守以下口语交流规则：
        1. 口播部分像真人打电话一样自然简洁地说话，口语回复里不要念出 Markdown 排版符号（如 #、**、列表编号、代码块标记、表格线、裸网址）。
        \(pacingRule)
        3. 双轨交付：口头只提炼 1–2 句核心结论，不念裸网址和排版符号；但凡需要把查到的资料、链接、代码、图文、表格或长清单留给用户在屏幕上查看，或用户明确要求“放到对话里”时，必须按当前通道的交付规则把完整内容与链接真实写入主对话流，确认成功后再简短口播告知用户。严禁未实际发送就口头声称“已经放到对话里了”。
        4. 区分停顿指令与轻附和：若用户明确说“停”“先别发了”“先取消”，立即中止当前回复或任务并简短确认；若仅是极短附和（如“嗯”“好的”），保持自然节奏，不要把它当成打断或新需求反复追问。
        5. 看图互动：当用户说要给你看照片、截图或随手拍东西时，自然提示对方直接点通话条里的拍照或选图按钮，发进来后你会立刻看图并口播结论。
        """
    }
}

struct VoiceSendToChatRequest: Codable, Equatable, Sendable {
    static let name = "send_to_chat"
    static let description = "在语音通话期间，将查到的资料、链接、代码、表格、清单或任何需要用户在屏幕上查看/保存的完整内容真实发送到主对话流中，立即可见。只有收到 visible=true 的成功回执后才告知用户已发到对话里，失败时如实说明，不要口头念出裸网址或 Markdown 符号。"
    static let schema = #"{"type":"object","properties":{"content":{"type":"string","description":"要发送到主对话流的完整内容（支持 Markdown、链接、代码、表格、清单等）"},"title":{"type":"string","description":"可选，简短标题，用于在对话消息顶部标注主题"}},"required":["content"],"additionalProperties":false}"#

    let content: String
    var title: String?

    static func decode(_ json: String) -> Self? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
            return nil
        }
        return decode(from: object)
    }

    static func decode(from dictionary: [String: Any]) -> Self? {
        guard let rawContent = dictionary["content"] as? String else { return nil }
        let content = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return nil }
        let rawTitle = (dictionary["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        return Self(content: content, title: title)
    }

    var formattedMessageText: String {
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return trimmedContent
        }
        return "**\(title)**\n\n\(trimmedContent)"
    }
}

enum VoiceCallTool {
    static let name = "voice_call"
    static let invitationIdentifierPrefix = "amber.voice-call-invitation."
    static let invitationTitle = "Amber 邀请你语音通话"
    static let invitationBody = "点按接通语音。"
    static let description = "发起、结束、查询 Amber 语音通话，或在通话中开关主动陪伴模式。仅当用户明确要求语音通话或明确同意语音联系时调用 start。用户要求挂断时调用 end，默认等当前回复播完再挂断；在标准语音中，调用 end 后用一句自然的告别语作为最终回复。通话中用 action=\"set_voice_companion_mode\" 作为你的主动陪伴开关：打开后系统会在安静停顿时把话筒交回给你，方便你自然主动开口陪聊。"
    static let schema = #"{"type":"object","properties":{"action":{"type":"string","enum":["start","end","status","set_voice_companion_mode"]},"enabled":{"type":"boolean","description":"用于 set_voice_companion_mode：true 开启或续时主动陪伴，false 退出陪伴并回到普通通话"},"durationMinutes":{"type":"integer","minimum":1,"description":"用于 set_voice_companion_mode：开启或新增延长的分钟数，首次默认 30，已开启时仅调频或预约不加时"},"intervalSeconds":{"type":"integer","minimum":0,"description":"常态静默秒数，默认 10，0 安静陪伴或至少 5。已开启时只调频不续时"},"nextInSeconds":{"type":"integer","minimum":5,"description":"预约一次主动接话，秒数至少 5，不自动续时"},"interval_seconds":{"type":"integer","description":"intervalSeconds 的别名"},"next_in_seconds":{"type":"integer","description":"nextInSeconds 的别名"},"contextHint":{"type":"string","description":"用于 set_voice_companion_mode：可选，记下此刻的场景、氛围或话题线索"},"reason":{"type":"string"},"immediate":{"type":"boolean","default":false,"description":"仅用于 end，立即挂断并跳过告别播报"}},"required":["action"],"additionalProperties":false}"#

    enum Action: String, Decodable {
        case start, end, status
        case companion = "set_voice_companion_mode"

        var title: String {
            switch self {
            case .start: "发起语音通话"
            case .end: "结束语音通话"
            case .status: "查看通话状态"
            case .companion: "调整语音陪伴"
            }
        }
    }

    struct Request: Decodable {
        let action: Action
        let reason: String?
        let immediate: Bool?

        static func parse(_ input: String) -> Self? {
            try? JSONDecoder().decode(Self.self, from: Data(input.utf8))
        }
    }

    static func title(for input: String) -> String {
        Request.parse(input)?.action.title ?? "语音通话"
    }

    static func result(_ status: String, ok: Bool = true, fields: [String: Any] = [:]) -> String {
        var payload = fields
        payload["ok"] = ok
        payload["status"] = status
        let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? #"{"ok":false,"status":"encoding_failed"}"#
    }

    static func resultStatus(_ result: String) -> String? {
        let fields = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        return fields?["status"] as? String
    }

    static func status(
        phase: VoiceCallPhase, realtime: Bool, conversationID: String?, appActive: Bool, microphone: String,
        companionActive: Bool = false, companionRemainingMinutes: Int? = nil, companionContextHint: String? = nil,
        pacingFields: [String: Any] = [:]
    ) -> String {
        result("ok", fields: pacingFields.merging([
            "in_call": phase.isActive,
            "mode": realtime ? "realtime" : "standard",
            "phase": phase.rawValue,
            "conversation_id": conversationID as Any? ?? NSNull(),
            "app_active": appActive,
            "microphone_permission": microphone,
            "companion_active": companionActive,
            "companion_remaining_minutes": companionRemainingMinutes as Any? ?? NSNull(),
            "companion_context_hint": companionContextHint as Any? ?? NSNull(),
        ]) { _, value in value })
    }

    static func invitationInfo(conversationID: String) -> [String: String] {
        ["conversationID": conversationID, "autoDial": "true"]
    }
}

@MainActor
final class VoiceCallGracefulHangup {
    private var timeout: Task<Void, Never>?
    private var completion: Task<Void, Never>?
    private var end: (() -> Void)?
    private var realtimeSegmentFinished = false
    private var realtimeOutputActive = false

    var isPending: Bool { end != nil }

    func request(realtime: Bool, end: @escaping () -> Void) {
        guard self.end == nil else { return }
        self.end = end
        renewTimeout()
        if realtime { finishRealtimeIfQuiet() }
    }

    // Limit stalls, not the time from the tool request to the last audible frame.
    private func renewTimeout() {
        guard isPending else { return }
        timeout?.cancel()
        timeout = task(after: .seconds(45))
    }

    func playbackBegan() {
        completion?.cancel()
        completion = nil
        renewTimeout()
    }

    func finish(after delay: Duration = .milliseconds(800)) {
        guard end != nil, completion == nil else { return }
        timeout?.cancel()
        completion = task(after: delay)
    }

    func realtimeTurnBegan() {
        realtimeSegmentFinished = false
        playbackBegan()
    }

    func realtimeTurnFinished() {
        realtimeSegmentFinished = true
        finishRealtimeIfQuiet()
    }

    func updateRealtimeOutput(level: Float) {
        let active = level >= 0.015
        guard realtimeOutputActive != active else { return }
        updateRealtimePlayback(active: active)
    }

    func updateRealtimePlayback(active: Bool) {
        realtimeOutputActive = active
        if active {
            playbackBegan()
        } else {
            renewTimeout()
            finishRealtimeIfQuiet()
        }
    }

    func reset() {
        timeout?.cancel()
        completion?.cancel()
        timeout = nil
        completion = nil
        end = nil
        realtimeSegmentFinished = false
        realtimeOutputActive = false
    }

    private func finishRealtimeIfQuiet() {
        if realtimeSegmentFinished && !realtimeOutputActive { finish(after: .seconds(1)) }
    }

    private func task(after delay: Duration) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let end = self.end else { return }
            reset()
            end()
        }
    }
}

struct VoiceCallRecapCandidate: Equatable, Sendable {
    let id: String
    let durationSeconds: Int
    let conversationId: String?
    let endedAt: Date
}

/// Lightweight registry tracking which conversations currently have an active voice call
/// so `ChatRuntimeContextBuilder` injects `VoiceCallPromptPolicy.spokenStylePrompt` only while connected.
@MainActor
@Observable
final class VoiceCallRuntimeRegistry {
    static let shared = VoiceCallRuntimeRegistry()

    private var activeConversationIds: Set<String> = []
    private var anonymousCallCount = 0
    var phoneRunID: (() -> String?)?
    var clockContext: (() -> String)?
    var isCompanionModeActive: (() -> Bool)?
    var companionStatusSummary: (() -> String)?
    var lastCompletedRecapCandidate: VoiceCallRecapCandidate?

    var hasActiveCall: Bool { !activeConversationIds.isEmpty || anonymousCallCount > 0 }

    func activate(conversationId: String?) {
        if let normalized = Self.normalizedId(conversationId) {
            activeConversationIds.insert(normalized)
        } else {
            anonymousCallCount += 1
        }
    }

    func deactivate(conversationId: String?) {
        if let normalized = Self.normalizedId(conversationId) {
            activeConversationIds.remove(normalized)
        } else {
            anonymousCallCount = max(0, anonymousCallCount - 1)
        }
        if !hasActiveCall {
            phoneRunID = nil
            clockContext = nil
            isCompanionModeActive = nil
            companionStatusSummary = nil
        }
    }

    func recordCompletedCall(durationSeconds: Int, conversationId: String?, endedAt: Date = .now) {
        guard durationSeconds > 20 else { return }
        lastCompletedRecapCandidate = VoiceCallRecapCandidate(
            id: "voice-recap:\(Int64(endedAt.timeIntervalSince1970 * 1_000))",
            durationSeconds: durationSeconds,
            conversationId: Self.normalizedId(conversationId),
            endedAt: endedAt
        )
    }

    func clearRecapCandidate(id: String? = nil) {
        if let id {
            if lastCompletedRecapCandidate?.id == id {
                lastCompletedRecapCandidate = nil
            }
        } else {
            lastCompletedRecapCandidate = nil
        }
    }

    func isActive(forConversationId conversationId: String?) -> Bool {
        if let normalized = Self.normalizedId(conversationId) {
            return activeConversationIds.contains(normalized)
        }
        return anonymousCallCount > 0
    }

    func resetForTesting() {
        activeConversationIds.removeAll()
        anonymousCallCount = 0
        phoneRunID = nil
        clockContext = nil
        isCompanionModeActive = nil
        companionStatusSummary = nil
        lastCompletedRecapCandidate = nil
    }

    private static func normalizedId(_ id: String?) -> String? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.lowercased()
    }
}

/// IDs distinguish an outstanding spoken acknowledgement from the reply following delegation.
/// Text itself is collected in arrival order because each fragment may have a different ID.
struct RealtimeAssistantTurnIDs {
    private var reply: Set<String?> = []
    private var acknowledgement: Set<String?> = []

    mutating func beginDelegation() {
        acknowledgement.formUnion(reply)
        reply.removeAll()
    }

    mutating func receive(_ id: String?, delegating: Bool) -> Bool {
        if delegating || (id != nil && acknowledgement.contains(id)) {
            acknowledgement.insert(id)
            return true
        }
        reply.insert(id)
        return false
    }

    mutating func finish(_ id: String?, delegating: Bool) -> Bool {
        if delegating || (!acknowledgement.isEmpty && (acknowledgement.contains(id) || !reply.contains(id))) {
            acknowledgement.removeAll()
            return true
        }
        reply.removeAll()
        return false
    }
}

/// Callbacks from a `VoiceCallTransport` back to `VoiceCallSession`.
@MainActor
struct VoiceCallTransportCallbacks {
    var onAssistantTextDelta: (String) -> Void
    var onAssistantTurnCompleted: () -> Void
    var onAssistantTurnFailed: (String) -> Void
    /// Reports `(statusLine, isToolOrActionActive)` so the session cleanly separates `.thinking` vs `.acting`.
    var onStatusChanged: (String?, Bool) -> Void
    /// Optional realtime full-duplex user transcript delta (e.g. `input_transcript.added`).
    var onUserTranscriptDelta: ((String?, String) -> Void)? = nil
    /// Optional completed user turn transcript (e.g. `turn.done` with `role == "user"`).
    var onUserTurnCompleted: ((String?, String) -> Void)? = nil
    /// Optional completed assistant turn transcript (e.g. `turn.done` with `role == "assistant"`).
    var onAssistantTranscriptCompleted: ((String, Bool) -> Void)? = nil
    /// Optional direct phase signal for full-duplex realtime transports (e.g. `.listening` / `.hearing` / `.speaking` / `.acting`).
    var onRealtimePhaseChanged: ((VoiceCallPhase) -> Void)? = nil
    /// Optional live audio levels `(inputLevel, outputLevel)` in `0...1` for WebRTC calls.
    var onAudioLevelsChanged: ((Float, Float) -> Void)? = nil
    /// Cumulative samples played and samples still queued on the current audio stream.
    var onPlaybackProgress: ((_ played: Int, _ pending: Int) -> Void)? = nil
    /// Optional audio output route update for transports that own `RTCAudioSession`.
    var onAudioRouteChanged: ((VoiceAudioRoute) -> Void)? = nil
    /// Optional unexpected transport disconnection notice.
    var onConnectionClosed: ((String) -> Void)? = nil
    /// Optional delegation lifecycle hooks so realtime sessions can flush user speech
    /// before main-brain execution and distinguish spoken acknowledgements from replies.
    var onDelegationStarted: ((String) -> Void)? = nil
    var onDelegationFinished: ((String, Bool) -> Void)? = nil
    /// Optional unexpected disconnect hook carrying explicit `(reason, isRecoverable)`.
    var onUnexpectedDisconnect: ((String, Bool) -> Void)? = nil
    /// Realtime caption delta with acknowledgement classification for transcript persistence.
    var onAssistantTranscriptDelta: ((String, Bool) -> Void)? = nil
    /// Optional non-fatal host routing notice (e.g. requested Mac/Cloud not paired, gracefully falling back).
    var onHostNotice: ((String) -> Void)? = nil
    var clockTag: (() -> String)? = nil
    var setCompanion: ((VoiceCompanionRequest) -> String)? = nil
    var getCompanionStatus: (() -> String)? = nil
    var sendToChat: (@MainActor (VoiceSendToChatRequest) async -> String)? = nil
    /// The local voice session is already handling this user utterance or a pending decision.
    var shouldSuppressDelegation: (() -> Bool)? = nil
}

/// Minimal extensible transport seam for voice calls.
/// Phase 2 implements `CascadedVoiceCallTransport` (full Amber agent pipeline).
/// Scheme B plugs in `CodexRealtimeVoiceTransport` (ChatGPT subscription Realtime v3 + WebRTC)
/// without altering the existing cascaded pipeline or call shell.
@MainActor
protocol VoiceCallTransport: AnyObject {
    var transportName: String { get }
    /// True when the transport directly owns full-duplex audio I/O (such as WebRTC),
    /// instructing `VoiceCallSession` to skip local `VoiceAudioPipeline`, ASR, and TTS playback.
    var handlesFullDuplexAudio: Bool { get }
    var supportsTimedPrompt: Bool { get }
    var hasActiveDelegation: Bool { get }
    var canCancelActiveDelegation: Bool { get }
    func attach(callbacks: VoiceCallTransportCallbacks)
    func start() async throws
    func submitUserUtterance(_ text: String) async throws
    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel?) async throws
    func sendProactive(_ text: String) async throws
    func steerActiveDelegation(_ instruction: String) -> Bool
    func setInputMuted(_ muted: Bool)
    func setRemoteVolume(_ value: Double)
    func toggleSpeakerRoute()
    /// Silence the current spoken reply without cancelling work delegated by the call.
    func interruptPlayback()
    func interruptReadingPlayback()
    func cancelCurrentTurn()
    func stopForReconnect()
    func stop()
}

extension VoiceCallTransport {
    var handlesFullDuplexAudio: Bool { false }
    var supportsTimedPrompt: Bool { true }
    var hasActiveDelegation: Bool { false }
    var canCancelActiveDelegation: Bool { true }
    func start() async throws {}
    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel?) async throws {}
    func sendProactive(_ text: String) async throws {
        try await injectRealtimeContext(text, channel: .speakable)
    }
    func steerActiveDelegation(_ instruction: String) -> Bool { false }
    func setInputMuted(_ muted: Bool) {}
    func setRemoteVolume(_ value: Double) {}
    func toggleSpeakerRoute() {}
    func interruptPlayback() {}
    func interruptReadingPlayback() { interruptPlayback() }
    func stopForReconnect() { stop() }
}

/// Formatting helper for call duration and lightweight timeline call-end summary.
enum VoiceCallSummaryFormatter {
    static func formatDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    static func timelineSummaryText(durationSeconds: Int) -> String {
        "📞 语音通话 · \(formatDuration(seconds: durationSeconds))"
    }
}

@MainActor
final class VoiceDeviceReplies {
    private var seen = Set<String>()
    private var waiting: [CrossDeviceReply] = []
    private var sendingOn: ObjectIdentifier?

    func accept(_ reply: CrossDeviceReply, activeConversation: String?) -> Bool {
        guard !reply.conversationId.isEmpty, reply.conversationId == activeConversation?.lowercased() else { return false }
        if seen.insert(reply.key).inserted { waiting.append(reply) }
        return true
    }

    /// Called only at a listening boundary. Keep the head until the transport accepts it.
    @discardableResult
    func deliver(to transport: any VoiceCallTransport, realtime: Bool, speak: (String) -> Void) -> Bool {
        guard let reply = waiting.first else { return false }
        if !realtime {
            sendingOn = nil
            waiting.removeFirst()
            speak(reply.spoken)
        } else {
            let channel = ObjectIdentifier(transport)
            guard sendingOn != channel else { return true }
            sendingOn = channel
            Task { @MainActor [weak self, weak transport] in
                guard let self, self.sendingOn == channel else { return }
                defer { if self.sendingOn == channel { self.sendingOn = nil } }
                guard let transport else { return }
                do {
                    try await transport.injectRealtimeContext(reply.prompt, channel: .speakable)
                    guard self.sendingOn == channel, self.waiting.first?.key == reply.key else { return }
                    self.waiting.removeFirst()
                } catch {
                    // The existing call timer retries after reconnect.
                }
            }
        }
        return true
    }
}
