import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import Foundation
#if os(iOS)
import UIKit
import WebRTC
#endif

/// Lightweight on-device Voice Activity Detector (energy RMS + zero-crossing rate).
/// Pure value type so barge-in onset (`>= 220ms`) and silence detection are deterministically testable.
struct VoiceActivityDetector: Sendable {
    struct Evaluation: Equatable, Sendable {
        let rms: Float
        let normalizedLevel: Float
        let zeroCrossingRate: Float
        let isSpeechFrame: Bool
        let sustainedSpeechDuration: TimeInterval
        let triggeredBargeIn: Bool
    }

    let listeningRmsThreshold: Float
    let bargeInRmsThreshold: Float
    let minVoiceZCR: Float
    let maxVoiceZCR: Float
    let bargeInDuration: TimeInterval

    private(set) var sustainedSpeechDuration: TimeInterval = 0
    private var bargeInFiredForCurrentBurst = false

    init(
        listeningRmsThreshold: Float = 0.018,
        bargeInRmsThreshold: Float = 0.036,
        minVoiceZCR: Float = 0.012,
        maxVoiceZCR: Float = 0.40,
        bargeInDuration: TimeInterval = VoiceBargeInPolicy.sustainedSpeechDuration
    ) {
        self.listeningRmsThreshold = listeningRmsThreshold
        self.bargeInRmsThreshold = bargeInRmsThreshold
        self.minVoiceZCR = minVoiceZCR
        self.maxVoiceZCR = maxVoiceZCR
        self.bargeInDuration = bargeInDuration
    }

    mutating func reset() {
        sustainedSpeechDuration = 0
        bargeInFiredForCurrentBurst = false
    }

    mutating func process(
        samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        isAgentSpeaking: Bool
    ) -> Evaluation {
        guard !samples.isEmpty, sampleRate > 0 else {
            return Evaluation(
                rms: 0,
                normalizedLevel: 0,
                zeroCrossingRate: 0,
                isSpeechFrame: false,
                sustainedSpeechDuration: sustainedSpeechDuration,
                triggeredBargeIn: false
            )
        }

        var sumSquares: Float = 0
        var zeroCrossings = 0
        var prev = samples[0]
        sumSquares += prev * prev

        for idx in 1..<samples.count {
            let s = samples[idx]
            sumSquares += s * s
            if (prev >= 0 && s < 0) || (prev < 0 && s >= 0) {
                zeroCrossings += 1
            }
            prev = s
        }

        let count = Float(samples.count)
        let rms = sqrt(sumSquares / count)
        let zcr = Float(zeroCrossings) / max(1, count - 1)
        // Normalize per-sample zero-crossing rate to the 16 kHz reference used by minVoiceZCR/maxVoiceZCR
        // so 48 kHz iOS microphone buffers do not reject natural low/mid-pitched speech.
        let normalizedZCR = zcr * Float(sampleRate / 16_000.0)
        let frameDuration = Double(samples.count) / sampleRate
        let normalizedLevel = min(1.0, max(0.0, (rms - 0.005) / 0.14))

        let threshold = isAgentSpeaking ? bargeInRmsThreshold : listeningRmsThreshold
        let isSpeech = rms >= threshold && normalizedZCR >= minVoiceZCR && normalizedZCR <= maxVoiceZCR

        var triggered = false
        if isSpeech {
            sustainedSpeechDuration += frameDuration
            if isAgentSpeaking && !bargeInFiredForCurrentBurst && sustainedSpeechDuration >= bargeInDuration {
                bargeInFiredForCurrentBurst = true
                triggered = true
            }
        } else {
            sustainedSpeechDuration = 0
            bargeInFiredForCurrentBurst = false
        }

        return Evaluation(
            rms: rms,
            normalizedLevel: normalizedLevel,
            zeroCrossingRate: zcr,
            isSpeechFrame: isSpeech,
            sustainedSpeechDuration: sustainedSpeechDuration,
            triggeredBargeIn: triggered
        )
    }

    mutating func process(
        samples: [Float],
        sampleRate: Double,
        isAgentSpeaking: Bool
    ) -> Evaluation {
        samples.withUnsafeBufferPointer { buffer in
            process(samples: buffer, sampleRate: sampleRate, isAgentSpeaking: isAgentSpeaking)
        }
    }
}

/// Abstract full-duplex audio pipeline contract for `VoiceCallSession`.
@MainActor
protocol VoiceAudioPipelineControlling: AnyObject {
    var currentRoute: VoiceAudioRoute { get }
    var supportsAutomaticBargeIn: Bool { get }
    var isMuted: Bool { get }
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? { get set }
    var onInputLevelChanged: ((Float) -> Void)? { get set }
    var onSpeechActivityChanged: ((Bool) -> Void)? { get set }
    var onBargeInDetected: (() -> Void)? { get set }
    var onRouteChanged: ((VoiceAudioRoute) -> Void)? { get set }
    var onSessionInterrupted: ((Bool) -> Void)? { get set }
    var onEngineRecovered: (() -> Void)? { get set }

    func start() async throws
    func stop()
    func resumeAfterInterruption() async throws
    func setMuted(_ muted: Bool)
    func setNearFieldMode(_ mode: CompanionNearFieldMode)
    func resetCapture()
    func finishPress(_ completion: @escaping @MainActor @Sendable () -> Void)
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool)
    func toggleSpeakerOverride()
    /// Plays a gentle 180ms ready cue when the call enters ready-to-speak state
    /// (falling back to a light haptic if output volume is muted).
    func playReadyCue()
    func playSubtleThinkingCue()
}

extension VoiceAudioPipelineControlling {
    var onSessionInterrupted: ((Bool) -> Void)? { get { nil } set {} }
    var onEngineRecovered: (() -> Void)? { get { nil } set {} }
    func resumeAfterInterruption() async throws {}
    func toggleSpeakerOverride() {}
    func setNearFieldMode(_ mode: CompanionNearFieldMode) {}
    func resetCapture() {}
    func finishPress(_ completion: @escaping @MainActor @Sendable () -> Void) { completion() }
}

