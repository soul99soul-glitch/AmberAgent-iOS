import AVFoundation
import Foundation
import WebRTC

// MARK: - Testable WebRTC Peer Engine Seam

struct CodexRealtimeAudioLevels: Equatable, Sendable {
    let inputLevel: Float
    let outputLevel: Float
    var emittedSamples: Int = 0
    var receivedSamples: Int = 0
}

@MainActor
protocol CodexRealtimePeerConnectionEngine: AnyObject {
    var onConnectionLost: ((String) -> Void)? { get set }
    var onRouteChanged: ((VoiceAudioRoute) -> Void)? { get set }
    var onAudioInterruptionChanged: ((Bool) -> Void)? { get set }

    func connect(
        direct: Bool,
        exchangeOffer: @escaping (_ offerSDP: String) async throws -> String
    ) async throws
    func setInputMuted(_ muted: Bool)
    func setRemoteVolume(_ value: Double)
    func toggleSpeakerRoute()
    func currentAudioRoute() -> VoiceAudioRoute
    func pollAudioLevels() async -> CodexRealtimeAudioLevels
    func close()
}

extension CodexRealtimePeerConnectionEngine {
    var onAudioInterruptionChanged: ((Bool) -> Void)? { get { nil } set {} }
}

// MARK: - Testable Amber Delegation Seam

struct CodexRealtimeDelegationOutcome: Equatable, Sendable {
    let text: String
    let producedVisibleTimelineReply: Bool

    init(text: String, producedVisibleTimelineReply: Bool = false) {
        self.text = text
        self.producedVisibleTimelineReply = producedVisibleTimelineReply
    }
}

@MainActor
protocol CodexRealtimeDelegationExecuting: AnyObject {
    var canCancelActiveDelegation: Bool { get }
    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String
    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome
    func steerActiveDelegation(_ instruction: String) -> Bool
    func cancelActiveDelegation()
}

extension CodexRealtimeDelegationExecuting {
    var canCancelActiveDelegation: Bool { true }

    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        let text = try await executeDelegation(prompt: prompt, onStatus: onStatus)
        return CodexRealtimeDelegationOutcome(text: text, producedVisibleTimelineReply: false)
    }

    func steerActiveDelegation(_ instruction: String) -> Bool { false }
}

#if os(iOS)
/// Bridges `delegation.created` back into Amber's live `ChatViewModel` / Mac / Cloud pipeline
/// by reusing `CascadedVoiceCallTransport` with hidden delegation triggers and voice-bubble isolation.
@MainActor
final class AmberMainBrainDelegationExecutor: CodexRealtimeDelegationExecuting {
    private let cascadedTransport: CascadedVoiceCallTransport
    private let localHangupForRemoteHost: (() -> String)?
    private let onHostNotice: (@MainActor (String) -> Void)?
    private var activeContinuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?
    private var submissionTask: Task<Void, Never>?
    private var requestID: UUID?
    private var accumulatedText = ""
    private var statusHandler: (@MainActor (String?) -> Void)?
    var canCancelActiveDelegation: Bool { cascadedTransport.canCancelActiveDelegation }

    init(
        viewModel: ChatViewModel,
        executionTarget: AmberComposerExecutionTarget,
        isCloudMainDialogueActive: Bool,
        work: VoiceCallWork = VoiceCallWork(),
        hostAvailabilityProvider: (@MainActor () -> VoiceHostAvailability)? = nil,
        bindPhoneSlot: (@MainActor (ChatAsyncTaskSlot, String?) -> Void)? = nil,
        localHangupForRemoteHost: (() -> String)? = nil,
        onHostNotice: (@MainActor (String) -> Void)? = nil
    ) {
        self.localHangupForRemoteHost = localHangupForRemoteHost
        self.onHostNotice = onHostNotice
        self.cascadedTransport = CascadedVoiceCallTransport(
            viewModel: viewModel,
            executionTarget: executionTarget,
            isCloudMainDialogueActive: isCloudMainDialogueActive,
            work: work,
            bindPhoneSlot: bindPhoneSlot,
            hostAvailabilityProvider: hostAvailabilityProvider
        )
    }

    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String {
        try await executeDelegationWithOutcome(itemId: "delegation", prompt: prompt, onStatus: onStatus).text
    }

    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        try Task.checkCancellation()
        cancelActiveDelegation()
        if prompt == VoiceCallPromptPolicy.realtimeHangupCommand, let localHangupForRemoteHost {
            return .init(text: localHangupForRemoteHost(), producedVisibleTimelineReply: false)
        }
        let requestID = UUID()
        self.requestID = requestID
        defer {
            if self.requestID == requestID {
                self.requestID = nil
                submissionTask = nil
            }
        }
        accumulatedText = ""
        statusHandler = onStatus

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>) in
                self.activeContinuation = continuation
                self.cascadedTransport.attach(callbacks: VoiceCallTransportCallbacks(
                    onAssistantTextDelta: { [weak self] delta in
                        self?.accumulatedText.append(delta)
                    },
                    onAssistantTurnCompleted: { [weak self] in
                        guard let self, let cont = self.activeContinuation else { return }
                        self.activeContinuation = nil
                        self.statusHandler = nil
                        let final = stripAssistantBubbleSplitMarkers(text: self.cascadedTransport.finalLocalReply ?? self.accumulatedText)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let outcome = CodexRealtimeDelegationOutcome(
                            text: final.isEmpty ? "已完成处理。" : final,
                            producedVisibleTimelineReply: self.cascadedTransport.finalReplyIsVisible
                        )
                        cont.resume(returning: outcome)
                    },
                    onAssistantTurnFailed: { [weak self] message in
                        guard let self, let cont = self.activeContinuation else { return }
                        self.activeContinuation = nil
                        self.statusHandler = nil
                        cont.resume(throwing: CodexRealtimeError.serverError(code: "delegation_failed", message: message))
                    },
                    onStatusChanged: { [weak self] line, _ in
                        self?.statusHandler?(line)
                    },
                    onHostNotice: { [weak self] notice in
                        self?.onHostNotice?(notice)
                    }
                ))

                submissionTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled, self.requestID == requestID else { return }
                    do {
                        try await self.cascadedTransport.submitDelegationUtterance(prompt, delegationItemId: itemId)
                    } catch {
                        if self.requestID == requestID, let cont = self.activeContinuation {
                            self.activeContinuation = nil
                            self.statusHandler = nil
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.requestID == requestID { self?.cancelActiveDelegation() }
            }
        }
    }

    func steerActiveDelegation(_ instruction: String) -> Bool {
        cascadedTransport.steerActiveDelegation(instruction)
    }

    func cancelActiveDelegation() {
        requestID = nil
        submissionTask?.cancel()
        submissionTask = nil
        cascadedTransport.cancelCurrentTurn()
        statusHandler = nil
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }
}
#endif

