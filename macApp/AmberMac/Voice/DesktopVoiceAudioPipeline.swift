import AVFoundation
import CoreAudio
import Foundation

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
        let frameDuration = Double(samples.count) / sampleRate
        let normalizedLevel = min(1.0, max(0.0, (rms - 0.005) / 0.14))

        let threshold = isAgentSpeaking ? bargeInRmsThreshold : listeningRmsThreshold
        let isSpeech = rms >= threshold && zcr >= minVoiceZCR && zcr <= maxVoiceZCR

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

/// Abstract full-duplex audio pipeline contract for `DesktopVoiceCallSession`.
@MainActor
protocol DesktopVoiceAudioPipelineControlling: AnyObject {
    var currentRoute: VoiceAudioRoute { get }
    var supportsAutomaticBargeIn: Bool { get }
    var isMuted: Bool { get }
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? { get set }
    var onInputLevelChanged: ((Float) -> Void)? { get set }
    var onSpeechActivityChanged: ((Bool) -> Void)? { get set }
    var onBargeInDetected: (() -> Void)? { get set }
    var onRouteChanged: ((VoiceAudioRoute) -> Void)? { get set }

    func start() async throws
    func stop()
    func setMuted(_ muted: Bool)
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool)
    func playReadyCue()
    func playSubtleThinkingCue()
}

/// Native macOS CoreAudio / `AVAudioEngine` full-duplex voice audio pipeline.
/// No iOS `AVAudioSession` — drives CoreAudio directly with Apple Voice Processing IO (AEC + AGC + NS).
@MainActor
final class DesktopVoiceAudioPipeline: DesktopVoiceAudioPipelineControlling {
    private static let audioQueue = DispatchQueue(label: "app.amber.macos.voice.audio", qos: .userInitiated)

    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?

    private(set) var currentRoute: VoiceAudioRoute = .speaker
    private(set) var isMuted = false
    var supportsAutomaticBargeIn: Bool {
        currentRoute.isHeadworn || tapState.lock.withLock { tapState.hasVoiceProcessing }
    }

    private final class EngineState: @unchecked Sendable {
        var engine: AVAudioEngine?
        var cuePlayer: AVAudioPlayer?
    }
    private let engineState = EngineState()
    private var isRunning = false
    private var generation = 0

    private final class TapSharedState: @unchecked Sendable {
        let lock = NSLock()
        var isMuted = false
        var isAgentSpeaking = false
        var allowAutoBargeIn = true
        var hasVoiceProcessing = false
        var vad = VoiceActivityDetector()
        var lastLevelDispatchUptime: TimeInterval = 0
        var lastSpeechState = false
    }
    private let tapState = TapSharedState()

    private struct PCMBufferTransfer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    func start() async throws {
        guard !isRunning else { return }
        generation &+= 1
        let startGeneration = generation
        tapState.lock.withLock {
            tapState.isMuted = isMuted
            tapState.isAgentSpeaking = false
            tapState.vad.reset()
            tapState.lastSpeechState = false
        }