/// Native Apple full-duplex voice audio pipeline:
/// - iOS: `AVAudioSession(.playAndRecord, mode: .voiceChat)` + `AVAudioEngine` Voice Processing IO
/// - macOS: CoreAudio direct `AVAudioEngine` Voice Processing IO (AEC + AGC + Noise Suppression)
/// - Off-main blocking audio queue + real-time energy/ZCR VAD for 220ms barge-in detection
@MainActor
final class VoiceAudioPipeline: VoiceAudioPipelineControlling {
    #if os(macOS)
    private static let audioQueue = DispatchQueue(label: "app.amber.macos.voice.audio", qos: .userInitiated)
    #endif

    static func enqueueAudioWork(_ work: @escaping @Sendable () -> Void) {
        #if os(iOS)
        BackgroundAudioKeepAlive.defaultBlockingAudioWorkRunner(work, {})
        #else
        audioQueue.async(execute: work)
        #endif
    }

    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?
    var onEngineRecovered: (() -> Void)?

    private(set) var currentRoute: VoiceAudioRoute = .speaker
    private(set) var isMuted = false
    var supportsAutomaticBargeIn: Bool {
        currentRoute.isHeadworn || tapState.lock.withLock { tapState.hasVoiceProcessing }
    }

    // Owned by the shared audio work queue, including while start is suspended.
    private final class EngineState: @unchecked Sendable {
        var mode: CompanionNearFieldMode = .off
        var gain = VoiceGainPolicy()
        var engine: AVAudioEngine?
        var cuePlayer: AVAudioPlayer?

        func stopEngine() {
            guard let engine else { return }
            gain.apply(.off, to: engine.inputNode)
            gain = VoiceGainPolicy()
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if engine.inputNode.isVoiceProcessingEnabled {
                try? engine.inputNode.setVoiceProcessingEnabled(false)
            }
            self.engine = nil
        }
    }
    private let engineState = EngineState()
    private var isRunning = false
    private var isInterrupted = false
    private var generation = 0
    private var preferSpeaker = true
    private var observerTokens: [NSObjectProtocol] = []
    private var configRecoveryTask: Task<Void, Never>?
    private var recoveryID: UUID?
    private(set) var isVoiceProcessingDisabledForSession = false
    private var recentConfigRecoveryUptimes: [TimeInterval] = []
    private let notificationCenter: NotificationCenter
    #if os(iOS)
    private var interruptionProbeTask: Task<Void, Never>?
    private let isAppForegroundActive: @MainActor () -> Bool
    private let interruptionProbeDelays: [Duration]
    private let foregroundReturnProbeDelay: Duration
    private let probeSessionReactivationOverride: (@Sendable () -> Bool)?
    #endif
    private let configChangeDebounceDelay: Duration
    private let configChangeBackoffDelay: Duration
    private let configRecoveryWindowSeconds: TimeInterval
    private let activateAndStartOverride: (@MainActor (_ useVoiceProcessing: Bool) async throws -> Void)?
    private let inPlaceRestartOverride: (@MainActor () async throws -> Bool)?
    private let engineRunningOverride: (@Sendable () -> Bool)?
    private let activeEngineIDOverride: (@Sendable () -> ObjectIdentifier?)?
    private let hasVoiceProcessingOverride: (@Sendable () -> Bool)?

    init(
        notificationCenter: NotificationCenter = .default,
        isAppForegroundActive: (@MainActor () -> Bool)? = nil,
        interruptionProbeDelays: [Duration] = [.milliseconds(1_500), .milliseconds(2_500), .milliseconds(4_000)],
        foregroundReturnProbeDelay: Duration = .milliseconds(300),
        configChangeDebounceDelay: Duration = .milliseconds(150),
        configChangeBackoffDelay: Duration = .milliseconds(400),
        configRecoveryWindowSeconds: TimeInterval = 6.0,
        activateAndStartOverride: (@MainActor (_ useVoiceProcessing: Bool) async throws -> Void)? = nil,
        inPlaceRestartOverride: (@MainActor () async throws -> Bool)? = nil,
        probeSessionReactivationOverride: (@Sendable () -> Bool)? = nil,
        engineRunningOverride: (@Sendable () -> Bool)? = nil,
        activeEngineIDOverride: (@Sendable () -> ObjectIdentifier?)? = nil,
        hasVoiceProcessingOverride: (@Sendable () -> Bool)? = nil
    ) {
        self.notificationCenter = notificationCenter
        #if os(iOS)
        self.isAppForegroundActive = isAppForegroundActive ?? { UIApplication.shared.applicationState == .active }
        self.interruptionProbeDelays = interruptionProbeDelays
        self.foregroundReturnProbeDelay = foregroundReturnProbeDelay
        self.probeSessionReactivationOverride = probeSessionReactivationOverride
        #endif
        self.configChangeDebounceDelay = configChangeDebounceDelay
        self.configChangeBackoffDelay = configChangeBackoffDelay
        self.configRecoveryWindowSeconds = configRecoveryWindowSeconds
        self.activateAndStartOverride = activateAndStartOverride
        self.inPlaceRestartOverride = inPlaceRestartOverride
        self.engineRunningOverride = engineRunningOverride
        self.activeEngineIDOverride = activeEngineIDOverride
        self.hasVoiceProcessingOverride = hasVoiceProcessingOverride
    }

    /// State shared with the realtime audio tap callback, synchronized via a lock.
    private final class TapSharedState: @unchecked Sendable {
        let lock = NSLock()
        let capture = VoiceCaptureStream()
        // Only the capture queue mutates the detector and its history.
        var lastTicket: Int?
        var lastSpeaker = false
        var isAgentSpeaking = false
        var allowAutoBargeIn = true
        var hasVoiceProcessing = false
        var vad = VoiceActivityDetector()
        var lastLevelDispatchUptime: TimeInterval = 0
        var lastSpeechState = false
    }

    private let tapState = TapSharedState()

    /// The tap creates an independent buffer and hands it over without retaining or mutating it.
    private struct PCMBufferTransfer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    func start() async throws {
        guard !isRunning else { return }
        generation &+= 1
        let startGeneration = generation
        isInterrupted = false
        isVoiceProcessingDisabledForSession = false
        recentConfigRecoveryUptimes.removeAll()
        configRecoveryTask?.cancel()
        configRecoveryTask = nil
        #if os(iOS)
        interruptionProbeTask?.cancel()
        interruptionProbeTask = nil
        #endif
        tapState.lock.withLock {
            tapState.isAgentSpeaking = false
        }