// MARK: - Production WebRTC PeerConnection Engine (Thread-Safe Non-Isolated Delegate)

/// Dedicated non-isolated ObjC delegate bridge so WebRTC signaling/worker threads
/// never violate Swift 6 `@MainActor` executor isolation.
private final class WebRTCPeerDelegateBridge: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var localAudioTrack: RTCAudioTrack?
    private var remoteAudioTrack: RTCAudioTrack?
    private var inputMuted = false
    private var remoteVolume: Double = 1.0
    private var opened = false
    private var closing = false
    private var connectionState: RTCPeerConnectionState = .new
    private var iceConnectionState: RTCIceConnectionState = .new
    private let onLost: @Sendable (String) -> Void

    init(onLost: @escaping @Sendable (String) -> Void) {
        self.onLost = onLost
        super.init()
    }

    func attachLocalAudioTrack(_ track: RTCAudioTrack?) {
        lock.withLock {
            localAudioTrack = track
            track?.isEnabled = !inputMuted
        }
    }

    func setInputMuted(_ muted: Bool) {
        lock.withLock {
            inputMuted = muted
            localAudioTrack?.isEnabled = !muted
        }
    }

    func setRemoteVolume(_ value: Double) {
        let clamped = min(max(value, 0.0), 1.0)
        lock.withLock {
            remoteVolume = clamped
            remoteAudioTrack?.source.volume = clamped
            remoteAudioTrack?.isEnabled = clamped > 0
        }
    }

    func markOpened() {
        lock.withLock { opened = true }
    }

    func markClosing() {
        lock.withLock {
            closing = true
            localAudioTrack = nil
            remoteAudioTrack = nil
        }
    }

    func currentStates() -> (connection: RTCPeerConnectionState, ice: RTCIceConnectionState) {
        lock.withLock { (connectionState, iceConnectionState) }
    }

    private func reportLoss(_ reason: String) {
        let shouldFire = lock.withLock { () -> Bool in
            guard !closing, opened else { return false }
            closing = true
            return true
        }
        guard shouldFire else { return }
        onLost(reason)
    }

    // MARK: RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        lock.withLock { connectionState = newState }
        switch newState {
        case .failed:
            reportLoss("实时语音网络通道已中断")
        case .disconnected:
            // Give ICE a brief window to recover from a transient Wi-Fi/cellular blip.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                let stillDisconnected = self.lock.withLock {
                    !self.closing && self.connectionState == .disconnected
                }
                if stillDisconnected {
                    self.reportLoss("实时语音网络连接已断开")
                }
            }
        default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        lock.withLock { iceConnectionState = newState }
        if newState == .failed {
            reportLoss("实时语音媒体通道（ICE）失败")
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        guard let track = rtpReceiver.track as? RTCAudioTrack else { return }
        lock.withLock {
            remoteAudioTrack = track
            track.source.volume = remoteVolume
            track.isEnabled = remoteVolume > 0
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

@MainActor
final class WebRTCPeerConnectionEngine: CodexRealtimePeerConnectionEngine {
    #if os(iOS)
    private static let configureWebRTCAudioDefaults: Void = {
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = AVAudioSession.Mode.voiceChat.rawValue
        audio.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
        RTCAudioSessionConfiguration.setWebRTC(audio)
    }()
    #endif

    private static let defaultFactory: RTCPeerConnectionFactory = {
        #if os(iOS)
        _ = configureWebRTCAudioDefaults
        #endif
        return RTCPeerConnectionFactory()
    }()

    /// Direct factory skipping VPN and loopback interfaces (Poki proxy-penetration pattern).
    private static let directFactory: RTCPeerConnectionFactory = {
        _ = defaultFactory
        let direct = RTCPeerConnectionFactory()
        let options = RTCPeerConnectionFactoryOptions()
        options.ignoreVPNNetworkAdapter = true
        options.ignoreLoopbackNetworkAdapter = true
        direct.setOptions(options)
        return direct
    }()

    var onConnectionLost: ((String) -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onAudioInterruptionChanged: ((Bool) -> Void)?

    private let connectTimeoutSeconds: TimeInterval
    private let verifyAudioRecovery: @MainActor () async throws -> Void
    private let interruptionRetryDelayNanoseconds: UInt64
    private var peer: RTCPeerConnection?
    private var bridge: WebRTCPeerDelegateBridge?
    private var peerGeneration = 0
    // The shared audio queue owns the lease state, including hang-up during activation.
    private final class AudioSessionLease: @unchecked Sendable {
        enum State { case pending, active, released }
        var state = State.pending
    }

    private var audioLease: AudioSessionLease?
    private var holdsAudioSession: Bool { audioLease != nil }
    private var preferSpeaker = true
    private var inputMuted = false
    private var remoteVolume: Double = 1.0
    private var isAudioInterrupted = false
    private var interruptionRecoveryTask: Task<Void, Never>?
    private var observerTokens: [NSObjectProtocol] = []

    init(
        connectTimeoutSeconds: TimeInterval = 12.0,
        verifyAudioRecovery: (@MainActor () async throws -> Void)? = nil,
        interruptionRetryDelayNanoseconds: UInt64 = 350_000_000
    ) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.verifyAudioRecovery = verifyAudioRecovery ?? {
            #if os(iOS)
            // WebRTC reactivates the existing session after interruptions and media resets.
            // setActive(true) here would acquire a second counted activation on every recovery.
            guard RTCAudioSession.sharedInstance().isActive else {
                throw CodexRealtimeError.webRTCFailure("系统音频尚未恢复")
            }
            #endif
        }
        self.interruptionRetryDelayNanoseconds = interruptionRetryDelayNanoseconds
    }

    func connect(
        direct: Bool,
        exchangeOffer: @escaping (_ offerSDP: String) async throws -> String
    ) async throws {
        close()
        let generation = peerGeneration

        let factory = direct ? Self.directFactory : Self.defaultFactory
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = [
            RTCIceServer(urlStrings: [
                "stun:stun.l.google.com:19302",
                "stun:stun.cloudflare.com:3478"
            ])
        ]
        config.continualGatheringPolicy = .gatherContinually

        let bridge = WebRTCPeerDelegateBridge { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, self.peerGeneration == generation else { return }
                self.onConnectionLost?(reason)
            }
        }
        bridge.setInputMuted(inputMuted)
        bridge.setRemoteVolume(remoteVolume)
        self.bridge = bridge

        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: bridge) else {
            self.bridge = nil
            throw CodexRealtimeError.webRTCFailure("无法初始化 WebRTC 连接")
        }
        self.peer = peer

        do {
            #if os(iOS)
            let lease = AudioSessionLease()
            audioLease = lease
            try await Self.activateAudioSessionAsync(preferSpeaker: preferSpeaker, lease: lease)
            guard self.peer === peer else { throw CancellationError() }
            isAudioInterrupted = false
            installAudioSessionObservers()
            #endif

            let micTrack = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "amber-mic")
            bridge.attachLocalAudioTrack(micTrack)
            peer.add(micTrack, streamIds: ["amber-voice"])

            let offerSDP: String = try await withCheckedThrowingContinuation { cont in
                peer.offer(for: constraints) { sdp, error in
                    if let sdp {
                        cont.resume(returning: sdp.sdp)
                    } else {
                        let reason = error?.localizedDescription ?? "无法生成本地 SDP Offer"
                        cont.resume(throwing: CodexRealtimeError.webRTCFailure("本地 SDP Offer 生成失败：\(reason)"))
                    }
                }
            }

            let offer = RTCSessionDescription(type: .offer, sdp: offerSDP)
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                peer.setLocalDescription(offer) { error in
                    if let error {
                        cont.resume(throwing: CodexRealtimeError.webRTCFailure("本地 SDP 应用失败：\(error.localizedDescription)"))
                    } else {
                        cont.resume()
                    }
                }
            }

            guard self.peer === peer else { throw CancellationError() }
            try Task.checkCancellation()
            let answerSDP = try await exchangeOffer(offerSDP)
            guard self.peer === peer else { throw CancellationError() }

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answerSDP)) { error in
                    if let error {
                        let preview = Self.escapedSDPPreview(answerSDP)
                        cont.resume(
                            throwing: CodexRealtimeError.webRTCFailure(
                                "远端 Answer SDP 应用失败：\(error.localizedDescription)（SDP 预览：\(preview)）"
                            )
                        )
                    } else {
                        cont.resume()
                    }
                }
            }

            let deadline = Date().addingTimeInterval(connectTimeoutSeconds)
            while true {
                try Task.checkCancellation()
                let states = bridge.currentStates()
                if states.connection == .connected || states.ice == .connected || states.ice == .completed {
                    break
                }
                if states.connection == .failed || states.ice == .failed {
                    throw CodexRealtimeError.webRTCFailure("媒体路径握手失败（ICE \(Self.describe(states.ice))）")
                }
                if Date() > deadline {
                    throw CodexRealtimeError.webRTCFailure("媒体路径建立超时（ICE \(Self.describe(states.ice))）")
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            bridge.markOpened()
            onRouteChanged?(currentAudioRoute())
        } catch {
            if self.peer === peer { close() }
            throw error
        }
    }

    func setInputMuted(_ muted: Bool) {
        inputMuted = muted
        bridge?.setInputMuted(muted)
    }

    func setRemoteVolume(_ value: Double) {
        remoteVolume = min(max(value, 0.0), 1.0)
        bridge?.setRemoteVolume(remoteVolume)
    }

    func toggleSpeakerRoute() {
        #if os(iOS)
        let route = currentAudioRoute()
        guard !route.isHeadworn else { return }
        preferSpeaker.toggle()
        let wantsSpeaker = preferSpeaker
        VoiceAudioPipeline.enqueueAudioWork { [weak self] in
            let session = RTCAudioSession.sharedInstance()
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
            if wantsSpeaker {
                options.insert(.defaultToSpeaker)
            }
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(wantsSpeaker ? .speaker : .none)
            Task { @MainActor [weak self] in
                guard let self, self.holdsAudioSession else { return }
                self.onRouteChanged?(self.currentAudioRoute())
            }
        }
        #else
        onRouteChanged?(currentAudioRoute())
        #endif
    }

    func currentAudioRoute() -> VoiceAudioRoute {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outputs.contains(where: { $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE }) {
            return .bluetooth
        }
        if outputs.contains(where: { $0.portType == .headphones || $0.portType == .usbAudio }) {
            return .headphones
        }
        if outputs.contains(where: { $0.portType == .builtInSpeaker }) {
            return .speaker
        }
        return .receiver
        #else
        return VoiceAudioPipeline.detectCoreAudioOutputRoute()
        #endif
    }

    func pollAudioLevels() async -> CodexRealtimeAudioLevels {
        guard let peer else {
            return CodexRealtimeAudioLevels(inputLevel: 0, outputLevel: 0)
        }
        return await withCheckedContinuation { cont in
            peer.statistics { report in
                var inputLevel: Float = 0
                var outputLevel: Float = 0
                var emitted = 0
                var received = 0
                for stat in report.statistics.values where (stat.values["kind"] as? String) == "audio" {
                    let level = (stat.values["audioLevel"] as? NSNumber)?.floatValue ?? 0
                    if stat.type == "media-source" {
                        inputLevel = max(inputLevel, min(1.0, level * 2.5))
                    } else if stat.type == "inbound-rtp" {
                        outputLevel = max(outputLevel, min(1.0, level * 2.5))
                        if let played = stat.values["jitterBufferEmittedCount"] as? NSNumber,
                           let total = stat.values["totalSamplesReceived"] as? NSNumber {
                            emitted += played.intValue
                            received += total.intValue
                        }
                    }
                }
                cont.resume(returning: CodexRealtimeAudioLevels(
                    inputLevel: inputLevel, outputLevel: outputLevel,
                    emittedSamples: emitted, receivedSamples: received
                ))
            }
        }
    }

    func close() {
        peerGeneration &+= 1
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        isAudioInterrupted = false
        removeObservers()
        bridge?.markClosing()
        bridge = nil
        peer?.close()
        peer = nil
        #if os(iOS)
        if let lease = audioLease {
            audioLease = nil
            Self.deactivateAudioSessionAsync(lease)
        }
        #endif
    }

    #if os(iOS)
    // MARK: - Audio Session Helpers

    private static func activateAudioSessionAsync(preferSpeaker: Bool, lease: AudioSessionLease) async throws {
        _ = configureWebRTCAudioDefaults
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            VoiceAudioPipeline.enqueueAudioWork {
                do {
                    guard lease.state == .pending else { throw CancellationError() }
                    try Self.activateAudioSessionOnWorkQueue(preferSpeaker: preferSpeaker)
                    lease.state = .active
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func activateAudioSessionOnWorkQueue(preferSpeaker: Bool) throws {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
        if preferSpeaker {
            options.insert(.defaultToSpeaker)
        }
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = options
        do {
            try rtcSession.setConfiguration(config)
        } catch {
            try rtcSession.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        }
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
        try rtcSession.setActive(true)
        try? rtcSession.setPreferredInputNumberOfChannels(1)
        BackgroundAudioKeepAlive.recordMediaSessionActivation()
    }

    private static func deactivateAudioSessionAsync(_ lease: AudioSessionLease) {
        VoiceAudioPipeline.enqueueAudioWork {
            let wasActive = lease.state == .active
            lease.state = .released
            guard wasActive else { return }
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.lockForConfiguration()
            defer { rtcSession.unlockForConfiguration() }
            try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(false)
            try? rtcSession.setActive(false)
        }
    }

    /// Exposed internally so unit tests can exercise transient interruption vs unrecoverable reactivation.
    func handleAudioSessionInterruption(type: AVAudioSession.InterruptionType, forceActiveForTesting: Bool = false) {
        guard holdsAudioSession || forceActiveForTesting else { return }
        switch type {
        case .began:
            isAudioInterrupted = true
            interruptionRecoveryTask?.cancel()
            interruptionRecoveryTask = nil
            onAudioInterruptionChanged?(true)
        case .ended:
            guard isAudioInterrupted else { return }
            isAudioInterrupted = false
            scheduleAudioSessionRecovery(
                reasonOnFailure: "系统音频中断后未能恢复，请重试。",
                forceActiveForTesting: forceActiveForTesting
            )
        @unknown default:
            break
        }
    }

    private func scheduleAudioSessionRecovery(reasonOnFailure: String, forceActiveForTesting: Bool = false) {
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var recovered = false
            for attempt in 0..<2 {
                if attempt > 0, self.interruptionRetryDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: self.interruptionRetryDelayNanoseconds)
                }
                guard !Task.isCancelled, (self.holdsAudioSession || forceActiveForTesting), !self.isAudioInterrupted else {
                    return
                }
                do {
                    try await self.verifyAudioRecovery()
                    recovered = true
                    break
                } catch {
                    continue
                }
            }
            guard !Task.isCancelled, (self.holdsAudioSession || forceActiveForTesting), !self.isAudioInterrupted else {
                return
            }
            self.interruptionRecoveryTask = nil
            if recovered {
                self.onAudioInterruptionChanged?(false)
                self.onRouteChanged?(self.currentAudioRoute())
            } else {
                self.onConnectionLost?(reasonOnFailure)
            }
        }
    }

    private func installAudioSessionObservers() {
        guard observerTokens.isEmpty else { return }
        let center = NotificationCenter.default
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.onRouteChanged?(self.currentAudioRoute())
                }
            }
        )
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor [weak self] in
                    guard let self, let rawType,
                          let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                    self.handleAudioSessionInterruption(type: type)
                }
            }
        )
        observerTokens.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.holdsAudioSession, !self.isAudioInterrupted else { return }
                    self.onAudioInterruptionChanged?(true)
                    self.scheduleAudioSessionRecovery(reasonOnFailure: "系统音频服务已重置，请重试。")
                }
            }
        )
    }

    private func removeObservers() {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        observerTokens.removeAll()
    }
    #else
    private func removeObservers() {}
    #endif

    nonisolated static func escapedSDPPreview(_ sdp: String, maxLength: Int = 60) -> String {
        let prefix = String(sdp.prefix(max(0, maxLength)))
        return prefix
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    private static func describe(_ state: RTCIceConnectionState) -> String {
        switch state {
        case .new: "new"
        case .checking: "checking"
        case .connected: "connected"
        case .completed: "completed"
        case .failed: "failed"
        case .disconnected: "disconnected"
        case .closed: "closed"
        default: "unknown"
        }
    }
}

