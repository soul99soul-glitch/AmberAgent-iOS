import AVFoundation
import Foundation
import Observation

struct DesktopSpeechVoice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let language: String
}

struct DesktopSpeechRequest: Equatable, Sendable {
    let id: UUID
    let text: String
    let voiceIdentifier: String?
    let rate: Double
}

enum DesktopSpeechCompletion: Sendable { case finished, cancelled }

@MainActor protocol DesktopSpeechBackend {
    func voices() async -> [DesktopSpeechVoice]
    func speak(_ request: DesktopSpeechRequest,
        completion: @escaping @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void) throws
    func stop()
}

@MainActor final class DesktopSystemSpeechBackend: NSObject, DesktopSpeechBackend, AVSpeechSynthesizerDelegate {
    var onProgress: (() -> Void)?
    private let synthesizer = AVSpeechSynthesizer()
    private var active: (utterance: ObjectIdentifier, id: UUID,
        completion: @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func voices() async -> [DesktopSpeechVoice] {
        await Task.detached {
            AVSpeechSynthesisVoice.speechVoices().map {
                DesktopSpeechVoice(id: $0.identifier, name: $0.name, language: $0.language)
            }.sorted { ($0.language, $0.name) < ($1.language, $1.name) }
        }.value
    }

    func speak(_ request: DesktopSpeechRequest,
        completion: @escaping @MainActor @Sendable (UUID, DesktopSpeechCompletion) -> Void) throws {
        let utterance = AVSpeechUtterance(string: request.text)
        if let identifier = request.voiceIdentifier {
            guard let voice = AVSpeechSynthesisVoice(identifier: identifier) else {
                throw DesktopRuntimeError.message("所选系统声音不可用，请重新选择声音。")
            }
            utterance.voice = voice
        }
        utterance.rate = Float(request.rate)
        active = (ObjectIdentifier(utterance), request.id, completion)
        synthesizer.speak(utterance)
    }

    func stop() {
        active = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                      willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.active?.utterance == identifier else { return }
            self.onProgress?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.complete(identifier, outcome: .finished) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.complete(identifier, outcome: .cancelled) }
    }

    private func complete(_ utterance: ObjectIdentifier, outcome: DesktopSpeechCompletion) {
        guard let request = active, request.utterance == utterance else { return }
        active = nil
        request.completion(request.id, outcome)
    }
}

/// Unified macOS TTS player supporting:
/// - System `AVSpeechSynthesizer` (zero-latency offline default & automatic fallback)
/// - Cloud streaming TTS (`OpenAI-compatible`, `MiniMax`, `CosyVoice`) via `StreamingAudioPlayer` (`prefetch = 2`)
/// - Streaming sentence chunking for Phase 2 full-duplex voice calls
@MainActor @Observable final class DesktopSpeechPlayer {
    private(set) static weak var activePlayer: DesktopSpeechPlayer?
    private(set) var currentMessageID: UUID?
    private(set) var availableVoices: [DesktopSpeechVoice] = []
    private(set) var isLoadingVoices = false
    private(set) var error: String?
    private(set) var fallbackNotice: String?
    private(set) var isStreamingActive = false

    /// Dedicated high-frequency audio level meter isolated from coarse `isSpeaking` observers.
    @ObservationIgnored let levelMeter = VoiceAudioLevelMeter()

    var isSpeaking: Bool { requestID != nil || isStreamingActive }
    weak var voiceCall: DesktopVoiceCallSession?
    var isReservedForCall: Bool { voiceCall?.isActive == true || (isStreamingActive && currentMessageID == nil) }

    @ObservationIgnored private let settings: DesktopSettings
    @ObservationIgnored private let backend: any DesktopSpeechBackend
    @ObservationIgnored private let cloudPlayer: StreamingAudioPlayer
    private var requestID: UUID?
    @ObservationIgnored private var streamGeneration = 0
    @ObservationIgnored private var sentenceChunker = StreamingSentenceChunker()
    @ObservationIgnored private var streamingUsesCloud = false
    @ObservationIgnored private var streamingSystemQueue: [String] = []
    @ObservationIgnored private var streamingSystemSpeaking = false
    @ObservationIgnored private var streamingStreamFinished = false
    @ObservationIgnored private var onPlaybackStarted: (() -> Void)?
    @ObservationIgnored private var streamingCompletion: (() -> Void)?
    @ObservationIgnored private var activeStreamingProfile: TtsEngineProfile?