        try await activateSessionAndStartEngine(generation: startGeneration)

        guard generation == startGeneration, !Task.isCancelled else {
            if generation == startGeneration { stop() }
            throw CancellationError()
        }
        self.isRunning = true
        installObserversIfNeeded(generation: startGeneration)
        refreshCurrentRoute()
        #if os(iOS)
        // Guard against an iounit configuration stop that occurred right before observers attached.
        scheduleEngineRecoveryIfNeeded(expectedGeneration: startGeneration, changedEngineID: nil)
        #endif
    }

    func resumeAfterInterruption() async throws {
        try await recoverEngine(cancelConfigRecovery: true)
    }

    private func recoverEngine(cancelConfigRecovery: Bool) async throws {
        guard isRunning else { return }
        let expectedGeneration = generation
        let recovery = UUID()
        recoveryID = recovery
        defer { if recoveryID == recovery { recoveryID = nil } }
        isInterrupted = false
        if cancelConfigRecovery {
            configRecoveryTask?.cancel()
            configRecoveryTask = nil
        }
        #if os(iOS)
        interruptionProbeTask?.cancel()
        interruptionProbeTask = nil
        #endif
        resetCapture()

        var lastError: Error?
        for attempt in 0..<2 {
            if attempt > 0 {
                try await Task.sleep(for: .milliseconds(350))
            }
            guard isRunning, generation == expectedGeneration, !isInterrupted, !Task.isCancelled else {
                return
            }
            do {
                try await activateSessionAndStartEngine(generation: expectedGeneration)
                guard isRunning, generation == expectedGeneration, !isInterrupted else { return }
                refreshCurrentRoute()
                return
            } catch {
                lastError = error
            }
        }
        if let lastError {
            throw lastError
        }
    }

