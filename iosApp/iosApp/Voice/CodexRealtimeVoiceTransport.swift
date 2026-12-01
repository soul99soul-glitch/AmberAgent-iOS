import AVFoundation
import Foundation
import WebRTC

// MARK: - Testable WebRTC Peer Engine Seam

struct CodexRealtimeAudioLevels: Equatable, Sendable {
    let inputLevel: Float
    let outputLevel: Float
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
    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String
    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome
    func cancelActiveDelegation()
}

extension CodexRealtimeDelegationExecuting {
    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        let text = try await executeDelegation(prompt: prompt, onStatus: onStatus)
        return CodexRealtimeDelegationOutcome(text: text, producedVisibleTimelineReply: false)
    }
}

/// Bridges `delegation.created` back into Amber's live `ChatViewModel` / Mac / Cloud pipeline
/// by reusing `CascadedVoiceCallTransport` with hidden delegation triggers and voice-bubble isolation.
@MainActor
final class AmberMainBrainDelegationExecutor: CodexRealtimeDelegationExecuting {
    private let cascadedTransport: CascadedVoiceCallTransport
    private let localHangupForRemoteHost: (() -> String)?
    private var activeContinuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?
    private var submissionTask: Task<Void, Never>?
    private var requestID: UUID?
    private var accumulatedText = ""
    private var statusHandler: (@MainActor (String?) -> Void)?