// MARK: - CodexRealtimeVoiceTransport (VoiceCallTransport Adapter)

#if os(iOS)
extension CodexRealtimeVoiceTransport: RealtimeReconnectableVoiceTransport {}
#endif

/// Snapshot of resolved prompt/context inputs used when constructing a realtime transport
/// (for both initial connection and automatic reconnects).
struct RealtimeVoiceTransportBuildContext: Equatable, Sendable {
    let instructions: String
    let initialItems: [CodexRealtimeInitialItem]
    let voice: CodexRealtimeVoice
    let isReconnect: Bool
}

@MainActor
protocol RealtimeReconnectableVoiceTransport: VoiceCallTransport {
    var activeDelegationPrompt: String? { get }
    func prepareToReconnect(with context: RealtimeVoiceTransportBuildContext)
}

/// Scheme B full-duplex `VoiceCallTransport` connecting directly to ChatGPT subscription
/// Codex Realtime v3 (`gpt-live-1.2-codex`) over WebRTC + Sideband WebSocket, with automatic
/// direct-mode retry bypassing VPN/loopback adapters and live Amber main-brain delegation.
@MainActor
final class CodexRealtimeVoiceTransport: VoiceCallTransport {
    let transportName = "codex-realtime-v3-webrtc"
    let handlesFullDuplexAudio = true