    private func activateSessionAndStartEngine(generation startGeneration: Int) async throws {
        let allowVoiceProcessing = !isVoiceProcessingDisabledForSession
        if let activateAndStartOverride {
            try await activateAndStartOverride(allowVoiceProcessing)
            return
        }
        let preferSpeakerSnapshot = preferSpeaker
        let engineState = engineState
        let fellBackFromVoiceProcessing: Bool = try await withCheckedThrowingContinuation { continuation in
            Self.enqueueAudioWork { [self] in
                do {
                    engineState.stopEngine()
                    tapState.lock.withLock { tapState.hasVoiceProcessing = false }
                    #if os(iOS)
                    let session = AVAudioSession.sharedInstance()
                    try Self.configureSession(session, preferSpeaker: preferSpeakerSnapshot)
                    // Align speaker output clock with 48 kHz built-in mic before AUVoiceIO starts,
                    // avoiding 44.1 kHz / 48 kHz hardware format reconfiguration loops after music playback.
                    try? session.setPreferredSampleRate(48_000)
                    // Prevent iOS from swallowing ready tones and sensory feedback while recording.
                    try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                    try session.setPreferredIOBufferDuration(0.02)
                    try session.setActive(true)
                    BackgroundAudioKeepAlive.recordMediaSessionActivation()
                    #else
                    _ = preferSpeakerSnapshot
                    #endif
                    let audioEngine: AVAudioEngine
                    var degradedFromVP = false
                    if allowVoiceProcessing {
                        do {
                            audioEngine = try startEngine(voiceProcessing: true, generation: startGeneration)
                        } catch {
                            // AUVoiceIO can fail on routes that support regular microphone capture.
                            degradedFromVP = true
                            audioEngine = try startEngine(voiceProcessing: false, generation: startGeneration)
                        }
                    } else {
                        audioEngine = try startEngine(voiceProcessing: false, generation: startGeneration)
                    }
                    tapState.lock.withLock {
                        tapState.hasVoiceProcessing = audioEngine.inputNode.isVoiceProcessingEnabled
                    }
                    engineState.engine = audioEngine
                    continuation.resume(returning: degradedFromVP)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if fellBackFromVoiceProcessing {
            isVoiceProcessingDisabledForSession = true
        }
    }

    /// Restarts the existing stopped `AVAudioEngine` in-place after an `AVAudioEngineConfigurationChange`
    /// without calling `setVoiceProcessingEnabled(false)` or `AVAudioSession.setCategory(...)`, which would
    /// otherwise undo the newly settled hardware route/clock and trigger an infinite reconfiguration loop.
    private func restartExistingEngineInPlace(generation expectedGeneration: Int) async throws -> Bool {
        let recovery = UUID()
        recoveryID = recovery
        defer { if recoveryID == recovery { recoveryID = nil } }
        if let inPlaceRestartOverride {
            let restarted = try await inPlaceRestartOverride()
            guard isRunning, generation == expectedGeneration, !isInterrupted else { return false }
            if restarted { refreshCurrentRoute() }
            return restarted
        }
        let engineState = engineState
        let restarted: Bool = try await withCheckedThrowingContinuation { continuation in
            Self.enqueueAudioWork { [self] in
                guard let engine = engineState.engine else {
                    continuation.resume(returning: false)
                    return
                }
                engineState.gain.apply(engineState.mode, to: engine.inputNode)
                if engine.isRunning {
                    continuation.resume(returning: true)
                    return
                }
                do {
                    let inputNode = engine.inputNode
                    inputNode.removeTap(onBus: 0)
                    let format = inputNode.outputFormat(forBus: 0)
                    guard format.sampleRate > 0, format.channelCount > 0 else {
                        continuation.resume(returning: false)
                        return
                    }
                    installInputTap(on: inputNode, format: format, generation: expectedGeneration)
                    engine.prepare()
                    try engine.start()
                    tapState.lock.withLock {
                        tapState.hasVoiceProcessing = inputNode.isVoiceProcessingEnabled
                    }
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        guard isRunning, generation == expectedGeneration, !isInterrupted else { return false }
        if restarted {
            refreshCurrentRoute()
        }
        return restarted
    }

    private nonisolated func startEngine(voiceProcessing: Bool, generation: Int) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        if voiceProcessing {
            try inputNode.setVoiceProcessingEnabled(true)
            // Connect the output reference before installing the input tap.
            _ = engine.mainMixerNode
        }
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            #if os(macOS)
            throw DesktopRuntimeError.message("未检测到可用的麦克风输入设备，请检查系统声音设置。")
            #else
            throw CocoaError(.featureUnsupported)
            #endif
        }
        engineState.gain.apply(engineState.mode, to: inputNode)
        installInputTap(on: inputNode, format: format, generation: generation)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engineState.gain.apply(.off, to: inputNode)
            engineState.gain = VoiceGainPolicy()
            inputNode.removeTap(onBus: 0)
            engine.stop()
            if inputNode.isVoiceProcessingEnabled {
                try? inputNode.setVoiceProcessingEnabled(false)
            }
            throw error
        }
        return engine
    }

    func stop() {
        generation &+= 1
        isRunning = false
        recoveryID = nil
        isInterrupted = false
        isVoiceProcessingDisabledForSession = false
        recentConfigRecoveryUptimes.removeAll()
        configRecoveryTask?.cancel()
        configRecoveryTask = nil
        #if os(iOS)
        interruptionProbeTask?.cancel()
        interruptionProbeTask = nil
        #endif
        removeObservers()
        tapState.capture.reset(mode: .off, replacingTap: true)
        nearFieldMode = .off
        let engineState = engineState
        tapState.lock.withLock { tapState.hasVoiceProcessing = false }
        onInputLevelChanged?(0)

        #if os(iOS)
        let shouldDeactivateRealAudioSession = activateAndStartOverride == nil
        #endif
        Self.enqueueAudioWork {
            engineState.cuePlayer?.stop()
            engineState.cuePlayer = nil
            engineState.stopEngine()
            engineState.mode = .off
            #if os(iOS)
            if shouldDeactivateRealAudioSession {
                try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(false)
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            #endif
        }
    }

    private var nearFieldMode: CompanionNearFieldMode = .off
    private var pressFormat: AVAudioFormat?

    func finishPress(_ completion: @escaping @MainActor @Sendable () -> Void) {
        guard nearFieldMode.usesGate else { completion(); return }
        tapState.capture.finishPress { [weak self] tail in
            if let self, !self.isMuted, !tail.isEmpty, let format = self.pressFormat,
               let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(tail.count)) {
                pcm.frameLength = pcm.frameCapacity
                Self.replaceChannels(pcm, samples: tail)
                self.onAudioBuffer?(pcm)
            }
            completion()
        }
    }

    func setNearFieldMode(_ mode: CompanionNearFieldMode) {
        guard mode != nearFieldMode else { return }
        nearFieldMode = mode
        #if os(iOS)
        pressFormat = mode == .voiceLock ? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) : nil
        #endif
        tapState.capture.reset(mode: mode)
        refreshGain()
    }

    private func refreshGain() {
        let mode = nearFieldMode
        Self.enqueueAudioWork { [engineState] in
            engineState.mode = mode
            if let node = engineState.engine?.inputNode { engineState.gain.apply(mode, to: node) }
        }
    }

    func resetCapture() {
        tapState.capture.reset()
    }

    func setMuted(_ muted: Bool) {
        if muted != isMuted { tapState.capture.reset(muted: muted) }
        isMuted = muted
        if muted {
            onInputLevelChanged?(0)
            onSpeechActivityChanged?(false)
        }
    }

    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {
        tapState.lock.withLock {
            tapState.isAgentSpeaking = speaking
            tapState.allowAutoBargeIn = allowAutoBargeIn
        }
    }

    #if os(iOS)
    func toggleSpeakerOverride() {
        guard isRunning, !currentRoute.isHeadworn else { return }
        preferSpeaker.toggle()
        let wantsSpeaker = preferSpeaker
        Self.enqueueAudioWork { [weak self] in
            let session = AVAudioSession.sharedInstance()
            try? Self.configureSession(session, preferSpeaker: wantsSpeaker)
            Task { @MainActor [weak self] in
                self?.refreshCurrentRoute()
            }
        }
    }

    private nonisolated static func configureSession(_ session: AVAudioSession, preferSpeaker: Bool) throws {
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
        if preferSpeaker { options.insert(.defaultToSpeaker) }
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    }
    #endif

    func playReadyCue() {
        playCue(Self.readyCueWAV, volume: 0.28, hapticFallback: true)
    }

    func playSubtleThinkingCue() {
        playCue(Self.makeSoftThinkingChimeWAV(), volume: 0.20, hapticFallback: false)
    }

    private nonisolated static let readyCueWAV = makeReadyCueWAV()

    private func playCue(_ wavData: Data, volume: Float, hapticFallback: Bool) {
        guard isRunning else { return }
        let cueGeneration = generation
        let engineState = engineState
        Self.enqueueAudioWork { [weak self] in
            #if os(iOS)
            let canPlayAudio = AVAudioSession.sharedInstance().outputVolume > 0.02
            #else
            let canPlayAudio = true
            _ = cueGeneration
            _ = self
            #endif
            if canPlayAudio, let player = try? AVAudioPlayer(data: wavData) {
                player.volume = volume
                player.prepareToPlay()
                if player.play() {
                    engineState.cuePlayer = player
                    return
                }
            }
            #if os(iOS)
            if hapticFallback {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == cueGeneration else { return }
                    AmberHaptics.trigger(.lightImpact)
                }
            }
            #else
            _ = hapticFallback
            #endif
        }
    }

    // MARK: - Input Tap

    private nonisolated func installInputTap(on inputNode: AVAudioInputNode, format: AVAudioFormat?, generation: Int) {
        let sharedState = tapState
        let tap = sharedState.capture.reset(replacingTap: true)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
            guard let ticket = sharedState.capture.ticket(for: tap), buffer.frameLength > 0,
                  let copy = Self.copyPCMBuffer(buffer) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            sharedState.capture.submit(ticket) { [weak self] filter, gated in
                guard let output = Self.processInput(copy, filter: &filter, gated: gated),
                      let samples = Self.firstChannel(output.buffer) else { return nil }
                let rate = output.buffer.format.sampleRate
                let (speaking, allowBarge) = sharedState.lock.withLock {
                    (sharedState.isAgentSpeaking, sharedState.allowAutoBargeIn)
                }
                let newCapture = ticket != sharedState.lastTicket
                if newCapture || speaking != sharedState.lastSpeaker {
                    sharedState.vad.reset()
                    sharedState.lastSpeaker = speaking
                    sharedState.lastTicket = ticket
                }
                let result = sharedState.vad.process(samples: samples, sampleRate: rate, isAgentSpeaking: speaking)
                let emitLevel = now - sharedState.lastLevelDispatchUptime >= 0.05
                if emitLevel { sharedState.lastLevelDispatchUptime = now }
                let changed = result.isSpeechFrame != sharedState.lastSpeechState || (newCapture && result.isSpeechFrame)
                sharedState.lastSpeechState = result.isSpeechFrame
                return { [weak self] in
                    guard let self, self.isRunning, !self.isInterrupted, !self.isMuted,
                          self.generation == generation else { return }
                    if gated { self.pressFormat = output.buffer.format }
                    self.onAudioBuffer?(output.buffer)
                    if emitLevel { self.onInputLevelChanged?(result.normalizedLevel) }
                    if changed { self.onSpeechActivityChanged?(result.isSpeechFrame) }
                    if result.triggeredBargeIn && allowBarge { self.onBargeInDetected?() }
                }
            }
        }
    }