    init(
        settings: DesktopSettings,
        backend: (any DesktopSpeechBackend)? = nil,
        cloudPlayer: StreamingAudioPlayer? = nil
    ) {
        self.settings = settings
        self.backend = backend ?? DesktopSystemSpeechBackend()
        self.cloudPlayer = cloudPlayer ?? StreamingAudioPlayer()
        (self.backend as? DesktopSystemSpeechBackend)?.onProgress = { [weak self] in
            self?.voiceCall?.notePlaybackProgress()
        }
        wireCloudPlayer()
    }

    /// Called only for a newly completed local turn, never from a transcript row.
    func announce(_ replies: [DesktopMessage], route: VoiceAudioRoute) {
        guard settings.automaticSpeech, !isSpeaking, !isReservedForCall,
              !VoiceCallRuntimeRegistry.shared.hasActiveCall, !DesktopAudioPlayerController.busy else { return }
        if let clip = replies.reversed().lazy.compactMap(\.replyVoice).first {
            settings.playNewVoice(clip, route: route)
            return
        }
        guard route.isHeadworn, let reply = replies.last(where: {
            $0.role == .assistant && $0.state == .complete && !$0.isHiddenFromTimeline &&
            !$0.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return }
        speak(text: String(reply.plainDisplayText.prefix(6_000)), messageID: reply.id)
    }

    func loadVoices() async {
        guard !isLoadingVoices else { return }
        isLoadingVoices = true
        defer { isLoadingVoices = false }
        let voices = await backend.voices()
        guard !Task.isCancelled else { return }
        if availableVoices != voices { availableVoices = voices }
    }

    /// Reads a single chat message or preview text using the currently active TTS profile.
    /// System profile routes directly through `DesktopSpeechBackend` (`AVSpeechSynthesizer`);
    /// Cloud profiles use sentence-chunked `StreamingAudioPlayer` (`prefetch = 2`) with seamless
    /// automatic fallback to system speech on network/API errors.
    @discardableResult
    func speak(text: String, messageID: UUID) -> Bool {
        guard !isReservedForCall else { return false }
        let normalized = SpeechTextNormalizer.normalizeForSpeech(text)
        let value = normalized.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : normalized
        guard !value.isEmpty else {
            error = "这条消息没有可朗读的文字。"
            return false
        }

        DesktopAudioPlayerController.pauseActive()
        Self.activePlayer = self
        let profile = settings.activeTtsProfile()
        if profile.provider == .system {
            return speakSystemOnly(text: value, messageID: messageID, speedMultiplier: nil)
        }

        let apiKey = settings.resolvedTtsApiKey(for: profile)
        let baseUrl = settings.resolvedTtsBaseUrl(for: profile)
        guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let notice = "\(profile.name) 未配置 API Key，已自动切回系统语音。"
            let started = speakSystemOnly(text: value, messageID: messageID, speedMultiplier: profile.clampedSpeed)
            if started { fallbackNotice = notice }
            return started
        }

        stop()
        let id = UUID()
        requestID = id
        currentMessageID = messageID
        error = nil
        fallbackNotice = nil
        beginStreamingSession(
            profile: profile,
            apiKey: apiKey,
            baseUrl: baseUrl,
            ownerMessageID: messageID
        ) { [weak self] in
            guard let self, self.requestID == id else { return }
            self.requestID = nil
            self.currentMessageID = nil
        }
        feedStreamingDelta(value)
        finishStreamingSession()
        return true
    }

