import AVFoundation
import Foundation
import Observation

/// Dedicated high-frequency audio level meter kept separate from `IOSTTSPlayer`
/// so chat rows observing coarse speaking state never re-render at 20Hz.
@MainActor
@Observable
final class VoiceAudioLevelMeter {
    var outputLevel: Float = 0
    var inputLevel: Float = 0
}

/// Abstract audio chunk playback backend so unit tests can verify ordering, prefetch,
/// fade-out interruption, and cloud-to-system fallback deterministically without simulator audio hardware.
@MainActor
protocol StreamingAudioPlaybackBackend: AnyObject {
    var onFinishedChunk: (() -> Void)? { get set }
    var onOutputLevelChanged: ((Float) -> Void)? { get set }
    var playbackRate: Float { get set }
    func pause()
    func resume() -> Bool
    func play(audioData: Data) throws
    func interrupt(fadeOutMs: Int)
    func stopImmediately()
}

/// Native `AVAudioPlayer` playback backend with real-time RMS metering and glitch-free fade-out.
/// Routes automatically through the active `AVAudioSession` (including `.voiceChat` hardware AEC).
@MainActor
final class AVAudioStreamingPlaybackBackend: NSObject, StreamingAudioPlaybackBackend, AVAudioPlayerDelegate {
    var onFinishedChunk: (() -> Void)?
    var onOutputLevelChanged: ((Float) -> Void)?

    var playbackRate: Float = 1 {
        didSet { activePlayer?.rate = playbackRate }
    }

    func pause() {
        activePlayer?.pause()
        stopMeterTimer()
        onOutputLevelChanged?(0)
    }

    func resume() -> Bool {
        guard activePlayer?.play() == true else { return false }
        startMeterTimer()
        return true
    }

    private var activePlayer: AVAudioPlayer?
    private var meterTimer: Timer?
    private var fadeStopTask: Task<Void, Never>?

    func play(audioData: Data) throws {
        fadeStopTask?.cancel()
        fadeStopTask = nil
        stopMeterTimer()
        activePlayer?.delegate = nil
        activePlayer?.stop()

        let player = try AVAudioPlayer(data: audioData)
        player.delegate = self
        player.isMeteringEnabled = true
        player.volume = 1.0
        player.enableRate = true
        player.rate = playbackRate
        player.prepareToPlay()
        guard player.play() else {
            throw CloudTTSError.invalidResponse("无法启动音频播放")
        }
        activePlayer = player
        startMeterTimer()
    }

    func interrupt(fadeOutMs: Int) {
        fadeStopTask?.cancel()
        fadeStopTask = nil
        stopMeterTimer()
        onOutputLevelChanged?(0)

        guard let player = activePlayer, player.isPlaying else {
            activePlayer?.delegate = nil
            activePlayer?.stop()
            activePlayer = nil
            return
        }
        player.delegate = nil
        let clampedMs = max(0, min(fadeOutMs, 250))
        if clampedMs == 0 {
            player.stop()
            activePlayer = nil
            return
        }
        player.setVolume(0, fadeDuration: Double(clampedMs) / 1000.0)
        fadeStopTask = Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(for: .milliseconds(clampedMs + 10))
            player?.stop()
            if self?.activePlayer === player {
                self?.activePlayer = nil
            }
        }
    }

    func stopImmediately() {
        interrupt(fadeOutMs: 0)
    }

    private func startMeterTimer() {
        stopMeterTimer()
        guard onOutputLevelChanged != nil else { return }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let player = self.activePlayer, player.isPlaying, let callback = self.onOutputLevelChanged else {
                    self.stopMeterTimer()
                    return
                }
                player.updateMeters()
                let db = player.averagePower(forChannel: 0)
                // Map [-55 dB ... -6 dB] -> [0.0 ... 1.0]
                let normalized = max(0, min(1, (db + 55.0) / 49.0))
                callback(normalized)
            }
        }
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self,
                  let current = self.activePlayer,
                  ObjectIdentifier(current) == finishedID, current.delegate === self else { return }
            self.stopMeterTimer()
            self.activePlayer = nil
            self.onOutputLevelChanged?(0)
            self.onFinishedChunk?()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let failedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self,
                  let current = self.activePlayer,
                  ObjectIdentifier(current) == failedID, current.delegate === self else { return }
            self.stopMeterTimer()
            self.activePlayer = nil
            self.onOutputLevelChanged?(0)
            self.onFinishedChunk?()
        }
    }
}