    private nonisolated static func processInput(
        _ copy: PCMBufferTransfer, filter: inout VoiceCaptureFilter, gated: Bool
    ) -> PCMBufferTransfer? {
        guard gated else { return copy }
        #if os(iOS)
        if let denoiser = filter.denoiser {
            var samples = denoiser.run(copy.buffer)
            guard !samples.isEmpty,
                  let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
            else { return nil }
            filter.gate.filter(&samples, sampleRate: 16_000)
            pcm.frameLength = pcm.frameCapacity
            replaceChannels(pcm, samples: samples)
            return PCMBufferTransfer(buffer: pcm)
        }
        #endif
        guard var samples = firstChannel(copy.buffer) else { return nil }
        filter.gate.filter(&samples, sampleRate: copy.buffer.format.sampleRate)
        // Never leave an unfiltered second channel for a downstream converter.
        replaceChannels(copy.buffer, samples: samples)
        return copy
    }

    private nonisolated static func firstChannel(_ pcm: AVAudioPCMBuffer) -> [Float]? {
        let frames = 0..<Int(pcm.frameLength)
        let stride = pcm.stride
        if let data = pcm.floatChannelData?[0] { return frames.map { data[$0 * stride] } }
        if let data = pcm.int16ChannelData?[0] { return frames.map { Float(data[$0 * stride]) / 32768 } }
        if let data = pcm.int32ChannelData?[0] { return frames.map { Float(data[$0 * stride]) / 2147483648 } }
        return nil
    }

    private nonisolated static func replaceChannels(_ pcm: AVAudioPCMBuffer, samples: [Float]) {
        let stride = pcm.stride
        for channel in 0..<Int(pcm.format.channelCount) {
            if let data = pcm.floatChannelData?[channel] {
                for i in samples.indices { data[i * stride] = samples[i] }
            } else if let data = pcm.int16ChannelData?[channel] {
                for i in samples.indices { data[i * stride] = Int16(clamping: Int(samples[i] * 32768)) }
            } else if let data = pcm.int32ChannelData?[channel] {
                for i in samples.indices { data[i * stride] = Int32(clamping: Int(samples[i] * 2147483648)) }
            }
        }
    }