    /// Starts a live streaming TTS session for Phase 2 voice calls (consumes LLM deltas as they arrive).
    func beginStreamingSession(
        onPlaybackStarted: (() -> Void)? = nil,
        profile: TtsEngineProfile,
        apiKey: String?,
        baseUrl: String,
        ownerMessageID: UUID? = nil,
        onDidFinishAll: (() -> Void)? = nil
    ) {
        DesktopAudioPlayerController.pauseActive()
        Self.activePlayer = self
        stopStreamingOnly(fadeOutMs: 0)
        if ownerMessageID == nil {
            requestID = nil
            currentMessageID = nil
            backend.stop()
        }

        streamGeneration &+= 1
        sentenceChunker.reset()
        streamingSystemQueue.removeAll()
        streamingSystemSpeaking = false
        streamingStreamFinished = false
        self.onPlaybackStarted = onPlaybackStarted
        streamingCompletion = onDidFinishAll
        activeStreamingProfile = profile
        error = nil
        fallbackNotice = nil

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if profile.provider != .system, !trimmedKey.isEmpty {
            streamingUsesCloud = true
            isStreamingActive = true
            cloudPlayer.startSession(config: StreamingAudioPlayer.SynthesisConfig(
                profile: profile,
                apiKey: trimmedKey,
                baseUrl: baseUrl
            ))
        } else {
            if profile.provider != .system {
                fallbackNotice = "\(profile.name) 未配置 API Key，已自动降级为系统语音。"
            }
            streamingUsesCloud = false
            isStreamingActive = true
        }
    }

    func feedStreamingDelta(_ delta: String) {
        guard isStreamingActive, !delta.isEmpty else { return }
        let readySentences = sentenceChunker.append(delta)
        for sentence in readySentences {
            enqueueStreamingSentence(sentence)
        }
    }

    func finishStreamingSession() {
        guard isStreamingActive else { return }
        let tailSentences = sentenceChunker.finish()
        for sentence in tailSentences {
            enqueueStreamingSentence(sentence)
        }
        streamingStreamFinished = true
        if streamingUsesCloud {
            cloudPlayer.markStreamFinished()
        } else {
            checkSystemStreamingCompletion()
        }
    }

    func interrupt(fadeOutMs: Int = 50) {
        requestID = nil
        currentMessageID = nil
        stopStreamingOnly(fadeOutMs: fadeOutMs)
        backend.stop()
    }

    func stop(messageID: UUID) {
        guard currentMessageID == messageID else { return }
        stop()
    }

    func stop() {
        interrupt(fadeOutMs: 0)
    }

    // MARK: - Internal Helpers

    private func reportPlaybackStarted() {
        voiceCall?.notePlaybackProgress(started: true)
        let callback = onPlaybackStarted
        onPlaybackStarted = nil
        callback?()
    }

    private func wireCloudPlayer() {
        cloudPlayer.onChunkStarted = { [weak self] in self?.reportPlaybackStarted() }
        cloudPlayer.onOutputLevelChanged = { [weak self] level in
            self?.levelMeter.outputLevel = level
            if level > 0 { self?.voiceCall?.notePlaybackProgress() }
        }
        cloudPlayer.onFallbackToSystem = { [weak self] sentence, reason, done in
            guard let self else {
                done()
                return
            }
            self.fallbackNotice = "云端语音暂不可用（\(reason)），已自动降级为系统语音。"
            let fallbackId = UUID()
            let voice = self.settings.speechVoiceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let rate = self.effectiveSystemRate(multiplier: self.activeStreamingProfile?.clampedSpeed)
            do {
                try self.backend.speak(
                    DesktopSpeechRequest(
                        id: fallbackId,
                        text: sentence,
                        voiceIdentifier: voice.isEmpty ? nil : voice,
                        rate: rate
                    )
                ) { _, _ in
                    done()
                }
                self.reportPlaybackStarted()
            } catch {
                done()
            }
        }
        cloudPlayer.onDidFinishAll = { [weak self] in
            guard let self else { return }
            self.isStreamingActive = false
            self.streamingUsesCloud = false
            self.levelMeter.outputLevel = 0
            let cb = self.streamingCompletion
            self.onPlaybackStarted = nil
            self.streamingCompletion = nil
            cb?()
        }
    }