    private let signalingClient: CodexRealtimeSignalingClient
    private let peerEngine: any CodexRealtimePeerConnectionEngine
    private let delegationExecutor: any CodexRealtimeDelegationExecuting
    private var voice: CodexRealtimeVoice
    private var instructions: String
    private var initialItems: [CodexRealtimeInitialItem]

    private var callbacks: VoiceCallTransportCallbacks?
    private var isStopped = false
    private var isReconnecting = false
    private var sidebandGeneration = 0
    private var reconnectDisconnectTask: Task<Void, Never>?
    private var activeDelegationTask: Task<Void, Never>?
    private var pendingDelegationResult: Result<CodexRealtimeDelegationOutcome, Error>?
    private var delegationDeliveryTask: Task<Void, Never>?
    private var delegationNeedsSessionContext = false
    private var finishedTurns: Set<String> = []
    private var seenDelegationItemIds: Set<String> = []
    private var assistantTurnIDs = RealtimeAssistantTurnIDs()
    private var remoteVolume: Double = 1
    private var playbackInterrupted = false
    private var activeDelegationItemId: String?
    private(set) var activeDelegationPrompt: String?
    #if os(iOS)
    private var milestoneThrottle: VoiceMilestoneThrottle
    private let milestoneClock: () -> Date
    #endif
    private var milestoneSendTask: Task<Void, Never>?
    private var audioLevelPollTask: Task<Void, Never>?
    private var didReportDisconnect = false