    private nonisolated static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> PCMBufferTransfer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else { return nil }
        copy.frameLength = source.frameLength
        let buffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (index, input) in UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList).enumerated() {
            guard let src = input.mData, let dst = buffers[index].mData,
                  input.mDataByteSize <= buffers[index].mDataByteSize else { return nil }
            memcpy(dst, src, Int(input.mDataByteSize))
        }
        return PCMBufferTransfer(buffer: copy)
    }

    // MARK: - Route & Interruption Observers

    private func installObserversIfNeeded(generation: Int) {
        guard observerTokens.isEmpty else { return }
        let center = notificationCenter
        #if os(iOS)
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == generation else { return }
                    self.resetCapture()
                    self.refreshGain()
                    self.refreshCurrentRoute()
                    if let rawReason,
                       let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
                       reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .routeConfigurationChange {
                        if self.isInterrupted {
                            self.scheduleForegroundInterruptionRecoveryIfNeeded(
                                expectedGeneration: generation,
                                delays: [self.foregroundReturnProbeDelay]
                            )
                        } else {
                            self.scheduleEngineRecoveryIfNeeded(expectedGeneration: generation, changedEngineID: nil)
                        }
                    }
                }
            }
        )
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let rawReason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                let wasSuspended = (note.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool) == true
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == generation, let rawType,
                          let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                    if type == .began {
                        let reason = rawReason.flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
                        // iOS delivers `appWasSuspended` (rawValue 1) and `.routeDisconnected` as one-way `.began`
                        // notifications with no matching `.ended`. Recover the engine instead of stalling forever.
                        let isAppSuspendedReason = rawReason == 1 || (reason == nil && wasSuspended)
                        if isAppSuspendedReason || reason == .routeDisconnected {
                            self.resetCapture()
                            self.refreshGain()
                            self.refreshCurrentRoute()
                            self.scheduleEngineRecoveryIfNeeded(expectedGeneration: generation, changedEngineID: nil)
                            return
                        }
                        self.isInterrupted = true
                        self.configRecoveryTask?.cancel()
                        self.configRecoveryTask = nil
                        self.interruptionProbeTask?.cancel()
                        self.interruptionProbeTask = nil
                        self.pauseEngineForInterruption()
                        self.onSessionInterrupted?(true)
                        self.scheduleForegroundInterruptionRecoveryIfNeeded(
                            expectedGeneration: generation,
                            delays: self.interruptionProbeDelays
                        )
                    } else if type == .ended, self.isInterrupted {
                        self.interruptionProbeTask?.cancel()
                        self.interruptionProbeTask = nil
                        self.isInterrupted = false
                        self.onSessionInterrupted?(false)
                    }
                }
            }
        )
        #endif
        observerTokens.append(
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
                let changedEngineID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == generation else { return }
                    self.scheduleEngineRecoveryIfNeeded(expectedGeneration: generation, changedEngineID: changedEngineID)
                }
            }
        )
        #if os(iOS)
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, self.isRunning, !self.isInterrupted else { return }
                    self.isInterrupted = true
                    self.configRecoveryTask?.cancel()
                    self.configRecoveryTask = nil
                    self.interruptionProbeTask?.cancel()
                    self.interruptionProbeTask = nil
                    self.pauseEngineForInterruption()
                    self.onSessionInterrupted?(true)
                    self.isInterrupted = false
                    self.onSessionInterrupted?(false)
                }
            }
        )
        observerTokens.append(
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.isInterrupted, self.generation == generation else { return }
                    self.scheduleForegroundInterruptionRecoveryIfNeeded(
                        expectedGeneration: generation,
                        delays: [self.foregroundReturnProbeDelay] + self.interruptionProbeDelays
                    )
                }
            }
        )
        #endif
    }

    private func pauseEngineForInterruption() {
        tapState.capture.reset(replacingTap: true)
        let engineState = engineState
        tapState.lock.withLock { tapState.hasVoiceProcessing = false }
        onInputLevelChanged?(0)
        Self.enqueueAudioWork {
            engineState.cuePlayer?.stop()
            engineState.cuePlayer = nil
            engineState.stopEngine()
        }
    }

    #if os(iOS)
    private func scheduleForegroundInterruptionRecoveryIfNeeded(expectedGeneration: Int, delays: [Duration]) {
        guard isRunning, isInterrupted, recoveryID == nil, generation == expectedGeneration, !delays.isEmpty else { return }
        interruptionProbeTask?.cancel()
        interruptionProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in delays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isRunning, self.isInterrupted,
                      self.recoveryID == nil, self.generation == expectedGeneration else { return }
                guard self.isAppForegroundActive() else { return }
                let preferSpeakerSnapshot = self.preferSpeaker
                let probeOverride = self.probeSessionReactivationOverride
                let canResume = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    Self.enqueueAudioWork {
                        if let probeOverride {
                            continuation.resume(returning: probeOverride())
                            return
                        }
                        let session = AVAudioSession.sharedInstance()
                        do {
                            try Self.configureSession(session, preferSpeaker: preferSpeakerSnapshot)
                            try session.setActive(true)
                            BackgroundAudioKeepAlive.recordMediaSessionActivation()
                            continuation.resume(returning: true)
                        } catch {
                            continuation.resume(returning: false)
                        }
                    }
                }
                guard !Task.isCancelled, self.isRunning, self.isInterrupted,
                      self.recoveryID == nil, self.generation == expectedGeneration else { return }
                if canResume {
                    self.interruptionProbeTask = nil
                    self.isInterrupted = false
                    self.onSessionInterrupted?(false)
                    return
                }
            }
        }
    }
    #endif

    private static let maxInPlaceConfigRecoveriesBeforeDegradingVP = 2
    private static let maxRapidConfigRecoveriesBeforeEscalating = 4

    private func scheduleEngineRecoveryIfNeeded(expectedGeneration: Int, changedEngineID: ObjectIdentifier?) {
        guard isRunning, !isInterrupted, recoveryID == nil, generation == expectedGeneration else { return }
        if let changedEngineID {
            Self.enqueueAudioWork { [engineState, tapState] in
                guard let engine = engineState.engine, ObjectIdentifier(engine) == changedEngineID else { return }
                tapState.capture.reset()
                engineState.gain.apply(engineState.mode, to: engine.inputNode)
            }
        }
        configRecoveryTask?.cancel()
        configRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let window = self.configRecoveryWindowSeconds
            let hasRecentRecovery = self.recentConfigRecoveryUptimes.contains { now - $0 <= window }
            let debounce = hasRecentRecovery ? self.configChangeBackoffDelay : self.configChangeDebounceDelay
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                  self.recoveryID == nil, self.generation == expectedGeneration else { return }
            let engineState = self.engineState
            let runningOverride = self.engineRunningOverride
            let activeIDOverride = self.activeEngineIDOverride
            let vpOverride = self.hasVoiceProcessingOverride
            let (needsRestart, activeEngineUsesVP): (Bool, Bool) = await withCheckedContinuation { continuation in
                Self.enqueueAudioWork {
                    if let changedEngineID {
                        let currentID = activeIDOverride?() ?? engineState.engine.map(ObjectIdentifier.init)
                        guard currentID == changedEngineID else {
                            continuation.resume(returning: (false, false))
                            return
                        }
                    }
                    let usesVP = vpOverride?() ?? (engineState.engine?.inputNode.isVoiceProcessingEnabled == true)
                    if let runningOverride {
                        continuation.resume(returning: (!runningOverride(), usesVP))
                        return
                    }
                    continuation.resume(returning: (engineState.engine?.isRunning != true, usesVP))
                }
            }
            guard needsRestart, !Task.isCancelled, self.isRunning, !self.isInterrupted,
                  self.recoveryID == nil, self.generation == expectedGeneration else { return }

            let attemptUptime = ProcessInfo.processInfo.systemUptime
            self.recentConfigRecoveryUptimes.removeAll { attemptUptime - $0 > window }
            let rapidAttemptCount = self.recentConfigRecoveryUptimes.count

            // Hard circuit breaker: never enter an unbounded restart storm.
            if rapidAttemptCount >= Self.maxRapidConfigRecoveriesBeforeEscalating {
                self.configRecoveryTask = nil
                self.onSessionInterrupted?(true)
                self.onSessionInterrupted?(false)
                return
            }

            // VPIO circuit breaker: if AUVoiceIO keeps triggering configuration stops even after
            // in-place restarts, degrade cleanly to a non-voice-processed engine for this call.
            if rapidAttemptCount >= Self.maxInPlaceConfigRecoveriesBeforeDegradingVP,
               !self.isVoiceProcessingDisabledForSession,
               activeEngineUsesVP {
                self.isVoiceProcessingDisabledForSession = true
                self.recentConfigRecoveryUptimes = [attemptUptime]
                do {
                    try await self.recoverEngine(cancelConfigRecovery: false)
                    guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                          self.generation == expectedGeneration else { return }
                    self.configRecoveryTask = nil
                    self.onEngineRecovered?()
                } catch {
                    guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                          self.generation == expectedGeneration else { return }
                    self.configRecoveryTask = nil
                    self.onSessionInterrupted?(true)
                    self.onSessionInterrupted?(false)
                }
                return
            }

            self.recentConfigRecoveryUptimes.append(attemptUptime)
            do {
                let restartedInPlace = try await self.restartExistingEngineInPlace(generation: expectedGeneration)
                if !restartedInPlace {
                    try await self.recoverEngine(cancelConfigRecovery: false)
                }
                guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                      self.generation == expectedGeneration else { return }
                self.configRecoveryTask = nil
                self.onEngineRecovered?()
            } catch {
                do {
                    try await self.recoverEngine(cancelConfigRecovery: false)
                    guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                          self.generation == expectedGeneration else { return }
                    self.configRecoveryTask = nil
                    self.onEngineRecovered?()
                } catch {
                    guard !Task.isCancelled, self.isRunning, !self.isInterrupted,
                          self.generation == expectedGeneration else { return }
                    self.configRecoveryTask = nil
                    self.onSessionInterrupted?(true)
                    self.onSessionInterrupted?(false)
                }
            }
        }
    }

    private func removeObservers() {
        for token in observerTokens {
            notificationCenter.removeObserver(token)
        }
        observerTokens.removeAll()
    }

    private func refreshCurrentRoute() {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let detected: VoiceAudioRoute
        if outputs.contains(where: { $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE }) {
            detected = .bluetooth
        } else if outputs.contains(where: { $0.portType == .headphones || $0.portType == .usbAudio }) {
            detected = .headphones
        } else if outputs.contains(where: { $0.portType == .builtInSpeaker }) {
            detected = .speaker
        } else {
            detected = .receiver
        }
        #else
        let detected = Self.detectCoreAudioOutputRoute()
        #endif
        if detected != currentRoute {
            currentRoute = detected
            onRouteChanged?(detected)
        }
    }

    #if os(macOS)
    static func detectCoreAudioOutputRoute() -> VoiceAudioRoute {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propertySize, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return .speaker
        }
        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &transportAddress, 0, nil, &transportSize, &transportType) == noErr {
            if transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE {
                return .bluetooth
            }
            if transportType == kAudioDeviceTransportTypeUSB {
                return .headphones
            }
        }
        var dataSource: UInt32 = 0
        var sourceSize = UInt32(MemoryLayout<UInt32>.size)
        var sourceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &sourceAddress, 0, nil, &sourceSize, &dataSource) == noErr,
           dataSource == 0x6864706E {
            return .headphones
        }
        return .speaker
    }
    #endif

    /// Generates a warm 180ms two-note ascending ready chime in memory (zero bundled sound assets).
    nonisolated static func makeReadyCueWAV() -> Data {
        let sampleRate = 16_000
        let duration = 0.18
        let frameCount = Int(Double(sampleRate) * duration)
        var pcm: [Int16] = []
        pcm.reserveCapacity(frameCount)
        let splitFrame = Int(Double(sampleRate) * 0.085)
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let freq: Double = i < splitFrame ? 587.33 : 880.0 // D5 -> A5 gentle rising interval
            let localProgress = i < splitFrame
                ? Double(i) / Double(max(1, splitFrame))
                : Double(i - splitFrame) / Double(max(1, frameCount - splitFrame))
            let envelope = sin(.pi * localProgress) * exp(-2.2 * localProgress)
            let sample = sin(2.0 * .pi * freq * t) * envelope * 0.30
            pcm.append(Int16(max(-32767, min(32767, sample * 32767.0))))
        }
        return WAVAudioEncoder.encodeMono16BitPCM(samples: pcm, sampleRate: sampleRate)
    }

    /// Generates a crisp ~200ms low "du" beep in memory for unexpected disconnect -> auto-reconnect start.
    nonisolated static func makeReconnectingCueWAV() -> Data {
        let sampleRate = 16_000
        let duration = 0.20
        let frameCount = Int(Double(sampleRate) * duration)
        var pcm: [Int16] = []
        pcm.reserveCapacity(frameCount)
        let attackFrames = Double(sampleRate) * 0.015
        let releaseFrames = Double(sampleRate) * 0.035
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let progress = Double(i) / Double(max(1, frameCount - 1))
            let freq = 350.0 - 45.0 * progress // Gentle low-mid "du" drop (350Hz -> 305Hz)
            let attack = min(1.0, Double(i) / max(1.0, attackFrames))
            let release = min(1.0, Double(frameCount - 1 - i) / max(1.0, releaseFrames))
            let envelope = attack * release
            let fundamental = sin(2.0 * .pi * freq * t)
            let warmth = 0.18 * sin(2.0 * .pi * (freq * 2.0) * t)
            let sample = (fundamental + warmth) * envelope * 0.34
            pcm.append(Int16(max(-32767, min(32767, sample * 32767.0))))
        }
        return WAVAudioEncoder.encodeMono16BitPCM(samples: pcm, sampleRate: sampleRate)
    }

    /// Generates a distinct ~310ms double low tone in memory when reconnect retries are exhausted.
    nonisolated static func makeDisconnectedCueWAV() -> Data {
        let sampleRate = 16_000
        let tone1Frames = Int(Double(sampleRate) * 0.11)
        let gapFrames = Int(Double(sampleRate) * 0.07)
        let tone2Frames = Int(Double(sampleRate) * 0.13)
        let totalFrames = tone1Frames + gapFrames + tone2Frames
        var pcm: [Int16] = []
        pcm.reserveCapacity(totalFrames)

        func appendTone(frames: Int, freq: Double) {
            let attack = Double(sampleRate) * 0.012
            let release = Double(sampleRate) * 0.025
            for i in 0..<frames {
                let t = Double(i) / Double(sampleRate)
                let env = min(1.0, Double(i) / max(1.0, attack)) * min(1.0, Double(frames - 1 - i) / max(1.0, release))
                let sample = (sin(2.0 * .pi * freq * t) + 0.14 * sin(2.0 * .pi * freq * 2.0 * t)) * env * 0.34
                pcm.append(Int16(max(-32767, min(32767, sample * 32767.0))))
            }
        }

        appendTone(frames: tone1Frames, freq: 320.0)
        pcm.append(contentsOf: repeatElement(Int16(0), count: gapFrames))
        appendTone(frames: tone2Frames, freq: 235.0)
        return WAVAudioEncoder.encodeMono16BitPCM(samples: pcm, sampleRate: sampleRate)
    }

    /// Generates a tiny 140ms soft warm sine chime in memory for long tool waits.
    private nonisolated static func makeSoftThinkingChimeWAV() -> Data {
        let sampleRate = 16_000
        let duration = 0.14
        let frameCount = Int(Double(sampleRate) * duration)
        var pcm: [Int16] = []
        pcm.reserveCapacity(frameCount)
        let freq: Double = 528.0
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let progress = Double(i) / Double(frameCount)
            let envelope = sin(.pi * progress) * exp(-2.5 * progress)
            let sample = sin(2.0 * .pi * freq * t) * envelope * 0.24
            pcm.append(Int16(max(-32767, min(32767, sample * 32767.0))))
        }
        return WAVAudioEncoder.encodeMono16BitPCM(samples: pcm, sampleRate: sampleRate)
    }
}