    @discardableResult
    private func speakSystemOnly(text: String, messageID: UUID, speedMultiplier: Double?) -> Bool {
        stop()
        let id = UUID()
        requestID = id
        currentMessageID = messageID
        error = nil
        fallbackNotice = nil
        let voice = settings.speechVoiceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let rate = speedMultiplier.map { effectiveSystemRate(multiplier: $0) } ?? settings.speechRate
        do {
            try backend.speak(DesktopSpeechRequest(
                id: id,
                text: text,
                voiceIdentifier: voice.isEmpty ? nil : voice,
                rate: rate
            )) { [weak self] completedID, _ in
                guard let self, self.requestID == completedID else { return }
                self.requestID = nil
                self.currentMessageID = nil
            }
            return true
        } catch {
            if requestID == id {
                requestID = nil
                currentMessageID = nil
            }
            self.error = "无法开始朗读，请检查所选系统声音后重试。"
            return false
        }
    }

    private func enqueueStreamingSentence(_ sentence: String) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if streamingUsesCloud {
            cloudPlayer.enqueue(sentence: trimmed)
        } else {
            streamingSystemQueue.append(trimmed)
            pumpSystemStreamingQueue()
        }
    }

    private func pumpSystemStreamingQueue() {
        guard isStreamingActive, !streamingUsesCloud, !streamingSystemSpeaking else { return }
        guard !streamingSystemQueue.isEmpty else {
            checkSystemStreamingCompletion()
            return
        }
        let sentence = streamingSystemQueue.removeFirst()
        let gen = streamGeneration
        let id = UUID()
        streamingSystemSpeaking = true
        let voice = settings.speechVoiceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let rate = activeStreamingProfile?.provider == .system
            ? settings.speechRate
            : effectiveSystemRate(multiplier: activeStreamingProfile?.clampedSpeed)
        do {
            try backend.speak(
                DesktopSpeechRequest(
                    id: id,
                    text: sentence,
                    voiceIdentifier: voice.isEmpty ? nil : voice,
                    rate: rate
                )
            ) { [weak self] _, _ in
                guard let self, self.streamGeneration == gen else { return }
                self.streamingSystemSpeaking = false
                self.pumpSystemStreamingQueue()
            }
            reportPlaybackStarted()
        } catch {
            streamingSystemSpeaking = false
            self.error = "系统语音朗读失败，请检查声音设置。"
            pumpSystemStreamingQueue()
        }
    }

    private func checkSystemStreamingCompletion() {
        guard isStreamingActive, !streamingUsesCloud, streamingStreamFinished,
              !streamingSystemSpeaking, streamingSystemQueue.isEmpty else { return }
        isStreamingActive = false
        levelMeter.outputLevel = 0
        let cb = streamingCompletion
        onPlaybackStarted = nil
        streamingCompletion = nil
        cb?()
    }

    private func stopStreamingOnly(fadeOutMs: Int) {
        streamGeneration &+= 1
        sentenceChunker.reset()
        streamingSystemQueue.removeAll()
        streamingSystemSpeaking = false
        streamingStreamFinished = false
        streamingUsesCloud = false
        isStreamingActive = false
        onPlaybackStarted = nil
        streamingCompletion = nil
        activeStreamingProfile = nil
        cloudPlayer.stop(fadeOutMs: fadeOutMs)
        levelMeter.outputLevel = 0
    }

    private func effectiveSystemRate(multiplier: Double?) -> Double {
        guard let multiplier else { return settings.speechRate }
        // Map 0.5x...2.0x multiplier onto macOS AVSpeechUtterance rate around 0.50 default.
        let scaled = Double(AVSpeechUtteranceDefaultSpeechRate) * (0.5 + 0.5 * min(max(multiplier, 0.5), 2.0))
        return min(0.65, max(0.25, scaled))
    }

    static func resolvedAppLanguageCode() -> String {
        let preferred = Locale.preferredLanguages.first ?? Locale.current.identifier
        if preferred.lowercased().hasPrefix("zh") {
            return "zh-CN"
        }
        return preferred
    }
}