    var hasActiveDelegation: Bool {
        activeDelegationItemId != nil && activeDelegationTask != nil
    }

    var canCancelActiveDelegation: Bool { delegationExecutor.canCancelActiveDelegation }

    init(
        signalingClient: CodexRealtimeSignalingClient,
        peerEngine: any CodexRealtimePeerConnectionEngine = WebRTCPeerConnectionEngine(),
        delegationExecutor: any CodexRealtimeDelegationExecuting,
        voice: CodexRealtimeVoice = .cove,
        instructions: String,
        initialItems: [CodexRealtimeInitialItem] = [],
        milestoneMinIntervalSeconds: TimeInterval = 6.0,
        milestoneClock: @escaping () -> Date = Date.init
    ) {
        self.signalingClient = signalingClient
        self.peerEngine = peerEngine
        self.delegationExecutor = delegationExecutor
        self.voice = voice
        self.instructions = instructions
        self.initialItems = initialItems
        #if os(iOS)
        self.milestoneThrottle = VoiceMilestoneThrottle(minIntervalSeconds: milestoneMinIntervalSeconds)
        self.milestoneClock = milestoneClock
        #else
        _ = milestoneMinIntervalSeconds
        _ = milestoneClock
        #endif
    }

    private static func isRecoverableDirectRetry(_ error: CodexRealtimeError) -> Bool {
        #if os(iOS)
        VoiceCallReconnectPolicy.isRecoverable(error: error)
        #else
        true
        #endif
    }

    func attach(callbacks: VoiceCallTransportCallbacks) {
        self.callbacks = callbacks
    }

    #if os(iOS)
    func prepareToReconnect(with context: RealtimeVoiceTransportBuildContext) {
        voice = context.voice
        instructions = context.instructions
        initialItems = context.initialItems
    }
    #endif

    func start() async throws {
        await reconnectDisconnectTask?.value
        reconnectDisconnectTask = nil
        guard !isStopped, !Task.isCancelled else { throw CancellationError() }
        didReportDisconnect = false

        peerEngine.onRouteChanged = { [weak self] route in
            self?.callbacks?.onAudioRouteChanged?(route)
        }
        peerEngine.onAudioInterruptionChanged = { [weak self] interrupted in
            guard let self, !self.isStopped else { return }
            if interrupted {
                self.callbacks?.onStatusChanged("音频暂时中断，等待恢复…", false)
            } else if self.activeDelegationTask == nil {
                self.callbacks?.onStatusChanged(nil, false)
            }
        }
        peerEngine.onConnectionLost = { [weak self] reason in
            self?.handleUnexpectedDisconnect(reason)
        }

        do {
            try await connectAttempt(direct: false)
        } catch is CancellationError {
            if !isReconnecting { stop() }
            throw CancellationError()
        } catch let error as CodexRealtimeError where error.shouldRetryDirectWebRTC
            && Self.isRecoverableDirectRetry(error) && !isStopped && !Task.isCancelled {
            // Poki proxy/VPN penetration pattern: retry once with VPN & loopback adapters ignored.
            callbacks?.onStatusChanged("正在切换直连通道重试…", false)
            await signalingClient.disconnectSideband(sendCloseFrame: false)
            guard !isStopped, !Task.isCancelled else { throw CancellationError() }
            peerEngine.close()
            do {
                try await connectAttempt(direct: true)
            } catch {
                if !isReconnecting { stop() }
                throw error
            }
        } catch {
            if !isReconnecting { stop() }
            throw error
        }

        guard !isStopped, !Task.isCancelled, !didReportDisconnect else {
            if !isReconnecting { stop() }
            throw CancellationError()
        }
        isReconnecting = false
        if !hasActiveDelegation { callbacks?.onStatusChanged(nil, false) }
        callbacks?.onAudioRouteChanged?(peerEngine.currentAudioRoute())
        startAudioLevelPolling()
        deliverPendingDelegationResult()
    }