#if os(iOS)
// MARK: - Unified Lightweight Voice Call Cue Player (WebRTC + Cascaded)

enum VoiceCallCueTone: String, Equatable, Sendable {
    /// Light ascending "ding" when reconnected / ready to speak.
    case ready
    /// Short low ~200ms "du" + light haptic when an unexpected drop begins auto-reconnect.
    case reconnecting
    /// Distinct double low tone when all reconnect attempts fail or call drops unrecoverably.
    case disconnected
}

@MainActor
protocol VoiceCallCuePlaying: AnyObject {
    func play(_ tone: VoiceCallCueTone)
    func stop()
}

/// Shared off-main-thread cue synthesizer/player usable across both WebRTC (realtime)
/// and cascaded voice calls. Synthesizes PCM WAV strictly in memory, ensures audio
/// session audibility even in background/lock-screen reconnect windows, and safely
/// falls back to haptics when system volume is muted or very low without ever blocking.
@MainActor
final class VoiceCallCuePlayer: VoiceCallCuePlaying {
    private final class PlaybackState: @unchecked Sendable {
        var player: AVAudioPlayer?
        var generation = 0
        var holdsAudioSession = false
        var keepAliveOwner: String?

        func release() {
            player?.stop()
            player = nil
            if holdsAudioSession {
                holdsAudioSession = false
                let rtcSession = RTCAudioSession.sharedInstance()
                rtcSession.lockForConfiguration()
                defer { rtcSession.unlockForConfiguration() }
                try? rtcSession.setActive(false)
            }
            if let owner = keepAliveOwner {
                keepAliveOwner = nil
                Task { @MainActor in BackgroundAudioKeepAlive.shared.resume(for: owner) }
            }
        }
    }

