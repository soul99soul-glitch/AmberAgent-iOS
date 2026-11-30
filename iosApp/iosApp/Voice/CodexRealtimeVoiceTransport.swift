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

@MainActor
protocol CodexRealtimeDelegationExecuting: AnyObject {
    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String
    func cancelActiveDelegation()
}

/// Bridges `delegation.created` back into Amber's live `ChatViewModel` / Mac / Cloud pipeline
/// by reusing `CascadedVoiceCallTransport` (zero duplicated agent/tool orchestration).
@MainActor
final class AmberMainBrainDelegationExecutor: CodexRealtimeDelegationExecuting {
    private let cascadedTransport: CascadedVoiceCallTransport
    private var activeContinuation: CheckedContinuation<String, Error>?
    private var accumulatedText = ""
    private var statusHandler: (@MainActor (String?) -> Void)?

    init(
        viewModel: ChatViewModel,
        executionTarget: AmberComposerExecutionTarget,
        isCloudMainDialogueActive: Bool
    ) {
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
        cancelActiveDelegation()
        accumulatedText = ""
        statusHandler = onStatus

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                self.activeContinuation = continuation
                self.cascadedTransport.attach(callbacks: VoiceCallTransportCallbacks(
                    onAssistantTextDelta: { [weak self] delta in
                        self?.accumulatedText.append(delta)
                    },
                    onAssistantTurnCompleted: { [weak self] in
                        guard let self, let cont = self.activeContinuation else { return }
                        self.activeContinuation = nil
                        self.statusHandler = nil
                        let final = stripAssistantBubbleSplitMarkers(text: self.accumulatedText)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        cont.resume(returning: final.isEmpty ? "已完成处理。" : final)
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

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try await self.cascadedTransport.submitUserUtterance(prompt)
                    } catch {
                        if let cont = self.activeContinuation {
                            self.activeContinuation = nil
                            self.statusHandler = nil
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelActiveDelegation()
            }
        }
    }

    func cancelActiveDelegation() {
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
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self, weak peerConnection] in
                guard let self, let peerConnection else { return }
                let stillDisconnected = self.lock.withLock {
                    !self.closing && peerConnection.connectionState != .connected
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
        audio.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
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

    private let connectTimeoutSeconds: TimeInterval
    private var peer: RTCPeerConnection?
    private var bridge: WebRTCPeerDelegateBridge?
    private var holdsAudioSession = false
    private var preferSpeaker = true
    private var inputMuted = false
    private var remoteVolume: Double = 1.0
    private var observerTokens: [NSObjectProtocol] = []

    init(connectTimeoutSeconds: TimeInterval = 12.0) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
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
            try Self.activateAudioSession(preferSpeaker: preferSpeaker)
            holdsAudioSession = true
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
            close()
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
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
        if wantsSpeaker {
            options.insert(.defaultToSpeaker)
        }
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(wantsSpeaker ? .speaker : .none)
        onRouteChanged?(currentAudioRoute())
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
        removeObservers()
        bridge?.markClosing()
        bridge = nil
        peer?.close()
        peer = nil
        if holdsAudioSession {
            holdsAudioSession = false
            Self.deactivateAudioSession()
        }
    }

    // MARK: - Audio Session Helpers

    private static func activateAudioSession(preferSpeaker: Bool) throws {
        _ = configureWebRTCAudioDefaults
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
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

    private static func deactivateAudioSession() {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(false)
        try? rtcSession.setActive(false)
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
                          let type = AVAudioSession.InterruptionType(rawValue: rawType),
                          type == .began else { return }
                    self.onConnectionLost?("通话已被系统音频中断，请重试。")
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
        peerEngine.onConnectionLost = { [weak self] reason in
            self?.handleUnexpectedDisconnect(reason)
        }

        do {
            try await connectAttempt(direct: false)
        } catch is CancellationError {
            stop()
            throw CancellationError()
        } catch let error as CodexRealtimeError where error.shouldRetryDirectWebRTC && !isStopped {
            // Poki proxy/VPN penetration pattern: retry once with VPN & loopback adapters ignored.
            callbacks?.onStatusChanged("正在切换直连通道重试…", false)
            await signalingClient.disconnectSideband(sendCloseFrame: false)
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
        activeDelegationTask?.cancel()
        activeDelegationTask = nil
        activeDelegationItemId = nil
        delegationExecutor.cancelActiveDelegation()
        callbacks?.onStatusChanged(nil, false)
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        audioLevelPollTask?.cancel()
        audioLevelPollTask = nil
        cancelCurrentTurn()
        peerEngine.onConnectionLost = nil
        peerEngine.onRouteChanged = nil
        peerEngine.close()
        let client = signalingClient
        Task {
            await client.closeGracefully()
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
                Task { @MainActor [weak self] in
                    self?.handleServerEvent(event)
                }
            },
            onDisconnect: { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.handleUnexpectedDisconnect(reason)
                }
            }
        )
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

        case .inputTranscriptAdded(_, let text):
            guard !text.isEmpty else { return }
            callbacks?.onUserTranscriptDelta?(text)

        case .outputTranscriptAdded(_, let text):
            guard !text.isEmpty else { return }
            callbacks?.onAssistantTextDelta(text)

        case .turnDone(let role, let transcript, _):
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            switch role {
            case .user:
                callbacks?.onUserTurnCompleted?(trimmed)
            case .assistant:
                callbacks?.onAssistantTranscriptCompleted?(trimmed)
                callbacks?.onAssistantTurnCompleted()
            case .unknown:
                break
            }

        case .delegationCreated(let itemId, let target, let prompt):
            guard target == "client" else { return }
            handleDelegationCreated(itemId: itemId, prompt: prompt)

        case .error(_, let message):
            callbacks?.onAssistantTurnFailed(message)

        case .unknown:
            break
        }
    }

    private func handleDelegationCreated(itemId: String, prompt: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return }

        activeDelegationTask?.cancel()
        delegationExecutor.cancelActiveDelegation()
        activeDelegationItemId = itemId

        callbacks?.onStatusChanged("正在由 Amber 主脑处理任务…", true)
        callbacks?.onRealtimePhaseChanged?(.acting)

        activeDelegationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.delegationExecutor.executeDelegation(prompt: trimmedPrompt) { [weak self] status in
                    guard let self, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                    self.callbacks?.onStatusChanged(status ?? "正在由 Amber 主脑处理任务…", true)
                }
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                let cleanResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                let payloadText = cleanResult.isEmpty ? "主脑已完成执行，但没有返回额外文本。" : cleanResult
                try await self.signalingClient.sendDelegationContextAppend(
                    delegationItemId: itemId,
                    text: payloadText
                )
                guard !Task.isCancelled, !self.isStopped, self.activeDelegationItemId == itemId else { return }
                self.activeDelegationItemId = nil
                self.activeDelegationTask = nil
                self.callbacks?.onStatusChanged(nil, false)
            } catch is CancellationError {
                return
            } catch {
                guard !self.isStopped, self.activeDelegationItemId == itemId else { return }
                let fallbackNote = "后台任务未能完成：\(error.localizedDescription)。请简短如实告诉用户。"
                try? await self.signalingClient.sendDelegationContextAppend(
                    delegationItemId: itemId,
                    text: fallbackNote
                )
                self.activeDelegationItemId = nil
                self.activeDelegationTask = nil
                self.callbacks?.onStatusChanged(nil, false)
            }
        }
    }

    private func handleUnexpectedDisconnect(_ reason: String) {
        guard !isStopped, !didReportDisconnect else { return }
        didReportDisconnect = true
        let onClosed = callbacks?.onConnectionClosed
        stop()
        onClosed?(reason)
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