    func submitUserUtterance(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isStopped, !isReconnecting, !trimmed.isEmpty else { return }
        try await signalingClient.sendSessionContextAppend(text: trimmed)
    }

    func sendProactive(_ text: String) async throws {
        guard !isStopped, !isReconnecting else { throw CodexRealtimeError.sidebandNotConnected }
        try await signalingClient.sendProactive(text)
    }

    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel? = nil) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isStopped, !isReconnecting, !trimmed.isEmpty else { throw CodexRealtimeError.sidebandNotConnected }
        try await signalingClient.sendSessionContextAppend(text: trimmed, channel: channel)
    }

    func steerActiveDelegation(_ instruction: String) -> Bool {
        guard hasActiveDelegation else { return false }
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if delegationExecutor.steerActiveDelegation(trimmed) {
            if let existing = activeDelegationPrompt, !existing.isEmpty {
                activeDelegationPrompt = "\(existing)\n（补充要求：\(trimmed)）"
            }
            return true
        }
        return false
    }

    func setInputMuted(_ muted: Bool) {
        peerEngine.setInputMuted(muted)
    }

    func setRemoteVolume(_ value: Double) {
        remoteVolume = value
        if !playbackInterrupted { peerEngine.setRemoteVolume(value) }
    }

    func interruptPlayback() {
        playbackInterrupted = true
        peerEngine.setRemoteVolume(0)
    }

    private func resumePlaybackIfInterrupted() {
        guard playbackInterrupted else { return }
        playbackInterrupted = false
        peerEngine.setRemoteVolume(remoteVolume)
    }

    func toggleSpeakerRoute() {
        peerEngine.toggleSpeakerRoute()
    }

    func cancelCurrentTurn() {
        let cancelledItemId = activeDelegationItemId
        activeDelegationTask?.cancel()
        activeDelegationTask = nil
        delegationDeliveryTask?.cancel()
        delegationDeliveryTask = nil
        pendingDelegationResult = nil
        delegationNeedsSessionContext = false
        milestoneSendTask?.cancel()
        milestoneSendTask = nil
        activeDelegationItemId = nil
        activeDelegationPrompt = nil
        #if os(iOS)
        milestoneThrottle.reset()
        #endif
        delegationExecutor.cancelActiveDelegation()
        if let cancelledItemId {
            callbacks?.onDelegationFinished?(cancelledItemId, false)
        }
        callbacks?.onStatusChanged(nil, false)
        if !isStopped && cancelledItemId != nil {
            callbacks?.onRealtimePhaseChanged?(.listening)
        }
    }

    func stopForReconnect() {
        guard !isStopped else { return }
        isReconnecting = true
        sidebandGeneration &+= 1
        delegationNeedsSessionContext = hasActiveDelegation
        delegationDeliveryTask?.cancel()
        delegationDeliveryTask = nil
        milestoneSendTask?.cancel()
        milestoneSendTask = nil
        finishedTurns.removeAll()
        seenDelegationItemIds.removeAll()
        assistantTurnIDs = RealtimeAssistantTurnIDs()
        disconnectPeer()
        resumePlaybackIfInterrupted()
        let previousDisconnect = reconnectDisconnectTask
        reconnectDisconnectTask = Task { [client = signalingClient] in
            await previousDisconnect?.value
            await client.disconnectSideband(sendCloseFrame: false)
        }
        callbacks = nil
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        cancelCurrentTurn()
        disconnectPeer()
        let detached = didReportDisconnect || isReconnecting
        let previousDisconnect = reconnectDisconnectTask
        Task { [client = signalingClient] in
            await previousDisconnect?.value
            if detached {
                await client.disconnectSideband(sendCloseFrame: false)
            } else {
                await client.closeGracefully()
            }
        }
        callbacks = nil
    }

    private func disconnectPeer() {
        audioLevelPollTask?.cancel()
        audioLevelPollTask = nil
        peerEngine.onConnectionLost = nil
        peerEngine.onRouteChanged = nil
        peerEngine.onAudioInterruptionChanged = nil
        peerEngine.close()
    }

    // MARK: - Connection Attempt

    private func connectAttempt(direct: Bool) async throws {
        var createdCall: CodexRealtimeCallCreationResult?

        try await peerEngine.connect(direct: direct) { [signalingClient, voice, instructions, initialItems] offerSDP in
            let result = try await signalingClient.createCall(
                offerSDP: offerSDP,
                voice: voice,
                instructions: instructions,
                initialItems: initialItems
            )
            createdCall = result
            return result.answerSDP
        }

        guard !isStopped, !Task.isCancelled else {
            throw CancellationError()
        }
        guard let call = createdCall else {
            throw CodexRealtimeError.invalidAnswerSDP
        }

        let generation = sidebandGeneration
        try await signalingClient.attachSideband(
            callId: call.callId,
            sessionId: call.sessionId,
            credentials: call.credentials,
            onEvent: { [weak self] event in
                guard let self, self.sidebandGeneration == generation else { return }
                self.handleServerEvent(event)
            },
            onDisconnect: { [weak self] reason in
                guard let self, self.sidebandGeneration == generation else { return }
                self.handleUnexpectedDisconnect(reason)
            }
        )
        if isStopped || Task.isCancelled {
            await signalingClient.disconnectSideband()
            throw CancellationError()
        }
    }

    // MARK: - Frameless Bidi Event Dispatch

    private func handleServerEvent(_ event: CodexRealtimeServerEvent) {
        guard !isStopped, !didReportDisconnect else { return }

        switch event {
        case .sessionStarted, .sessionUpdated:
            if !hasActiveDelegation {
                callbacks?.onStatusChanged(nil, false)
                callbacks?.onRealtimePhaseChanged?(.listening)
            }

        case .inputTranscriptAdded(let id, let text):
            guard !text.isEmpty else { return }
            callbacks?.onUserTranscriptDelta?(id, text)

        case .outputTranscriptAdded(let id, let text):
            guard !playbackInterrupted, !text.isEmpty else { return }
            let acknowledgement = assistantTurnIDs.receive(id, delegating: activeDelegationItemId != nil)
            if let onDelta = callbacks?.onAssistantTranscriptDelta {
                onDelta(text, acknowledgement)
            } else {
                callbacks?.onAssistantTextDelta(text)
            }

        case .turnDone(let role, let transcript, let id):
            if let id, !finishedTurns.insert(role.rawValue + ":" + id).inserted { return }
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            switch role {
            case .user:
                callbacks?.onUserTurnCompleted?(id, trimmed)
            case .assistant:
                let wasAcknowledgement = assistantTurnIDs.finish(id, delegating: activeDelegationItemId != nil)
                // The WebRTC track carries all turns. Restore only after the assistant boundary.
                let spokenTranscript = playbackInterrupted ? "" : trimmed
                resumePlaybackIfInterrupted()
                if let completed = callbacks?.onAssistantTranscriptCompleted {
                    completed(spokenTranscript, wasAcknowledgement)
                } else {
                    callbacks?.onAssistantTurnCompleted()
                }
            case .unknown:
                break
            }

        case .delegationCreated(let itemId, let target, let prompt):
            guard target == "client" else { return }
            handleDelegationCreated(itemId: itemId, prompt: prompt)

        case .error(let code, let message):
            let localized = CodexRealtimeErrorLocalizer.localizeServerError(code: code, rawMessage: message)
            #if os(iOS)
            let normalizedCode = (code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let lowered = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isUnrecoverableAccountError = normalizedCode.contains("auth")
                || !VoiceCallReconnectPolicy.isRecoverable(reason: "\(normalizedCode) \(lowered)")
            if isUnrecoverableAccountError {
                handleUnexpectedDisconnect(localized, isRecoverable: false)
                return
            }
            let isSessionDropped = normalizedCode.contains("session_expired")
                || normalizedCode.contains("session_closed")
                || normalizedCode.contains("session_not_found")
                || (lowered.contains("session") && (lowered.contains("expired") || lowered.contains("closed") || lowered.contains("not found")))
            if isSessionDropped {
                handleUnexpectedDisconnect("语音会话已断开", isRecoverable: true)
                return
            }
            #endif
            resumePlaybackIfInterrupted()
            callbacks?.onAssistantTurnFailed(localized)

        case .unknown:
            break
        }
    }

    private func handleDelegationCreated(itemId: String, prompt: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty, activeDelegationItemId != itemId,
              seenDelegationItemIds.insert(itemId).inserted else { return }

        switch VoiceCompanionRequest.parseDelegationCommand(trimmedPrompt) {
        case .set(let request):
            let result = callbacks?.setCompanion?(request)
            answerDelegation(itemId, result ?? "陪伴设置失败，当前不在通话中。")
            return
        case .invalidSet:
            answerDelegation(itemId, VoiceCompanionRequest.invalidMessage)
            return
        case .status:
            let result = callbacks?.getCompanionStatus?() ?? VoiceCallTool.result("not_in_call", ok: false)
            answerDelegation(itemId, result)
            return
        case .none:
            break
        }
        if trimmedPrompt != VoiceCallPromptPolicy.realtimeHangupCommand {
            if callbacks?.shouldSuppressDelegation?() == true {
                answerDelegation(itemId, "这句由客户端处理，请勿重复执行、推断审批结果或重复播报。", channel: .commentary)
                return
            }
            if hasActiveDelegation {
                handleInterjectionDelegation(itemId: itemId, prompt: trimmedPrompt)
                return
            }
        }
        startFreshDelegation(itemId: itemId, prompt: trimmedPrompt)
    }

    private func handleInterjectionDelegation(itemId: String, prompt: String) {
        #if os(iOS)
        switch VoiceActiveDelegationRouter.route(utterance: prompt) {
        case .cancel:
            guard canCancelActiveDelegation else {
                answerDelegation(itemId, "请告诉用户，这项远端任务可以在任务卡上停止。")
                return
            }
            cancelCurrentTurn()
            answerDelegation(itemId, "已中止刚才的任务，请简短告知用户。")
        case .steer(let instruction):
            if steerActiveDelegation(instruction) {
                answerDelegation(itemId, "已转达用户的调整「\(instruction)」。按当前角色简短接一句，回应过就不再说。")
            } else {
                answerDelegation(itemId, "这次调整没传过去，请用自己的话简短说明。")
            }
        case .sideChat:
            answerDelegation(itemId, "顺着用户刚才的话自然聊，问进度只说已知情况。别重新委派或重复回应。")
        }
        #else
        startFreshDelegation(itemId: itemId, prompt: prompt)
        #endif
    }

    private func answerDelegation(_ itemId: String, _ text: String, channel: CodexRealtimeContextAppendChannel? = nil) {
        let generation = sidebandGeneration
        Task { @MainActor [weak self] in
            guard let self, !self.isStopped, !self.isReconnecting, self.sidebandGeneration == generation else { return }
            try? await self.signalingClient.sendDelegationContextAppend(delegationItemId: itemId, text: text, channel: channel)
        }
    }

    private func startFreshDelegation(itemId: String, prompt: String) {
        if hasActiveDelegation { cancelCurrentTurn() }
        activeDelegationItemId = itemId
        activeDelegationPrompt = prompt
        #if os(iOS)
        milestoneThrottle.markTaskStarted(now: milestoneClock())
        #endif
        assistantTurnIDs.beginDelegation()

        callbacks?.onDelegationStarted?(itemId)
        callbacks?.onRealtimePhaseChanged?(.acting)
        callbacks?.onStatusChanged("正在由 Amber 主脑处理任务…", true)
        activeDelegationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<CodexRealtimeDelegationOutcome, Error>
            do {
                let outcome = try await self.delegationExecutor.executeDelegationWithOutcome(
                    itemId: itemId, prompt: prompt
                ) { [weak self] status in
                    guard let self, !self.isStopped, !self.isReconnecting, self.activeDelegationItemId == itemId else { return }
                    self.callbacks?.onStatusChanged(status ?? "正在由 Amber 主脑处理任务…", true)
                    #if os(iOS)
                    guard let milestone = self.milestoneThrottle.accept(status: status, now: self.milestoneClock()) else { return }
                    self.milestoneSendTask?.cancel()
                    self.milestoneSendTask = Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled, !self.isStopped, !self.isReconnecting, self.activeDelegationItemId == itemId else { return }
                        let text = "【后台轻进度】\(milestone)（方便时可顺口带过）"
                        if self.delegationNeedsSessionContext {
                            try? await self.signalingClient.sendSessionContextAppend(text: text, channel: .commentary)
                        } else {
                            try? await self.signalingClient.sendDelegationContextAppend(delegationItemId: itemId, text: text, channel: .commentary)
                        }
                    }
                    #endif
                }
                result = .success(outcome)
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
            self.milestoneSendTask?.cancel()
            self.milestoneSendTask = nil
            self.pendingDelegationResult = result
            self.deliverPendingDelegationResult()
        }
    }

    private func deliverPendingDelegationResult() {
        guard !isStopped, !isReconnecting, let itemId = activeDelegationItemId,
              let result = pendingDelegationResult, delegationDeliveryTask == nil else { return }
        delegationDeliveryTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.isStopped, !self.isReconnecting else { return }
            let text: String
            let visibleReply: Bool
            switch result {
            case .success(let outcome):
                let cleanResult = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                #if os(iOS)
                text = cleanResult.isEmpty ? "主脑已完成执行，但没有返回额外文本。"
                    : VoiceDualTrackFormatter.formatForRealtimeDelegation(cleanResult, producedVisibleTimelineReply: outcome.producedVisibleTimelineReply)
                #else
                text = cleanResult.isEmpty ? "主脑已完成执行，但没有返回额外文本。" : cleanResult
                #endif
                visibleReply = outcome.producedVisibleTimelineReply
            case .failure(let error):
                let reason = CodexRealtimeErrorLocalizer.localizeServerError(code: nil, rawMessage: error.localizedDescription)
                self.callbacks?.onAssistantTurnFailed(reason)
                text = "后台任务未能完成：\(reason)。请简短如实告诉用户。"
                visibleReply = false
            }
            let timedText = self.callbacks?.clockTag.map { "\($0()) \(text)" } ?? text
            var delivered = false
            do {
                if self.delegationNeedsSessionContext {
                    // The item ID belongs to the previous wire session.
                    try await self.signalingClient.sendSessionContextAppend(
                        text: "【重连前的后台任务结果，请简短告知用户】\n\(timedText)", channel: .speakable
                    )
                } else {
                    try await self.signalingClient.sendDelegationContextAppend(delegationItemId: itemId, text: timedText)
                }
                delivered = true
            } catch {
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                #if os(iOS)
                if VoiceCallReconnectPolicy.isRecoverable(error: error) {
                    self.handleUnexpectedDisconnect("实时语音控制通道已断开。")
                    return
                }
                #endif
                self.callbacks?.onAssistantTurnFailed("主脑结果回传失败，请查看文字记录。")
            }
            guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
            self.pendingDelegationResult = nil
            self.delegationDeliveryTask = nil
            self.activeDelegationItemId = nil
            self.activeDelegationPrompt = nil
            self.activeDelegationTask = nil
            self.delegationNeedsSessionContext = false
            #if os(iOS)
            self.milestoneThrottle.reset()
            #endif
            self.callbacks?.onDelegationFinished?(itemId, delivered && visibleReply)
            self.callbacks?.onStatusChanged(nil, false)
            self.callbacks?.onRealtimePhaseChanged?(.listening)
        }
    }

    private func handleUnexpectedDisconnect(_ reason: String, isRecoverable: Bool = true) {
        guard !isStopped, !didReportDisconnect else { return }
        didReportDisconnect = true
        let onUnexpected = callbacks?.onUnexpectedDisconnect
        let onClosed = callbacks?.onConnectionClosed
        defer { if !isReconnecting { stop() } }
        if let onUnexpected {
            onUnexpected(reason, isRecoverable)
        } else {
            onClosed?(reason)
        }
    }

    private func startAudioLevelPolling() {
        audioLevelPollTask?.cancel()
        audioLevelPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isStopped else { return }
                let levels = await self.peerEngine.pollAudioLevels()
                guard !Task.isCancelled, !self.isStopped else { return }
                if !self.playbackInterrupted {
                    self.callbacks?.onPlaybackProgress?(levels.emittedSamples, max(0, levels.receivedSamples - levels.emittedSamples))
                }
                self.callbacks?.onAudioLevelsChanged?(levels.inputLevel, self.playbackInterrupted ? 0 : levels.outputLevel)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }
}