    init(
        viewModel: ChatViewModel,
        executionTarget: AmberComposerExecutionTarget,
        isCloudMainDialogueActive: Bool,
        localHangupForRemoteHost: (() -> String)? = nil
    ) {
        self.localHangupForRemoteHost = localHangupForRemoteHost
        self.cascadedTransport = CascadedVoiceCallTransport(
            viewModel: viewModel,
            executionTarget: executionTarget,
            isCloudMainDialogueActive: isCloudMainDialogueActive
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
                            producedVisibleTimelineReply: !final.isEmpty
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
    private static let configureWebRTCAudioDefaults: Void = {
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = AVAudioSession.Mode.voiceChat.rawValue
        audio.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
        RTCAudioSessionConfiguration.setWebRTC(audio)
    }()

    private static let defaultFactory: RTCPeerConnectionFactory = {
        _ = configureWebRTCAudioDefaults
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
            // WebRTC reactivates the existing session after interruptions and media resets.
            // setActive(true) here would acquire a second counted activation on every recovery.
            guard RTCAudioSession.sharedInstance().isActive else {
                throw CodexRealtimeError.webRTCFailure("系统音频尚未恢复")
            }
        }
        self.interruptionRetryDelayNanoseconds = interruptionRetryDelayNanoseconds
    }

    func connect(
        direct: Bool,
        exchangeOffer: @escaping (_ offerSDP: String) async throws -> String
    ) async throws {
        close()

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
                self?.onConnectionLost?(reason)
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
            let lease = AudioSessionLease()
            audioLease = lease
            try await Self.activateAudioSessionAsync(preferSpeaker: preferSpeaker, lease: lease)
            guard self.peer === peer else { throw CancellationError() }
            isAudioInterrupted = false
            installAudioSessionObservers()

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

            let answerSDP = try await exchangeOffer(offerSDP)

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
    }

    func currentAudioRoute() -> VoiceAudioRoute {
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
    }

    func pollAudioLevels() async -> CodexRealtimeAudioLevels {
        guard let peer else {
            return CodexRealtimeAudioLevels(inputLevel: 0, outputLevel: 0)
        }
        return await withCheckedContinuation { cont in
            peer.statistics { report in
                var inputLevel: Float = 0
                var outputLevel: Float = 0
                for stat in report.statistics.values where (stat.values["kind"] as? String) == "audio" {
                    let level = (stat.values["audioLevel"] as? NSNumber)?.floatValue ?? 0
                    if stat.type == "media-source" {
                        inputLevel = max(inputLevel, min(1.0, level * 2.5))
                    } else if stat.type == "inbound-rtp" {
                        outputLevel = max(outputLevel, min(1.0, level * 2.5))
                    }
                }
                cont.resume(returning: CodexRealtimeAudioLevels(inputLevel: inputLevel, outputLevel: outputLevel))
            }
        }
    }

    func close() {
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        isAudioInterrupted = false
        removeObservers()
        bridge?.markClosing()
        bridge = nil
        peer?.close()
        peer = nil
        if let lease = audioLease {
            audioLease = nil
            Self.deactivateAudioSessionAsync(lease)
        }
    }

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

/// Scheme B full-duplex `VoiceCallTransport` connecting directly to ChatGPT subscription
/// Codex Realtime v3 (`gpt-live-1-codex`) over WebRTC + Sideband WebSocket, with automatic
/// direct-mode retry bypassing VPN/loopback adapters and live Amber main-brain delegation.
@MainActor
final class CodexRealtimeVoiceTransport: VoiceCallTransport {
    let transportName = "codex-realtime-v3-webrtc"
    let handlesFullDuplexAudio = true

    private let signalingClient: CodexRealtimeSignalingClient
    private let peerEngine: any CodexRealtimePeerConnectionEngine
    private let delegationExecutor: any CodexRealtimeDelegationExecuting
    private let voice: CodexRealtimeVoice
    private let instructions: String
    private let initialItems: [CodexRealtimeInitialItem]

    private var callbacks: VoiceCallTransportCallbacks?
    private var isStopped = false
    private var activeDelegationTask: Task<Void, Never>?
    private var finishedTurns: Set<String> = []
    private var assistantTranscripts: [String: String] = [:]
    private var acknowledgementIDs: Set<String> = []
    private var activeDelegationItemId: String?
    private var audioLevelPollTask: Task<Void, Never>?
    private var didReportDisconnect = false

    init(
        signalingClient: CodexRealtimeSignalingClient,
        peerEngine: any CodexRealtimePeerConnectionEngine = WebRTCPeerConnectionEngine(),
        delegationExecutor: any CodexRealtimeDelegationExecuting,
        voice: CodexRealtimeVoice = .cove,
        instructions: String,
        initialItems: [CodexRealtimeInitialItem] = []
    ) {
        self.signalingClient = signalingClient
        self.peerEngine = peerEngine
        self.delegationExecutor = delegationExecutor
        self.voice = voice
        self.instructions = instructions
        self.initialItems = initialItems
    }

    func attach(callbacks: VoiceCallTransportCallbacks) {
        self.callbacks = callbacks
    }

    func start() async throws {
        isStopped = false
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
            stop()
            throw CancellationError()
        } catch let error as CodexRealtimeError where error.shouldRetryDirectWebRTC
            && VoiceCallReconnectPolicy.isRecoverable(error: error) && !isStopped && !Task.isCancelled {
            // Poki proxy/VPN penetration pattern: retry once with VPN & loopback adapters ignored.
            callbacks?.onStatusChanged("正在切换直连通道重试…", false)
            await signalingClient.disconnectSideband(sendCloseFrame: false)
            guard !isStopped, !Task.isCancelled else { throw CancellationError() }
            peerEngine.close()
            do {
                try await connectAttempt(direct: true)
            } catch {
                stop()
                throw error
            }
        } catch {
            stop()
            throw error
        }

        guard !isStopped, !Task.isCancelled else {
            stop()
            throw CancellationError()
        }
        callbacks?.onStatusChanged(nil, false)
        callbacks?.onAudioRouteChanged?(peerEngine.currentAudioRoute())
        startAudioLevelPolling()
    }

    func submitUserUtterance(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isStopped, !trimmed.isEmpty else { return }
        try await signalingClient.sendSessionContextAppend(text: trimmed)
    }

    func setInputMuted(_ muted: Bool) {
        peerEngine.setInputMuted(muted)
    }

    func setRemoteVolume(_ value: Double) {
        peerEngine.setRemoteVolume(value)
    }

    func toggleSpeakerRoute() {
        peerEngine.toggleSpeakerRoute()
    }

    func cancelCurrentTurn() {
        let cancelledItemId = activeDelegationItemId
        activeDelegationTask?.cancel()
        activeDelegationTask = nil
        activeDelegationItemId = nil
        delegationExecutor.cancelActiveDelegation()
        if let cancelledItemId {
            callbacks?.onDelegationFinished?(cancelledItemId, false)
        }
        callbacks?.onStatusChanged(nil, false)
        if !isStopped && cancelledItemId != nil {
            callbacks?.onRealtimePhaseChanged?(.listening)
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        audioLevelPollTask?.cancel()
        audioLevelPollTask = nil
        cancelCurrentTurn()
        peerEngine.onConnectionLost = nil
        peerEngine.onRouteChanged = nil
        peerEngine.onAudioInterruptionChanged = nil
        peerEngine.close()
        let client = signalingClient
        let disconnected = didReportDisconnect
        Task {
            if disconnected {
                await client.disconnectSideband(sendCloseFrame: false)
            } else {
                await client.closeGracefully()
            }
        }
        callbacks = nil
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

        try await signalingClient.attachSideband(
            callId: call.callId,
            sessionId: call.sessionId,
            credentials: call.credentials,
            onEvent: { [weak self] event in
                self?.handleServerEvent(event)
            },
            onDisconnect: { [weak self] reason in
                self?.handleUnexpectedDisconnect(reason)
            }
        )
        if isStopped || Task.isCancelled {
            await signalingClient.disconnectSideband()
            throw CancellationError()
        }
    }

    // MARK: - Frameless Bidi Event Dispatch

    private func handleServerEvent(_ event: CodexRealtimeServerEvent) {
        guard !isStopped else { return }

        switch event {
        case .sessionStarted, .sessionUpdated:
            callbacks?.onStatusChanged(nil, false)
            if activeDelegationTask == nil {
                callbacks?.onRealtimePhaseChanged?(.listening)
            }

        case .inputTranscriptAdded(let id, let text):
            guard !text.isEmpty else { return }
            callbacks?.onUserTranscriptDelta?(id, text)

        case .outputTranscriptAdded(let id, let text):
            guard !text.isEmpty else { return }
            let key = id ?? ""
            assistantTranscripts[key, default: ""].append(text)
            if activeDelegationItemId != nil { acknowledgementIDs.insert(key) }
            if let onDelta = callbacks?.onAssistantTranscriptDelta {
                onDelta(text, acknowledgementIDs.contains(key))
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
                let key = id ?? ""
                let matchedBuffered = assistantTranscripts.removeValue(forKey: key)
                let buffered: String
                let wasAcknowledgement: Bool
                if let matchedBuffered {
                    buffered = matchedBuffered
                    wasAcknowledgement = acknowledgementIDs.remove(key) != nil
                } else {
                    buffered = assistantTranscripts.values.joined()
                    wasAcknowledgement = !acknowledgementIDs.isEmpty
                        && !assistantTranscripts.isEmpty
                        && assistantTranscripts.keys.allSatisfy { acknowledgementIDs.contains($0) }
                    assistantTranscripts.removeAll()
                    acknowledgementIDs.removeAll()
                }
                if let completed = callbacks?.onAssistantTranscriptCompleted {
                    completed(trimmed.isEmpty ? buffered : trimmed, wasAcknowledgement)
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
            callbacks?.onAssistantTurnFailed(localized)

        case .unknown:
            break
        }
    }

    private func handleDelegationCreated(itemId: String, prompt: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty, activeDelegationItemId != itemId else { return }

        let previousItemId = activeDelegationItemId
        activeDelegationTask?.cancel()
        delegationExecutor.cancelActiveDelegation()
        if let previousItemId {
            callbacks?.onDelegationFinished?(previousItemId, false)
        }
        activeDelegationItemId = itemId
        acknowledgementIDs.formUnion(assistantTranscripts.keys)

        callbacks?.onDelegationStarted?(itemId)
        callbacks?.onStatusChanged("正在由 Amber 主脑处理任务…", true)
        callbacks?.onRealtimePhaseChanged?(.acting)

        activeDelegationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.activeDelegationItemId == itemId else { return }
            do {
                let outcome = try await self.delegationExecutor.executeDelegationWithOutcome(
                    itemId: itemId,
                    prompt: trimmedPrompt
                ) { [weak self] status in
                    guard let self, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                    self.callbacks?.onStatusChanged(status ?? "正在由 Amber 主脑处理任务…", true)
                }
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                let cleanResult = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let payloadText = cleanResult.isEmpty ? "主脑已完成执行，但没有返回额外文本。" : cleanResult
                var delivered = false
                do {
                    try await self.signalingClient.sendDelegationContextAppend(delegationItemId: itemId, text: payloadText)
                    delivered = true
                } catch {
                    guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                    self.callbacks?.onAssistantTurnFailed("主脑已处理，语音结果回传失败，请查看文字记录。")
                }
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                self.callbacks?.onDelegationFinished?(itemId, delivered && outcome.producedVisibleTimelineReply)
            } catch {
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                let reason = CodexRealtimeErrorLocalizer.localizeServerError(code: nil, rawMessage: error.localizedDescription)
                self.callbacks?.onAssistantTurnFailed(reason)
                try? await self.signalingClient.sendDelegationContextAppend(
                    delegationItemId: itemId,
                    text: "后台任务未能完成：\(reason)。请简短如实告诉用户。"
                )
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                self.callbacks?.onDelegationFinished?(itemId, false)
            }
            self.activeDelegationItemId = nil
            self.activeDelegationTask = nil
            self.callbacks?.onStatusChanged(nil, false)
            self.callbacks?.onRealtimePhaseChanged?(.listening)
        }
    }

    private func handleUnexpectedDisconnect(_ reason: String, isRecoverable: Bool = true) {
        guard !isStopped, !didReportDisconnect else { return }
        didReportDisconnect = true
        let onUnexpected = callbacks?.onUnexpectedDisconnect
        let onClosed = callbacks?.onConnectionClosed
        defer { stop() }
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
                self.callbacks?.onAudioLevelsChanged?(levels.inputLevel, levels.outputLevel)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }
}