        let engineState = engineState
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.audioQueue.async { [self] in
                do {
                    let audioEngine = AVAudioEngine()
                    let inputNode = audioEngine.inputNode
                    // Hardware AEC + noise suppression on macOS via Apple Voice Processing IO.
                    try? inputNode.setVoiceProcessingEnabled(true)
                    _ = audioEngine.mainMixerNode
                    let format = inputNode.outputFormat(forBus: 0)
                    guard format.sampleRate > 0, format.channelCount > 0 else {
                        throw DesktopRuntimeError.message("未检测到可用的麦克风输入设备，请检查系统声音设置。")
                    }
                    audioEngine.prepare()
                    try audioEngine.start()
                    installInputTap(on: inputNode, format: format, generation: startGeneration)
                    tapState.lock.withLock {
                        tapState.hasVoiceProcessing = inputNode.isVoiceProcessingEnabled
                    }
                    engineState.engine = audioEngine
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard generation == startGeneration, !Task.isCancelled else {
            if generation == startGeneration { stop() }
            throw CancellationError()
        }
        isRunning = true
        refreshCurrentRoute()
    }

    func stop() {
        generation &+= 1
        isRunning = false
        onInputLevelChanged?(0)
        let engineState = engineState
        Self.audioQueue.async {
            engineState.cuePlayer?.stop()
            engineState.cuePlayer = nil
            if let existingEngine = engineState.engine {
                existingEngine.inputNode.removeTap(onBus: 0)
                existingEngine.stop()
                try? existingEngine.inputNode.setVoiceProcessingEnabled(false)
                engineState.engine = nil
            }
        }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        tapState.lock.withLock {
            tapState.isMuted = muted
            if muted {
                tapState.vad.reset()
                tapState.lastSpeechState = false
            }
        }
        if muted {
            onInputLevelChanged?(0)
            onSpeechActivityChanged?(false)
        }
    }

    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {
        tapState.lock.withLock {
            if tapState.isAgentSpeaking != speaking {
                tapState.vad.reset()
            }
            tapState.isAgentSpeaking = speaking
            tapState.allowAutoBargeIn = allowAutoBargeIn
        }
    }

    func playReadyCue() {
        playCue(Self.readyCueWAV, volume: 0.25)
    }

    func playSubtleThinkingCue() {
        playCue(Self.makeSoftThinkingChimeWAV(), volume: 0.18)
    }

    private nonisolated static let readyCueWAV = makeReadyCueWAV()

    private func playCue(_ wavData: Data, volume: Float) {
        guard isRunning else { return }
        let engineState = engineState
        Self.audioQueue.async {
            guard let player = try? AVAudioPlayer(data: wavData) else { return }
            player.volume = volume
            player.prepareToPlay()
            if player.play() {
                engineState.cuePlayer = player
            }
        }
    }

    // MARK: - Input Tap

    private nonisolated func installInputTap(on inputNode: AVAudioInputNode, format: AVAudioFormat, generation: Int) {
        let sharedState = tapState
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
            guard let floatData = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let samples = UnsafeBufferPointer(start: floatData, count: Int(buffer.frameLength))
            let sampleRate = buffer.format.sampleRate
            let now = ProcessInfo.processInfo.systemUptime

            let (muted, eval, shouldEmitLevel, speechChanged, shouldTriggerBargeIn): (
                Bool, VoiceActivityDetector.Evaluation?, Bool, Bool?, Bool
            ) = sharedState.lock.withLock {
                if sharedState.isMuted {
                    return (true, nil, false, nil, false)
                }
                let result = sharedState.vad.process(
                    samples: samples,
                    sampleRate: sampleRate,
                    isAgentSpeaking: sharedState.isAgentSpeaking
                )
                let emitLevel = (now - sharedState.lastLevelDispatchUptime) >= 0.05
                if emitLevel {
                    sharedState.lastLevelDispatchUptime = now
                }
                var speechDelta: Bool?
                if result.isSpeechFrame != sharedState.lastSpeechState {
                    sharedState.lastSpeechState = result.isSpeechFrame
                    speechDelta = result.isSpeechFrame
                }
                let bargeIn = result.triggeredBargeIn && sharedState.allowAutoBargeIn
                return (false, result, emitLevel, speechDelta, bargeIn)
            }

            guard !muted else { return }
            let copiedBuffer = Self.copyPCMBuffer(buffer)

            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.generation == generation else { return }
                if let copiedBuffer {
                    self.onAudioBuffer?(copiedBuffer.buffer)
                }
                if shouldEmitLevel, let eval {
                    self.onInputLevelChanged?(eval.normalizedLevel)
                }
                if let speechChanged {
                    self.onSpeechActivityChanged?(speechChanged)
                }
                if shouldTriggerBargeIn {
                    self.onBargeInDetected?()
                }
            }
        }
    }

    private nonisolated static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> PCMBufferTransfer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let channels = Int(source.format.channelCount)
        if let srcFloat = source.floatChannelData, let dstFloat = copy.floatChannelData {
            let bytes = Int(source.frameLength) * MemoryLayout<Float>.size
            for ch in 0..<channels {
                memcpy(dstFloat[ch], srcFloat[ch], bytes)
            }
        }
        return PCMBufferTransfer(buffer: copy)
    }

    // MARK: - CoreAudio Route Detection

    private func refreshCurrentRoute() {
        let detected = Self.detectCoreAudioOutputRoute()
        if detected != currentRoute {
            currentRoute = detected
            onRouteChanged?(detected)
        }
    }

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
            if transportType == kAudioDeviceTransportTypeBluetooth
                || transportType == kAudioDeviceTransportTypeBluetoothLE {
                return .bluetooth
            }
            if transportType == kAudioDeviceTransportTypeUSB {
                return .headphones
            }
        }

        // Check wired headphone jack source on built-in output.
        var dataSource: UInt32 = 0
        var sourceSize = UInt32(MemoryLayout<UInt32>.size)
        var sourceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &sourceAddress, 0, nil, &sourceSize, &dataSource) == noErr {
            let headphonesFourCC: UInt32 = 0x6864706E // 'hdpn'
            if dataSource == headphonesFourCC {
                return .headphones
            }
        }
        return .speaker
    }

    // MARK: - In-Memory Chimes

    nonisolated static func makeReadyCueWAV() -> Data {
        let sampleRate = 16_000
        let duration = 0.18
        let frameCount = Int(Double(sampleRate) * duration)
        var pcm: [Int16] = []
        pcm.reserveCapacity(frameCount)
        let splitFrame = Int(Double(sampleRate) * 0.085)
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let freq: Double = i < splitFrame ? 587.33 : 880.0
            let localProgress = i < splitFrame
                ? Double(i) / Double(max(1, splitFrame))
                : Double(i - splitFrame) / Double(max(1, frameCount - splitFrame))
            let envelope = sin(.pi * localProgress) * exp(-2.2 * localProgress)
            let sample = sin(2.0 * .pi * freq * t) * envelope * 0.30
            pcm.append(Int16(max(-32767, min(32767, sample * 32767.0))))
        }
        return WAVAudioEncoder.encodeMono16BitPCM(samples: pcm, sampleRate: sampleRate)
    }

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
