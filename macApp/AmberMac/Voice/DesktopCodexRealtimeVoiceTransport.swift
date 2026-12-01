import Foundation
#if canImport(WebRTC)
import WebRTC
#endif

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

/// Bridges `delegation.created` back into Amber macOS main brain (`DesktopWorkspace`)
/// by reusing `DesktopCascadedVoiceCallTransport` with hidden triggers and voice-bubble isolation.
@MainActor
final class DesktopMainBrainDelegationExecutor: CodexRealtimeDelegationExecuting {
    private let cascadedTransport: DesktopCascadedVoiceCallTransport
    private var activeContinuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?
    private var submissionTask: Task<Void, Never>?
    private var requestID: UUID?
    private var accumulatedText = ""
    private var statusHandler: (@MainActor (String?) -> Void)?

    init(workspace: DesktopWorkspace) {
        self.cascadedTransport = DesktopCascadedVoiceCallTransport(workspace: workspace)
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
                        try await self.cascadedTransport.submitDelegationUtterance(prompt, itemId: itemId)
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

// MARK: - Production macOS WebRTC PeerConnection Engine (CoreAudio Direct, Dual-Factory VPN Penetration)

#if canImport(WebRTC)
private final class DesktopWebRTCPeerDelegateBridge: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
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

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        lock.withLock { connectionState = newState }
        switch newState {
        case .failed:
            reportLoss("实时语音网络通道已中断")
        case .disconnected:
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

/// macOS WebRTC peer engine: drives CoreAudio directly via `RTCPeerConnectionFactory`
/// (no iOS `AVAudioSession` / `RTCAudioSession`) with dual-factory VPN/loopback bypass retry.
@MainActor
final class DesktopWebRTCPeerConnectionEngine: CodexRealtimePeerConnectionEngine {
    private static let defaultFactory: RTCPeerConnectionFactory = {
        RTCPeerConnectionFactory()
    }()

    /// Direct factory skipping VPN and loopback adapters for proxy-penetration fallback.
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
    private var bridge: DesktopWebRTCPeerDelegateBridge?
    private var inputMuted = false
    private var remoteVolume: Double = 1.0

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

        let bridge = DesktopWebRTCPeerDelegateBridge { [weak self] reason in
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
            let micTrack = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "amber-mac-mic")
            bridge.attachLocalAudioTrack(micTrack)
            peer.add(micTrack, streamIds: ["amber-mac-voice"])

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
        // macOS audio output route is managed by CoreAudio / System Settings.
        onRouteChanged?(currentAudioRoute())
    }

    func currentAudioRoute() -> VoiceAudioRoute {
        DesktopVoiceAudioPipeline.detectCoreAudioOutputRoute()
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
        bridge?.markClosing()
        bridge = nil
        peer?.close()
        peer = nil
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
#else
@MainActor
final class DesktopWebRTCPeerConnectionEngine: CodexRealtimePeerConnectionEngine {
    var onConnectionLost: ((String) -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?

    func connect(direct: Bool, exchangeOffer: @escaping (String) async throws -> String) async throws {
        throw CodexRealtimeError.webRTCFailure("当前构建未链接 WebRTC 框架")
    }
    func setInputMuted(_ muted: Bool) {}
    func setRemoteVolume(_ value: Double) {}
    func toggleSpeakerRoute() {}
    func currentAudioRoute() -> VoiceAudioRoute { .speaker }
    func pollAudioLevels() async -> CodexRealtimeAudioLevels { CodexRealtimeAudioLevels(inputLevel: 0, outputLevel: 0) }
    func close() {}

    nonisolated static func escapedSDPPreview(_ sdp: String, maxLength: Int = 60) -> String {
        String(sdp.prefix(max(0, maxLength)))
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
#endif

// MARK: - CodexRealtimeVoiceTransport (VoiceCallTransport Adapter)

@MainActor
final class DesktopCodexRealtimeVoiceTransport: VoiceCallTransport {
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
    private var assistantTranscriptBuffer = ""
    private var isAssistantTurnAcknowledgement = false
    private var activeDelegationItemId: String?
    private var audioLevelPollTask: Task<Void, Never>?
    private var didReportDisconnect = false

    init(
        signalingClient: CodexRealtimeSignalingClient,
        peerEngine: any CodexRealtimePeerConnectionEngine = DesktopWebRTCPeerConnectionEngine(),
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
        assistantTranscriptBuffer = ""
        isAssistantTurnAcknowledgement = false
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

        case .outputTranscriptAdded(_, let text):
            guard !text.isEmpty else { return }
            assistantTranscriptBuffer.append(text)
            if activeDelegationItemId != nil { isAssistantTurnAcknowledgement = true }
            callbacks?.onAssistantTextDelta(text)

        case .turnDone(let role, let transcript, let id):
            if let id, !finishedTurns.insert(role.rawValue + ":" + id).inserted { return }
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            switch role {
            case .user:
                callbacks?.onUserTurnCompleted?(id, trimmed)
            case .assistant:
                let buffered = assistantTranscriptBuffer
                assistantTranscriptBuffer = ""
                let wasAcknowledgement = isAssistantTurnAcknowledgement
                isAssistantTurnAcknowledgement = false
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
        if !assistantTranscriptBuffer.isEmpty {
            isAssistantTurnAcknowledgement = true
        }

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
