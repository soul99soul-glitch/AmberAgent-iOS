import AVFoundation
import Observation
import os

/// Unified iOS TTS player powering chat message read-aloud, settings previews,
/// and low-latency streaming playback for full-duplex voice calls.
///
/// Supports:
/// - System `AVSpeechSynthesizer` (offline, zero-cost fallback)
/// - Cloud streaming TTS (`OpenAI compatible`, `MiniMax Speech`, `CosyVoice`)
///   with `StreamingSentenceChunker` fast-start chunking and `prefetch = 2` ordered queueing.
@MainActor
@Observable
final class IOSTTSPlayer: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = IOSTTSPlayer()

    /// Separate observable meter for ~20Hz audio RMS so chat rows observing coarse
    /// `isSpeaking` / `speakingMessageId` are never invalidated while playing.
    @ObservationIgnored let levelMeter = VoiceAudioLevelMeter()

    @ObservationIgnored private var _synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private let cloudPlayer: StreamingAudioPlayer
    @ObservationIgnored private var currentUtterance: AVSpeechUtterance?
    @ObservationIgnored private var pendingSystemUtterances: [(text: String, language: String, rate: Float, completion: (@MainActor () -> Void)?)] = []
    @ObservationIgnored private var activeSystemUtteranceCompletion: (@MainActor () -> Void)?
    @ObservationIgnored private var currentAudioKeepAliveOwner: String?
    @ObservationIgnored private var streamChunker = StreamingSentenceChunker()
    @ObservationIgnored private var activeStreamingConfig: ActiveStreamingContext?
    @ObservationIgnored private var onSentenceStarted: (@MainActor (Int, String) -> Void)?
    @ObservationIgnored private var systemSequence = 0
    @ObservationIgnored private var onPlaybackStarted: (@MainActor () -> Void)?
    @ObservationIgnored private var onFinishedAllCallback: (@MainActor () -> Void)?
    @ObservationIgnored private weak var attachedSettingsStore: IOSSharedSettingsStore?
    @ObservationIgnored private var isSystemStreamFinished = true
    @ObservationIgnored private var playbackActivation: OSAllocatedUnfairLock<Bool>?

    private(set) var isPaused = false
    @ObservationIgnored private var readingRate: Double?
    var isSpeaking = false
    var speakingMessageId: String?
    var lastError: String?
    var fallbackNotice: String?

    private struct ActiveStreamingContext {
        let profile: TtsEngineProfile
        let apiKey: String?
        let baseUrl: String
        let language: String
        let usesCloud: Bool
        let manageAudioKeepAlive: Bool
    }

    override init() {
        self.cloudPlayer = StreamingAudioPlayer()
        super.init()
        configureDelegates()
    }

    init(
        cloudSynthesizer: any CloudTTSSynthesizing,
        playbackBackend: any StreamingAudioPlaybackBackend = AVAudioStreamingPlaybackBackend(),
        maxPrefetch: Int = 2
    ) {
        self.cloudPlayer = StreamingAudioPlayer(
            synthesizer: cloudSynthesizer,
            backend: playbackBackend,
            maxPrefetch: maxPrefetch
        )
        super.init()
        configureDelegates()
    }

    func attachSettingsStore(_ store: IOSSharedSettingsStore) {
        attachedSettingsStore = store
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let existing = _synthesizer {
            return existing
        }
        let created = AVSpeechSynthesizer()
        created.delegate = self
        _synthesizer = created
        return created
    }

    private func configureDelegates() {
        cloudPlayer.onSentenceStarted = { [weak self] sequence, text in
            self?.reportSentenceStarted(sequence, text)
        }
        cloudPlayer.onChunkStarted = { [weak self] in self?.reportPlaybackStarted() }
        cloudPlayer.onOutputLevelChanged = { [weak self] level in
            self?.levelMeter.outputLevel = level
        }
        cloudPlayer.onFallbackToSystem = { [weak self] sentence, reason, completion in
            guard let self else {
                completion()
                return
            }
            self.lastError = reason
            self.fallbackNotice = "云端语音暂时不可用，已切换系统语音朗读（\(reason)）"
            let lang = self.activeStreamingConfig?.language ?? Self.resolvedAppLanguageCode()
            let speed = self.activeStreamingConfig?.profile.clampedSpeed ?? 1.0
            self.enqueueSystemUtterance(
                text: sentence,
                language: lang,
                rate: Self.avSpeechRate(forMultiplier: speed),
                completion: completion
            )
        }
        cloudPlayer.onDidFinishAll = { [weak self] in
            self?.handlePlaybackSessionCompleted()
        }
    }

    /// The BCP-47 voice language tag for the app's selected language.
    nonisolated static func resolvedAppLanguageCode(
        selectedLanguage: IOSAppLanguage = IOSAppLanguagePreference.selected(),
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        let resolvedLanguage = selectedLanguage.resolvedLanguage(preferredLanguages: preferredLanguages)
        switch resolvedLanguage {
        case .system:
            preconditionFailure("resolvedLanguage never returns .system")
        case .english:
            return "en-US"
        case .simplifiedChinese:
            return "zh-CN"
        case .traditionalChinese:
            return "zh-TW"
        case .japanese:
            return "ja-JP"
        case .korean:
            return "ko-KR"
        case .russian:
            return "ru-RU"
        }
    }

    nonisolated static func avSpeechRate(forMultiplier multiplier: Double) -> Float {
        let clamped = min(max(multiplier, 0.5), 2.0)
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(clamped)
        return min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// Legacy/direct system speech API (backwards compatible with existing callers and tests).
    func speak(
        text: String,
        language: String? = nil,
        rate: Float = AVSpeechUtteranceDefaultSpeechRate
    ) {
        let cleaned = SpeechTextNormalizer.normalizeForSpeech(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        stop()
        guard AppAudioFocus.shared.claim(self, pause: { [weak self] in self?.stop() }) else { return }
        acquireAudioKeepAliveIfNeeded(manage: true)
        isSpeaking = true
        lastError = nil
        fallbackNotice = nil
        isSystemStreamFinished = true
        let speechLanguage = language ?? Self.resolvedAppLanguageCode()
        enqueueSystemUtterance(text: cleaned, language: speechLanguage, rate: rate, completion: nil)
    }

    /// Speaks a full text using the specified `TtsEngineProfile` (cloud streaming or system TTS),
    /// stripping `<amber-split/>`, Markdown syntax, code blocks, and tables automatically.
    func speak(
        text: String,
        profile: TtsEngineProfile,
        apiKey: String?,
        baseUrl: String,
        language: String? = nil,
        messageId: String? = nil,
        manageAudioKeepAlive: Bool = true,
        onFinishedAll: (@MainActor () -> Void)? = nil
    ) {
        let normalized = SpeechTextNormalizer.normalizeForSpeech(text)
        guard !normalized.isEmpty else {
            onFinishedAll?()
            return
        }
        beginStreamingSession(
            profile: profile,
            apiKey: apiKey,
            baseUrl: baseUrl,
            language: language,
            messageId: messageId,
            manageAudioKeepAlive: manageAudioKeepAlive,
            onFinishedAll: onFinishedAll
        )
        feedStreamingDelta(text)
        finishStreamingSession()
    }

    /// Toggles read-aloud for a chat message using the active TTS profile in `IOSSharedSettingsStore`.
    func toggleSpeakMessage(
        messageId: String,
        text: String,
        sharedSettings: IOSSharedSettingsStore? = nil
    ) {
        guard !VoiceCallRuntimeRegistry.shared.hasActiveCall else { return }
        if isSpeaking && speakingMessageId == messageId {
            stop()
            return
        }
        let store = sharedSettings ?? attachedSettingsStore ?? IOSSharedSettingsStore()
        let profile = store.activeTtsProfile()
        let apiKey = store.resolvedTtsApiKey(for: profile)
        let baseUrl = store.resolvedTtsBaseUrl(for: profile)
        speak(
            text: text,
            profile: profile,
            apiKey: apiKey,
            baseUrl: baseUrl,
            messageId: messageId,
            manageAudioKeepAlive: true
        )
    }

    /// Starts an incremental streaming TTS session (used by both one-shot cloud read-aloud
    /// and live full-duplex voice calls).
    func beginStreamingSession(
        onPlaybackStarted: (@MainActor () -> Void)? = nil,
        onSentenceStarted: (@MainActor (Int, String) -> Void)? = nil,
        readingRate: Double? = nil,
        profile: TtsEngineProfile,
        apiKey: String?,
        baseUrl: String,
        language: String? = nil,
        messageId: String? = nil,
        manageAudioKeepAlive: Bool = true,
        onFinishedAll: (@MainActor () -> Void)? = nil
    ) {
        if activeStreamingConfig != nil || currentUtterance != nil {
            stop()
        }
        if manageAudioKeepAlive && !AppAudioFocus.shared.claim(self, pause: { [weak self] in self?.stop() }) {
            onFinishedAll?()
            return
        }
        // Reading applies speed at playback only, including audio synthesized ahead of time.
        var profile = profile
        if readingRate != nil { profile.speed = 1 }
        self.readingRate = readingRate
        streamChunker.reset()
        self.onPlaybackStarted = onPlaybackStarted
        self.onSentenceStarted = onSentenceStarted
        systemSequence = 0
        onFinishedAllCallback = onFinishedAll
        speakingMessageId = messageId
        lastError = nil
        fallbackNotice = nil

        let resolvedLang = language ?? Self.resolvedAppLanguageCode()
        let wantsCloud = profile.provider != .system
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canUseCloud = wantsCloud && !trimmedKey.isEmpty

        if wantsCloud && !canUseCloud {
            fallbackNotice = "\(profile.name) 尚未配置 API Key，已自动使用系统语音朗读"
        }

        activeStreamingConfig = ActiveStreamingContext(
            profile: profile,
            apiKey: canUseCloud ? trimmedKey : nil,
            baseUrl: baseUrl,
            language: resolvedLang,
            usesCloud: canUseCloud,
            manageAudioKeepAlive: manageAudioKeepAlive
        )
        isSystemStreamFinished = false

        acquireAudioKeepAliveIfNeeded(manage: manageAudioKeepAlive)
        if canUseCloud {
            cloudPlayer.startSession(
                config: .init(profile: profile, apiKey: trimmedKey, baseUrl: baseUrl),
                playbackRate: Float(readingRate ?? 1)
            )
        }
        if manageAudioKeepAlive { preparePlaybackAudioSessionIfNeeded() }
    }

    /// Feeds incremental text deltas from a streaming LLM response into `StreamingSentenceChunker`.
    func feedStreamingDelta(_ delta: String) {
        guard let ctx = activeStreamingConfig, !delta.isEmpty else { return }
        let readySentences = streamChunker.append(delta)
        for sentence in readySentences {
            enqueueSentence(sentence, context: ctx)
        }
    }

    /// Flushes any trailing buffered text and notifies `onFinishedAll` once playback drains.
    func finishStreamingSession() {
        guard let ctx = activeStreamingConfig else { return }
        let remainder = streamChunker.finish()
        for sentence in remainder {
            enqueueSentence(sentence, context: ctx)
        }
        isSystemStreamFinished = true
        if ctx.usesCloud {
            cloudPlayer.markStreamFinished()
        } else if currentUtterance == nil && pendingSystemUtterances.isEmpty {
            handlePlaybackSessionCompleted()
        }
    }

    func updateReadingRate(_ rate: Double) {
        guard readingRate != nil else { return }
        readingRate = rate
        cloudPlayer.playbackRate = Float(rate)
    }

    func pauseReading() {
        guard readingRate != nil, !isPaused else { return }
        isPaused = true
        cloudPlayer.pause()
        if currentUtterance != nil { _synthesizer?.pauseSpeaking(at: .immediate) }
        levelMeter.outputLevel = 0
    }

    func resumeReading() -> Bool {
        guard isPaused else { return false }
        if currentUtterance != nil, let synth = _synthesizer, synth.isPaused {
            guard synth.continueSpeaking() else { return false }
            levelMeter.outputLevel = 0.42
        }
        isPaused = false
        if playbackActivation != nil { return true }
        guard cloudPlayer.resume() else {
            isPaused = true
            return false
        }
        if activeStreamingConfig?.usesCloud == false { startNextSystemUtterance() }
        return true
    }

    /// Interrupts playback smoothly (50ms fade-out for cloud audio, immediate stop for system TTS).
    func interrupt(fadeOutMs: Int = 50) {
        cancelPlaybackActivation()
        activeStreamingConfig = nil
        isPaused = false
        readingRate = nil
        streamChunker.reset()
        onPlaybackStarted = nil
        onSentenceStarted = nil
        onFinishedAllCallback = nil
        isSystemStreamFinished = true
        pendingSystemUtterances.removeAll()
        activeSystemUtteranceCompletion = nil
        cloudPlayer.interrupt(fadeOutMs: fadeOutMs)
        _synthesizer?.stopSpeaking(at: .immediate)
        currentUtterance = nil
        levelMeter.outputLevel = 0
        releaseAudioKeepAlive()
        isSpeaking = false
        speakingMessageId = nil
    }

    /// Stop any current speech immediately.
    func stop() {
        interrupt(fadeOutMs: 0)
    }

    // MARK: - Private Playback Routing

    private func enqueueSentence(_ sentence: String, context: ActiveStreamingContext) {
        // The chunker batches short sentences. Only synchronized calls need separate playback boundaries.
        if onSentenceStarted != nil {
            for line in VoiceLyrics.sentences(in: sentence) {
                enqueueUtterance(line, context: context)
            }
        } else {
            enqueueUtterance(sentence, context: context)
        }
    }

    private func enqueueUtterance(_ sentence: String, context: ActiveStreamingContext) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSpeaking = true
        if context.usesCloud {
            cloudPlayer.enqueue(sentence: trimmed)
        } else {
            enqueueSystemUtterance(
                text: trimmed,
                language: context.language,
                rate: Self.avSpeechRate(forMultiplier: context.profile.clampedSpeed),
                completion: nil
            )
        }
    }

    private func enqueueSystemUtterance(
        text: String,
        language: String,
        rate: Float,
        completion: (@MainActor () -> Void)?
    ) {
        pendingSystemUtterances.append((text, language, rate, completion))
        if currentUtterance == nil {
            startNextSystemUtterance()
        }
    }

    private func startNextSystemUtterance() {
        guard playbackActivation == nil, !isPaused, currentUtterance == nil else { return }
        guard !pendingSystemUtterances.isEmpty else {
            if activeStreamingConfig?.usesCloud != true && isSystemStreamFinished {
                handlePlaybackSessionCompleted()
            }
            return
        }
        let next = pendingSystemUtterances.removeFirst()
        let utterance = AVSpeechUtterance(string: next.text)
        if let voice = AVSpeechSynthesisVoice(language: next.language) {
            utterance.voice = voice
        }
        utterance.rate = readingRate.map { Self.avSpeechRate(forMultiplier: $0) } ?? next.rate
        currentUtterance = utterance
        activeSystemUtteranceCompletion = next.completion
        isSpeaking = true
        levelMeter.outputLevel = 0.42
        ensureSynthesizer().speak(utterance)
    }

    private func handlePlaybackSessionCompleted() {
        guard !isPaused, activeStreamingConfig?.usesCloud == false || !cloudPlayer.isPlayingOrPending else { return }
        guard currentUtterance == nil && pendingSystemUtterances.isEmpty else { return }
        let callback = onFinishedAllCallback
        onPlaybackStarted = nil
        onSentenceStarted = nil
        onFinishedAllCallback = nil
        activeStreamingConfig = nil
        isPaused = false
        readingRate = nil
        cancelPlaybackActivation()
        levelMeter.outputLevel = 0
        releaseAudioKeepAlive()
        isSpeaking = false
        speakingMessageId = nil
        callback?()
    }

    private func preparePlaybackAudioSessionIfNeeded() {
        // Synthesis can prefetch during activation, but neither output may start yet.
        cloudPlayer.pause()
        playbackActivation = AppAudioFocus.shared.activate(video: false, spoken: true) { [weak self] ready in
            guard let self else { return }
            self.playbackActivation = nil
            guard ready, !AppAudioFocus.shared.busy else {
                let finish = self.onFinishedAllCallback
                self.stop()
                self.lastError = "音频暂时不可用"
                finish?()
                return
            }
            guard !self.isPaused else { return }
            if self.activeStreamingConfig?.usesCloud == true { self.cloudPlayer.resume() }
            else { self.startNextSystemUtterance() }
        }
    }

    private func cancelPlaybackActivation() {
        playbackActivation?.withLock { $0 = false }
        playbackActivation = nil
    }

    private func acquireAudioKeepAliveIfNeeded(manage: Bool) {
        guard manage, currentAudioKeepAliveOwner == nil else { return }
        let owner = "tts-\(UUID().uuidString)"
        currentAudioKeepAliveOwner = owner
        let readout = RingReadout.shared.owns(self)
        BackgroundAudioKeepAlive.shared.suspend(for: owner, keepingSession: readout && RingReadout.shared.isBackground())
        if readout { onPlaybackStarted = { RingReadout.shared.playbackStarted() } }
    }

    private func releaseAudioKeepAlive() {
        AppAudioFocus.shared.deactivate(self, resuming: currentAudioKeepAliveOwner)
        currentAudioKeepAliveOwner = nil
    }

    deinit {
        guard let owner = currentAudioKeepAliveOwner else { return }
        Task { @MainActor in
            BackgroundAudioKeepAlive.shared.resume(for: owner)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let currentUtterance = self.currentUtterance,
                  ObjectIdentifier(currentUtterance) == utteranceID else { return }
            self.currentUtterance = nil
            self.levelMeter.outputLevel = 0
            let completion = self.activeSystemUtteranceCompletion
            self.activeSystemUtteranceCompletion = nil
            completion?()
            if !self.pendingSystemUtterances.isEmpty {
                self.startNextSystemUtterance()
            } else if self.activeStreamingConfig?.usesCloud != true && self.isSystemStreamFinished {
                self.handlePlaybackSessionCompleted()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let currentUtterance = self.currentUtterance,
                  ObjectIdentifier(currentUtterance) == utteranceID else { return }
            let finished = self.onFinishedAllCallback
            self.interrupt(fadeOutMs: 0)
            finished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let current = self.currentUtterance, ObjectIdentifier(current) == id else { return }
            if self.isPaused {
                self._synthesizer?.pauseSpeaking(at: .immediate)
                return
            }
            if self.activeStreamingConfig?.usesCloud == true {
                self.cloudPlayer.systemFallbackDidStart()
            } else {
                self.reportSentenceStarted(self.systemSequence, current.speechString)
                self.systemSequence += 1
            }
            self.reportPlaybackStarted()
        }
    }

    private func reportSentenceStarted(_ sequence: Int, _ text: String) {
        if currentAudioKeepAliveOwner != nil, RingReadout.shared.owns(self) {
            RingReadout.shared.renewPlaybackTimeout(allowing: text.count)
        }
        onSentenceStarted?(sequence, text)
    }

    private func reportPlaybackStarted() {
        let callback = onPlaybackStarted
        onPlaybackStarted = nil
        callback?()
    }
}