/// Ordered sentence synthesis & playback queue with `prefetch = 2` concurrency,
/// smooth `interrupt(fadeOutMs:)` cancellation, and automatic fallback callback on cloud errors.
@MainActor
final class StreamingAudioPlayer {
    struct SynthesisConfig: Sendable {
        let profile: TtsEngineProfile
        let apiKey: String?
        let baseUrl: String
    }

    private enum SlotOutcome {
        case audio(Data)
        case fallbackText(String, reason: String)
    }

    private struct QueuedSentence {
        let sequence: Int
        let text: String
        var outcome: SlotOutcome?
        var task: Task<Void, Never>?
    }

    let maxPrefetch: Int
    private let synthesizer: any CloudTTSSynthesizing
    private let backend: any StreamingAudioPlaybackBackend
    private var config: SynthesisConfig?
    private var queue: [QueuedSentence] = []
    private var nextSequence = 0
    private var sessionGeneration = 0
    private var isPaused = false
    private var isPlayingCurrent = false
    private var fallback: (sequence: Int, text: String)?
    private var streamFinished = false
    private var isActiveSession = false

    var onOutputLevelChanged: ((Float) -> Void)?
    var onFallbackToSystem: ((_ sentence: String, _ reason: String, _ completion: @escaping @MainActor () -> Void) -> Void)?
    var onSentenceStarted: ((_ sequence: Int, _ text: String) -> Void)?
    var onChunkStarted: (() -> Void)?
    var onDidFinishAll: (() -> Void)?

    var isPlayingOrPending: Bool {
        isActiveSession && (isPlayingCurrent || fallback != nil || !queue.isEmpty || !streamFinished)
    }

    init(
        synthesizer: any CloudTTSSynthesizing = CloudTTSClient(),
        backend: any StreamingAudioPlaybackBackend = AVAudioStreamingPlaybackBackend(),
        maxPrefetch: Int = 2
    ) {
        self.synthesizer = synthesizer
        self.backend = backend
        self.maxPrefetch = max(1, maxPrefetch)
        self.backend.onFinishedChunk = { [weak self] in
            self?.handleBackendChunkFinished()
        }
        self.backend.onOutputLevelChanged = { [weak self] level in
            self?.onOutputLevelChanged?(level)
        }
    }

    var playbackRate: Float {
        get { backend.playbackRate }
        set { backend.playbackRate = newValue }
    }

    func pause() {
        guard isActiveSession, !isPaused else { return }
        isPaused = true
        if isPlayingCurrent { backend.pause() }
        onOutputLevelChanged?(0)
    }

    @discardableResult
    func resume() -> Bool {
        guard isPaused else { return true }
        if isPlayingCurrent && !backend.resume() { return false }
        isPaused = false
        playNextIfReady()
        return true
    }

    func startSession(config: SynthesisConfig, playbackRate: Float = 1) {
        if isActiveSession {
            stop(fadeOutMs: 0)
        }
        sessionGeneration &+= 1
        nextSequence = 0
        self.playbackRate = playbackRate
        self.config = config
        self.streamFinished = false
        self.isActiveSession = true
    }