    private nonisolated static let readyWAV = VoiceAudioPipeline.makeReadyCueWAV()
    private nonisolated static let reconnectingWAV = VoiceAudioPipeline.makeReconnectingCueWAV()
    private nonisolated static let disconnectedWAV = VoiceAudioPipeline.makeDisconnectedCueWAV()

    private let state = PlaybackState()

    func play(_ tone: VoiceCallCueTone) {
        let wav: Data
        let volume: Float
        let ensureSessionActive: Bool
        let alwaysEmitLightHaptic: Bool
        let fallbackHaptic: AmberHapticEvent

        switch tone {
        case .ready:
            wav = Self.readyWAV
            volume = 0.30
            ensureSessionActive = false
            alwaysEmitLightHaptic = false
            fallbackHaptic = .lightImpact
        case .reconnecting:
            wav = Self.reconnectingWAV
            volume = 0.36
            ensureSessionActive = true
            alwaysEmitLightHaptic = true
            fallbackHaptic = .lightImpact
        case .disconnected:
            wav = Self.disconnectedWAV
            volume = 0.36
            ensureSessionActive = true
            alwaysEmitLightHaptic = false
            fallbackHaptic = .warning
        }

        if alwaysEmitLightHaptic {
            AmberHaptics.trigger(.lightImpact)
        }

        let owner = ensureSessionActive ? "voice-cue-\(UUID().uuidString)" : nil
        if let owner { BackgroundAudioKeepAlive.shared.suspend(for: owner) }
        let playbackState = state
        VoiceAudioPipeline.enqueueAudioWork {
            playbackState.generation &+= 1
            let currentGen = playbackState.generation
            playbackState.release()
            playbackState.keepAliveOwner = owner

            let session = AVAudioSession.sharedInstance()
            if ensureSessionActive, session.outputVolume > 0.02 {
                let rtcSession = RTCAudioSession.sharedInstance()
                rtcSession.lockForConfiguration()
                defer { rtcSession.unlockForConfiguration() }
                if session.category != .playAndRecord {
                    try? rtcSession.setCategory(.playAndRecord, mode: .voiceChat, options: [
                        .defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP
                    ])
                }
                if (try? rtcSession.setActive(true)) != nil {
                    playbackState.holdsAudioSession = true
                    BackgroundAudioKeepAlive.recordMediaSessionActivation()
                }
            }

            if session.outputVolume > 0.02,
               !ensureSessionActive || playbackState.holdsAudioSession,
               let player = try? AVAudioPlayer(data: wav) {
                player.volume = volume
                player.prepareToPlay()
                if player.play() {
                    playbackState.player = player
                    let clearDelay = player.duration + 0.10
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + clearDelay) {
                        Task { @MainActor in
                            VoiceAudioPipeline.enqueueAudioWork {
                                guard playbackState.generation == currentGen else { return }
                                playbackState.release()
                            }
                        }
                    }
                    return
                }
            }

            playbackState.release()
            if !alwaysEmitLightHaptic {
                Task { @MainActor in
                    AmberHaptics.trigger(fallbackHaptic)
                }
            }
        }
    }

    func stop() {
        let playbackState = state
        VoiceAudioPipeline.enqueueAudioWork {
            playbackState.generation &+= 1
            playbackState.release()
        }
    }
}
#endif