    func enqueue(sentence: String) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isActiveSession, !trimmed.isEmpty else { return }
        let seq = nextSequence
        nextSequence &+= 1
        queue.append(QueuedSentence(sequence: seq, text: trimmed, outcome: nil, task: nil))
        pumpPrefetch()
        playNextIfReady()
    }

    func markStreamFinished() {
        guard isActiveSession else { return }
        streamFinished = true
        checkSessionCompletion()
    }

    func interrupt(fadeOutMs: Int = 50) {
        stop(fadeOutMs: fadeOutMs)
    }

    func stop(fadeOutMs: Int = 0) {
        sessionGeneration &+= 1
        for item in queue {
            item.task?.cancel()
        }
        queue.removeAll()
        nextSequence = 0
        isPaused = false
        isPlayingCurrent = false
        fallback = nil
        streamFinished = false
        isActiveSession = false
        config = nil
        backend.interrupt(fadeOutMs: fadeOutMs)
        onOutputLevelChanged?(0)
    }

    // MARK: - Internal Queue Pumping

    private func pumpPrefetch() {
        guard isActiveSession, let config else { return }
        let inFlightCount = queue.filter { $0.task != nil && $0.outcome == nil }.count
        let budget = maxPrefetch - inFlightCount
        guard budget > 0 else { return }

        var started = 0
        let gen = sessionGeneration
        for idx in queue.indices where queue[idx].task == nil && queue[idx].outcome == nil {
            guard started < budget else { break }
            let seq = queue[idx].sequence
            let text = queue[idx].text
            let synth = synthesizer
            queue[idx].task = Task { [weak self] in
                do {
                    let chunk = try await synth.synthesize(
                        text: text,
                        profile: config.profile,
                        apiKey: config.apiKey,
                        resolvedBaseUrl: config.baseUrl
                    )
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self?.completeSynthesis(generation: gen, sequence: seq, outcome: .audio(chunk.data))
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    let reason = error.localizedDescription
                    await MainActor.run {
                        self?.completeSynthesis(
                            generation: gen,
                            sequence: seq,
                            outcome: .fallbackText(text, reason: reason)
                        )
                    }
                }
            }
            started += 1
        }
    }

    private func completeSynthesis(generation: Int, sequence: Int, outcome: SlotOutcome) {
        guard generation == sessionGeneration, isActiveSession else { return }
        guard let idx = queue.firstIndex(where: { $0.sequence == sequence }) else { return }
        queue[idx].outcome = outcome
        queue[idx].task = nil
        pumpPrefetch()
        playNextIfReady()
    }

    private func playNextIfReady() {
        guard isActiveSession, !isPaused, !isPlayingCurrent, fallback == nil else { return }
        guard let head = queue.first, let outcome = head.outcome else {
            checkSessionCompletion()
            return
        }
        queue.removeFirst()
        pumpPrefetch()

        switch outcome {
        case .audio(let data):
            do {
                isPlayingCurrent = true
                try backend.play(audioData: data)
                onSentenceStarted?(head.sequence, head.text)
                onChunkStarted?()
            } catch {
                isPlayingCurrent = false
                triggerFallback(sequence: head.sequence, sentence: head.text, reason: error.localizedDescription)
            }
        case .fallbackText(let sentence, let reason):
            triggerFallback(sequence: head.sequence, sentence: sentence, reason: reason)
        }
    }

    func systemFallbackDidStart() {
        if let fallback { onSentenceStarted?(fallback.sequence, fallback.text) }
    }

    private func triggerFallback(sequence: Int, sentence: String, reason: String) {
        guard let onFallbackToSystem else {
            playNextIfReady()
            return
        }
        let gen = sessionGeneration
        fallback = (sequence, sentence)
        onFallbackToSystem(sentence, reason) { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.fallback = nil
            self.playNextIfReady()
        }
    }

    private func handleBackendChunkFinished() {
        guard isActiveSession else { return }
        isPlayingCurrent = false
        playNextIfReady()
    }

    private func checkSessionCompletion() {
        guard isActiveSession, !isPaused, streamFinished, !isPlayingCurrent, fallback == nil, queue.isEmpty else {
            return
        }
        isActiveSession = false
        onOutputLevelChanged?(0)
        onDidFinishAll?()
    }
}
