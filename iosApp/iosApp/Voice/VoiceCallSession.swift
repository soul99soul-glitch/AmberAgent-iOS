import AVFoundation
import Combine
import Foundation
import Observation
@preconcurrency import Shared

/// Permission checking seam backed by `IOSSystemPermissionCoordinator` in production.
@MainActor
protocol VoiceCallPermissionChecking {
    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool)
    func openAppSettings()
}

@MainActor
struct DefaultVoiceCallPermissionChecker: VoiceCallPermissionChecking {
    private let coordinator = IOSSystemPermissionCoordinator()

    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        if let micCap = IOSCapabilityRegistry.capabilities.first(where: { $0.id == "ios.microphone.record" }) {
            let current = coordinator.cachedStatus(for: micCap)
            let resolved: IOSSystemPermissionResult
            if current.status == .notDetermined {
                resolved = await coordinator.request(micCap)
            } else {
                resolved = await coordinator.refreshStatus(for: micCap)
            }
            if resolved.status != .authorized {
                return (
                    false,
                    "需要麦克风权限才能给 Agent 打电话，请在系统设置中开启麦克风。",
                    resolved.status == .denied || resolved.status == .restricted
                )
            }
        }

        if requireSpeechRecognition,
           let speechCap = IOSCapabilityRegistry.capabilities.first(where: { $0.id == "ios.speech.recognition" }) {
            let current = coordinator.cachedStatus(for: speechCap)
            let resolved: IOSSystemPermissionResult
            if current.status == .notDetermined {
                resolved = await coordinator.request(speechCap)
            } else {
                resolved = await coordinator.refreshStatus(for: speechCap)
            }
            if resolved.status != .authorized {
                return (
                    false,
                    "需要语音识别权限才能实时听懂你的话，请在系统设置中开启语音识别，或在语音设置中切换为云端转写。",
                    resolved.status == .denied || resolved.status == .restricted
                )
            }
        }

        return (true, nil, false)
    }

    func openAppSettings() {
        coordinator.openAppSettings()
    }
}

/// Default full-capability cascaded voice transport wired directly into the live `ChatViewModel`
/// (and supporting the active execution target: Local / Mac / Cloud).
@MainActor
final class CascadedVoiceCallTransport: VoiceCallTransport {
    let transportName = "cascaded-amber-agent"

    private weak var viewModel: ChatViewModel?
    private let executionTarget: AmberComposerExecutionTarget
    private let isCloudMainDialogueActive: Bool
    private var callbacks: VoiceCallTransportCallbacks?

    private var timelineCancellable: AnyCancellable?
    private var statusPollTask: Task<Void, Never>?
    private var remotePollTask: Task<Void, Never>?
    private var trackedAssistantMessageId: String?
    private var deliveredAssistantCharCount = 0
    private var baselineMessageCount = 0
    private var lastObservedStatusLine: String?
    private var lastObservedActing = false
    private var isTurnActive = false

    init(
        viewModel: ChatViewModel,
        executionTarget: AmberComposerExecutionTarget,
        isCloudMainDialogueActive: Bool
    ) {
        self.viewModel = viewModel
        self.executionTarget = executionTarget
        self.isCloudMainDialogueActive = isCloudMainDialogueActive
    }

    func attach(callbacks: VoiceCallTransportCallbacks) {
        self.callbacks = callbacks
    }

    func submitUserUtterance(_ text: String) async throws {
        guard let viewModel else { return }
        cancelCurrentTurn()
        isTurnActive = true
        deliveredAssistantCharCount = 0
        trackedAssistantMessageId = nil
        lastObservedStatusLine = nil
        lastObservedActing = false

        if isCloudMainDialogueActive || executionTarget.endpointRole != nil {
            try await submitRemoteUtterance(text, viewModel: viewModel)
            return
        }

        baselineMessageCount = viewModel.messages.count
        guard viewModel.sendVoiceCallMessage(text) else {
            isTurnActive = false
            let msg = viewModel.configurationError ?? "当前对话暂时无法发送语音消息，请检查模型配置。"
            callbacks?.onAssistantTurnFailed(msg)
            return
        }
        observeLocalTimeline(viewModel: viewModel)
    }

    func cancelCurrentTurn() {
        isTurnActive = false
        timelineCancellable?.cancel()
        timelineCancellable = nil
        statusPollTask?.cancel()
        statusPollTask = nil
        remotePollTask?.cancel()
        remotePollTask = nil
        trackedAssistantMessageId = nil
        deliveredAssistantCharCount = 0
        if !isCloudMainDialogueActive && executionTarget.endpointRole == nil {
            viewModel?.cancelGeneration()
        }
    }

    func stop() {
        cancelCurrentTurn()
        callbacks = nil
    }

    // MARK: - Local Agent Streaming Observation

    private func observeLocalTimeline(viewModel: ChatViewModel) {
        timelineCancellable = viewModel.timelineUpdates.signals.sink { [weak self, weak viewModel] signal in
            guard let self, let viewModel, self.isTurnActive else { return }
            self.consumeLocalTimelineUpdate(signal: signal, viewModel: viewModel)
        }

        // 3s-throttled status heartbeat matching Amber's inline status pacing.
        statusPollTask = Task { @MainActor [weak self, weak viewModel] in
            while !Task.isCancelled {
                guard let self, let viewModel, self.isTurnActive else { return }
                self.publishLocalStatusLine(viewModel: viewModel)
                try? await Task.sleep(for: .seconds(IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS))
            }
        }
    }

    private func consumeLocalTimelineUpdate(signal: ChatMessageUpdateSignal, viewModel: ChatViewModel) {
        let messages = viewModel.messages
        let candidate: UIMessage?
        if let trackedId = trackedAssistantMessageId {
            candidate = messages.last(where: { ChatMessageProjector.messageId(for: $0) == trackedId })
        } else if messages.count > baselineMessageCount {
            candidate = messages[baselineMessageCount...].last(where: { $0.role == .assistant })
        } else {
            candidate = nil
        }

        if let assistant = candidate {
            let msgId = ChatMessageProjector.messageId(for: assistant)
            if trackedAssistantMessageId != msgId {
                trackedAssistantMessageId = msgId
                deliveredAssistantCharCount = 0
            }
            let fullText = assistant.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
            if fullText.count > deliveredAssistantCharCount {
                let startIdx = fullText.index(fullText.startIndex, offsetBy: deliveredAssistantCharCount)
                let delta = String(fullText[startIdx...])
                deliveredAssistantCharCount = fullText.count
                if !delta.isEmpty {
                    callbacks?.onAssistantTextDelta(delta)
                }
            }
        }

        publishLocalStatusLine(viewModel: viewModel)

        switch signal.reason {
        case .generationCompleted, .assistantStreamClosed:
            if !viewModel.isGenerationActive {
                finishLocalTurn()
            }
        case .generationFailed:
            let err = viewModel.configurationError ?? "回复生成失败，请再试一次。"
            isTurnActive = false
            cleanupObservers()
            callbacks?.onAssistantTurnFailed(err)
        case .generationCancelled:
            isTurnActive = false
            cleanupObservers()
        default:
            if !viewModel.isGenerationActive && !viewModel.isLoading && trackedAssistantMessageId != nil {
                finishLocalTurn()
            }
        }
    }

    private func publishLocalStatusLine(viewModel: ChatViewModel) {
        let status: String?
        var isActing = false
        if let activeTask = viewModel.focusedActiveTask {
            if let toolName = activeTask.activeToolName, !toolName.isEmpty {
                status = "正在调用 \(toolName)…"
                isActing = true
            } else if let phrase = activeTask.personaStatus.phrase, !phrase.isEmpty {
                status = phrase
            } else if let summary = activeTask.liveReasoningSummary, !summary.isEmpty {
                status = "正在思考 · \(summary)"
            } else if viewModel.isGenerationActive {
                status = "正在思考…"
            } else {
                status = nil
            }
        } else if viewModel.isGenerationActive {
            status = "正在思考…"
        } else {
            status = nil
        }

        if status != lastObservedStatusLine || isActing != lastObservedActing {
            lastObservedStatusLine = status
            lastObservedActing = isActing
            callbacks?.onStatusChanged(status, isActing)
        }
    }

    private func finishLocalTurn() {
        isTurnActive = false
        cleanupObservers()
        callbacks?.onStatusChanged(nil, false)
        callbacks?.onAssistantTurnCompleted()
    }

    private func cleanupObservers() {
        timelineCancellable?.cancel()
        timelineCancellable = nil
        statusPollTask?.cancel()
        statusPollTask = nil
    }

    // MARK: - Mac / Cloud Target Support

    private func submitRemoteUtterance(_ text: String, viewModel: ChatViewModel) async throws {
        let store = MacGatewayStore.shared
        let spokenPrompt = "（语音通话）\(text)"
        let baselineSeq = store.cloudDialogueEvents.map(\.seq).max() ?? 0
        let requestId = UUID().uuidString

        callbacks?.onStatusChanged("正在转交 \(executionTarget.shortTitle) 处理…", true)

        if let role = executionTarget.endpointRole, !isCloudMainDialogueActive {
            guard let convId = viewModel.currentConversationId?.toHexDashString() else {
                isTurnActive = false
                callbacks?.onAssistantTurnFailed("当前会话未就绪，无法委派到 \(role.displayName)。")
                return
            }
            let result = await store.delegateInUnifiedTimeline(
                to: role,
                text: spokenPrompt,
                conversationId: convId,
                requestId: requestId,
                targetWorkItemId: nil
            )
            if case .failure(let error) = result {
                isTurnActive = false
                callbacks?.onAssistantTurnFailed(error.localizedDescription)
                return
            }
        } else {
            let result = await store.sendCloudDialogueMessage(
                text: spokenPrompt,
                requestId: requestId,
                conversationId: store.cloudMainConversationScope,
                replyTo: nil
            )
            if case .failure(let error) = result {
                isTurnActive = false
                callbacks?.onAssistantTurnFailed(error.localizedDescription)
                return
            }
        }

        remotePollTask = Task { @MainActor [weak self] in
            var seenEventIds = Set<String>()
            let deadline = Date().addingTimeInterval(90)
            while !Task.isCancelled && Date() < deadline {
                guard let self, self.isTurnActive else { return }
                _ = await store.pollCloudDialogueEvents()
                let newEvents = store.cloudDialogueEvents.filter { $0.seq > baselineSeq && !seenEventIds.contains($0.id) }
                for event in newEvents {
                    seenEventIds.insert(event.id)
                    let cleaned = stripAssistantBubbleSplitMarkers(text: event.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if event.role == "assistant" && !cleaned.isEmpty {
                        self.callbacks?.onAssistantTextDelta(cleaned)
                        self.isTurnActive = false
                        self.callbacks?.onStatusChanged(nil, false)
                        self.callbacks?.onAssistantTurnCompleted()
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(900))
            }
            if let self, self.isTurnActive {
                self.isTurnActive = false
                self.callbacks?.onStatusChanged(nil, false)
                self.callbacks?.onAssistantTurnFailed("远端回复超时，完整结果稍后会同步到聊天记录。")
            }
        }
    }
}

// MARK: - VoiceCallSession Orchestrator

@MainActor
@Observable
final class VoiceCallSession {
    var phase: VoiceCallPhase = .idle
    /// Default to in-place composer TalkBar (Poki PR #250); user can expand to immersive Orb anytime.
    var presentationMode: VoiceCallPresentationMode = .inlineTalkBar
    var isMuted = false
    var audioRoute: VoiceAudioRoute = .speaker
    var interruptMode: IOSVoiceCallInterruptMode = .auto
    var asrMode: IOSVoiceASRMode = .onDevicePreferred
    var showLiveTranscript = true
    var liveUserTranscript = ""
    var liveAgentCaption = ""
    var activeStatusLine: String?
    var errorMessage: String?
    var fallbackNotice: String?
    var requiresSettingsRedirect = false
    var callStartedAt: Date?
    var elapsedSeconds = 0
    var turnCount = 0
    var isPushToTalkActive = false
    var agentDisplayName = AgentSoulStore.defaultDisplayName
    var executionTargetLabel = "本机"

    /// Monotonic sensory feedback tokens consumed by SwiftUI `.sensoryFeedback`.
    var readyHapticToken = 0
    var interruptedHapticToken = 0
    var errorHapticToken = 0

    @ObservationIgnored let levelMeter = VoiceAudioLevelMeter()

    @ObservationIgnored private let permissionChecker: any VoiceCallPermissionChecking
    @ObservationIgnored private let audioPipeline: any VoiceAudioPipelineControlling
    @ObservationIgnored private let ttsPlayer: IOSTTSPlayer
    @ObservationIgnored private var asrService: (any VoiceASRServiceProtocol)?
    @ObservationIgnored private var transport: (any VoiceCallTransport)?
    @ObservationIgnored private weak var boundViewModel: ChatViewModel?
    @ObservationIgnored private weak var boundSettingsStore: IOSSharedSettingsStore?
    @ObservationIgnored private var lastExecutionTarget: AmberComposerExecutionTarget = .local
    @ObservationIgnored private var lastIsCloudMainDialogueActive = false
    @ObservationIgnored private var activeConversationId: String?
    @ObservationIgnored private var keepAliveOwner: String?
    @ObservationIgnored private var durationTimerTask: Task<Void, Never>?
    @ObservationIgnored private var thinkingCueTask: Task<Void, Never>?
    @ObservationIgnored private var interruptedSettleTask: Task<Void, Never>?
    @ObservationIgnored private var customASRFactory: ((IOSVoiceASRMode) -> any VoiceASRServiceProtocol)?
    @ObservationIgnored private var customTransportFactory: (() -> any VoiceCallTransport)?
    @ObservationIgnored private var hasReceivedTextInCurrentTurn = false
    @ObservationIgnored private var didAgentFinishStreamingText = false
    @ObservationIgnored private var isTTSStillPlaying = false
    @ObservationIgnored private var speechLanguageCode = "zh-CN"

    var isActive: Bool { phase.isActive }
    var keepsCallSurfaceVisible: Bool { phase.keepsCallSurfaceVisible }

    var formattedDuration: String {
        VoiceCallSummaryFormatter.formatDuration(seconds: elapsedSeconds)
    }

    init(
        permissionChecker: any VoiceCallPermissionChecking = DefaultVoiceCallPermissionChecker(),
        audioPipeline: any VoiceAudioPipelineControlling = VoiceAudioPipeline(),
        ttsPlayer: IOSTTSPlayer = .shared,
        asrFactory: ((IOSVoiceASRMode) -> any VoiceASRServiceProtocol)? = nil,
        transportFactory: (() -> any VoiceCallTransport)? = nil
    ) {
        self.permissionChecker = permissionChecker
        self.audioPipeline = audioPipeline
        self.ttsPlayer = ttsPlayer
        self.customASRFactory = asrFactory
        self.customTransportFactory = transportFactory
        wireAudioPipelineCallbacks()
    }

    func startCall(
        viewModel: ChatViewModel,
        sharedSettings: IOSSharedSettingsStore,
        executionTarget: AmberComposerExecutionTarget = .local,
        isCloudMainDialogueActive: Bool = false,
        agentDisplayName: String = AgentSoulStore.defaultDisplayName
    ) async {
        guard !isActive else {
            presentationMode = .immersiveOrb
            return
        }
        boundViewModel = viewModel
        boundSettingsStore = sharedSettings
        lastExecutionTarget = executionTarget
        lastIsCloudMainDialogueActive = isCloudMainDialogueActive
        activeConversationId = viewModel.currentConversationId?.toHexDashString()
        self.agentDisplayName = agentDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AgentSoulStore.defaultDisplayName
            : agentDisplayName
        self.executionTargetLabel = isCloudMainDialogueActive ? "云端" : executionTarget.shortTitle

        let voicePrefs = sharedSettings.voiceSettings
        interruptMode = voicePrefs.callInterruptMode
        asrMode = voicePrefs.asrMode
        showLiveTranscript = voicePrefs.showLiveTranscriptInCall
        speechLanguageCode = IOSTTSPlayer.resolvedAppLanguageCode()
        errorMessage = nil
        fallbackNotice = nil
        requiresSettingsRedirect = false
        liveUserTranscript = ""
        liveAgentCaption = ""
        activeStatusLine = nil
        callStartedAt = nil
        elapsedSeconds = 0
        turnCount = 0
        isMuted = false
        presentationMode = .inlineTalkBar
        phase = .connecting

        let perm = await permissionChecker.ensurePermissions(requireSpeechRecognition: asrMode == .onDevicePreferred)
        guard perm.granted else {
            failInline(
                message: perm.message ?? "缺少语音通话所需权限",
                requiresSettings: perm.needsSettings
            )
            return
        }

        // Coordinate with BackgroundAudioKeepAlive so lock-screen/background audio stays clean.
        let owner = "voice-call-\(UUID().uuidString)"
        keepAliveOwner = owner
        BackgroundAudioKeepAlive.shared.suspend(for: owner)

        // Inject spoken telephone style prompt ONLY while this call is active.
        VoiceCallRuntimeRegistry.shared.activate(conversationId: activeConversationId)

        // Setup transport.
        let resolvedTransport = customTransportFactory?() ?? CascadedVoiceCallTransport(
            viewModel: viewModel,
            executionTarget: executionTarget,
            isCloudMainDialogueActive: isCloudMainDialogueActive
        )
        transport = resolvedTransport
        resolvedTransport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { [weak self] delta in
                self?.handleAssistantTextDelta(delta)
            },
            onAssistantTurnCompleted: { [weak self] in
                self?.handleAssistantTurnCompleted()
            },
            onAssistantTurnFailed: { [weak self] message in
                self?.handleAssistantTurnFailed(message)
            },
            onStatusChanged: { [weak self] line, isActing in
                self?.handleTransportStatusChanged(line: line, isActing: isActing)
            }
        ))

        // Setup ASR track.
        asrService = makeASRService(mode: asrMode, sharedSettings: sharedSettings)
        wireASRCallbacks()

        do {
            try await audioPipeline.start()
            audioRoute = audioPipeline.currentRoute
        } catch {
            cleanupRuntimeState(appendTimelineSummary: false)
            failInline(message: "音频引擎启动失败：\(error.localizedDescription)", requiresSettings: false)
            return
        }

        callStartedAt = Date()
        startDurationTimer()
        enterListeningState()
        readyHapticToken &+= 1
        audioPipeline.playReadyCue()
    }

    func retryLastCall() async {
        guard let vm = boundViewModel, let settings = boundSettingsStore else {
            dismissFailedState()
            return
        }
        await startCall(
            viewModel: vm,
            sharedSettings: settings,
            executionTarget: lastExecutionTarget,
            isCloudMainDialogueActive: lastIsCloudMainDialogueActive,
            agentDisplayName: agentDisplayName
        )
    }

    func dismissFailedState() {
        guard phase == .failed else { return }
        errorMessage = nil
        requiresSettingsRedirect = false
        phase = .idle
    }

    func endCall() {
        let shouldAppendSummary = turnCount > 0 && isActive
        let finalDuration = elapsedSeconds
        let finalTurns = turnCount
        cleanupRuntimeState(appendTimelineSummary: shouldAppendSummary, durationSeconds: finalDuration, turns: finalTurns)
        phase = .ended
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if self?.phase == .ended {
                self?.phase = .idle
            }
        }
    }

    func toggleMute() {
        isMuted.toggle()
        audioPipeline.setMuted(isMuted)
        if isMuted {
            asrService?.stopListening()
            if phase == .hearing {
                phase = .listening
            }
        } else if phase.acceptsUserSpeech && interruptMode != .pushToTalk {
            asrService?.startListening(languageCode: speechLanguageCode)
        }
    }

    func toggleSpeakerRoute() {
        audioPipeline.toggleSpeakerOverride()
    }

    func togglePresentationMode() {
        presentationMode = (presentationMode == .immersiveOrb) ? .inlineTalkBar : .immersiveOrb
    }

    func updateInterruptMode(_ mode: IOSVoiceCallInterruptMode) {
        interruptMode = mode
        if let store = boundSettingsStore {
            var updated = store.voiceSettings
            updated.callInterruptMode = mode
            store.voiceSettings = updated
        }
        updatePipelineSpeakingGate()
        if phase.acceptsUserSpeech && mode != .pushToTalk && !isMuted {
            asrService?.startListening(languageCode: speechLanguageCode)
        } else if phase.acceptsUserSpeech && mode == .pushToTalk && !isPushToTalkActive {
            asrService?.stopListening()
        }
    }

    func toggleLiveTranscript() {
        showLiveTranscript.toggle()
        if let store = boundSettingsStore {
            var updated = store.voiceSettings
            updated.showLiveTranscriptInCall = showLiveTranscript
            store.voiceSettings = updated
        }
    }

    func beginPushToTalk() {
        guard isActive else { return }
        if phase == .speaking || phase == .thinking || phase == .acting {
            interruptAndListen(startASRNatively: false)
        }
        isPushToTalkActive = true
        isMuted = false
        audioPipeline.setMuted(false)
        liveUserTranscript = ""
        phase = .hearing
        asrService?.startListening(languageCode: speechLanguageCode)
    }

    func endPushToTalk() {
        guard isPushToTalkActive else { return }
        isPushToTalkActive = false
        asrService?.commitNow()
    }

    /// Barge-in: 50ms fade-out TTS, cancel current agent generation, show brief ~1.4s
    /// `.interrupted` cue while immediately re-opening ASR to hear the user.
    func interruptAndListen(startASRNatively: Bool = true) {
        guard phase == .speaking || phase == .thinking || phase == .acting else { return }
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil

        phase = .interrupted
        interruptedHapticToken &+= 1
        isTTSStillPlaying = false
        ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
        transport?.cancelCurrentTurn()
        activeStatusLine = nil
        liveAgentCaption = ""
        liveUserTranscript = ""
        updatePipelineSpeakingGate()

        if startASRNatively && !isMuted && interruptMode != .pushToTalk {
            asrService?.startListening(languageCode: speechLanguageCode)
        }

        // Briefly display `.interrupted` (~1.4s) before settling to `.listening` if user hasn't started talking yet.
        let bannerMs = Int(VoiceBargeInPolicy.interruptedBannerDuration * 1000)
        interruptedSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(bannerMs))
            guard let self, !Task.isCancelled, self.phase == .interrupted else { return }
            self.phase = .listening
        }
    }

    func openSystemSettings() {
        permissionChecker.openAppSettings()
    }

    /// Handles a committed user transcript with backchannel guard and explicit stop-command handling.
    func handleCommittedUserTranscript(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isActive, !trimmed.isEmpty else { return }

        // Explicit stop command ("停" / "先别发了") immediately aborts without spawning a new turn.
        if VoiceBargeInPolicy.isExplicitStopCommand(trimmed) {
            thinkingCueTask?.cancel()
            thinkingCueTask = nil
            interruptedSettleTask?.cancel()
            interruptedSettleTask = nil
            ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
            transport?.cancelCurrentTurn()
            liveUserTranscript = trimmed
            liveAgentCaption = ""
            activeStatusLine = "已停止"
            interruptedHapticToken &+= 1
            enterListeningState()
            return
        }

        // Lightweight backchannel ("嗯" / "好的" / "ok") right after an interruption or while already busy:
        // avoid triggering an unnecessary turn or killing useful work.
        if VoiceBargeInPolicy.isLightweightBackchannel(trimmed) {
            if phase == .interrupted || phase == .thinking || phase == .acting || phase == .speaking {
                liveUserTranscript = ""
                if phase == .interrupted {
                    enterListeningState()
                }
                return
            }
        }

        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        liveUserTranscript = trimmed
        liveAgentCaption = ""
        errorMessage = nil
        fallbackNotice = nil
        turnCount += 1
        asrService?.stopListening()
        phase = .thinking
        hasReceivedTextInCurrentTurn = false
        didAgentFinishStreamingText = false
        isTTSStillPlaying = false
        updatePipelineSpeakingGate()

        // Start TTS streaming session immediately so first sentence chunk speaks with minimal latency.
        let store = boundSettingsStore ?? IOSSharedSettingsStore()
        let profile = store.activeTtsProfile()
        let apiKey = store.resolvedTtsApiKey(for: profile)
        let baseUrl = store.resolvedTtsBaseUrl(for: profile)

        ttsPlayer.beginStreamingSession(
            profile: profile,
            apiKey: apiKey,
            baseUrl: baseUrl,
            language: speechLanguageCode,
            manageAudioKeepAlive: false
        ) { [weak self] in
            self?.handleTTSPlaybackFinishedAll()
        }
        if let notice = ttsPlayer.fallbackNotice {
            fallbackNotice = notice
        }

        // Prevent awkward dead silence when tools or reasoning take > 2.2s.
        thinkingCueTask?.cancel()
        thinkingCueTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard let self, !Task.isCancelled,
                  (self.phase == .thinking || self.phase == .acting),
                  !self.hasReceivedTextInCurrentTurn else { return }
            self.audioPipeline.playSubtleThinkingCue()
            if self.activeStatusLine == nil {
                self.activeStatusLine = "正在为你查一下…"
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.transport?.submitUserUtterance(trimmed)
            } catch {
                self.handleAssistantTurnFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Internal Event Handling

    private func failInline(message: String, requiresSettings: Bool) {
        errorMessage = message
        requiresSettingsRedirect = requiresSettings
        phase = .failed
        errorHapticToken &+= 1
    }

    private func enterListeningState(autoStartASR: Bool = true) {
        guard phase != .ended && phase != .idle && phase != .failed else { return }
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        phase = .listening
        liveUserTranscript = ""
        updatePipelineSpeakingGate()
        if autoStartASR && !isMuted && interruptMode != .pushToTalk {
            asrService?.startListening(languageCode: speechLanguageCode)
        }
    }

    private func handleTransportStatusChanged(line: String?, isActing: Bool) {
        activeStatusLine = line
        guard isActive, !hasReceivedTextInCurrentTurn else { return }
        if isActing && phase == .thinking {
            phase = .acting
        } else if !isActing && phase == .acting {
            phase = .thinking
        }
    }

    private func handleAssistantTextDelta(_ delta: String) {
        guard isActive, !delta.isEmpty else { return }
        if !hasReceivedTextInCurrentTurn {
            hasReceivedTextInCurrentTurn = true
            thinkingCueTask?.cancel()
            thinkingCueTask = nil
            phase = .speaking
            isTTSStillPlaying = true
            updatePipelineSpeakingGate()
        }
        let cleaned = SpeechTextNormalizer.normalizeForSpeech(delta)
        if !cleaned.isEmpty {
            liveAgentCaption = String((liveAgentCaption + cleaned).suffix(120))
        }
        ttsPlayer.feedStreamingDelta(delta)
        if let notice = ttsPlayer.fallbackNotice {
            fallbackNotice = notice
        }
    }

    private func handleAssistantTurnCompleted() {
        guard isActive else { return }
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        didAgentFinishStreamingText = true
        ttsPlayer.finishStreamingSession()
        if !hasReceivedTextInCurrentTurn || !ttsPlayer.isSpeaking {
            handleTTSPlaybackFinishedAll()
        }
    }

    private func handleAssistantTurnFailed(_ message: String) {
        guard isActive else { return }
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        ttsPlayer.interrupt(fadeOutMs: 0)
        errorMessage = message
        activeStatusLine = nil
        errorHapticToken &+= 1
        enterListeningState()
    }

    private func handleTTSPlaybackFinishedAll() {
        isTTSStillPlaying = false
        guard isActive, didAgentFinishStreamingText else { return }
        enterListeningState()
    }

    private func updatePipelineSpeakingGate() {
        let speaking = (phase == .speaking)
        let autoBargeIn = VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: interruptMode, route: audioRoute)
        audioPipeline.setAgentSpeaking(speaking, allowAutoBargeIn: autoBargeIn)
    }

    private func makeASRService(mode: IOSVoiceASRMode, sharedSettings: IOSSharedSettingsStore) -> any VoiceASRServiceProtocol {
        if let custom = customASRFactory {
            return custom(mode)
        }
        switch mode {
        case .onDevicePreferred:
            return AppleStreamingASRService()
        case .cloudOpenAI:
            return CloudWhisperASRService { [weak sharedSettings] in
                sharedSettings?.resolvedCloudAsrConfiguration() ?? ("https://api.openai.com/v1", nil, "whisper-1")
            }
        }
    }

    private func wireAudioPipelineCallbacks() {
        audioPipeline.onAudioBuffer = { [weak self] buffer in
            guard let self, self.phase.acceptsUserSpeech else { return }
            self.asrService?.appendAudioBuffer(buffer)
        }
        audioPipeline.onInputLevelChanged = { [weak self] level in
            self?.levelMeter.inputLevel = level
        }
        audioPipeline.onSpeechActivityChanged = { [weak self] isSpeaking in
            guard let self, self.phase.acceptsUserSpeech else { return }
            if isSpeaking {
                self.interruptedSettleTask?.cancel()
                self.interruptedSettleTask = nil
                if self.phase == .listening || self.phase == .interrupted {
                    self.phase = .hearing
                }
            } else if self.phase == .hearing && self.liveUserTranscript.isEmpty {
                self.phase = .listening
            }
            self.asrService?.notifySpeechActivity(isSpeaking)
        }
        audioPipeline.onBargeInDetected = { [weak self] in
            guard let self, self.phase == .speaking else { return }
            self.interruptAndListen()
        }
        audioPipeline.onRouteChanged = { [weak self] route in
            guard let self else { return }
            self.audioRoute = route
            self.updatePipelineSpeakingGate()
        }
        audioPipeline.onSessionInterrupted = { [weak self] began in
            guard let self, self.isActive else { return }
            if began {
                self.ttsPlayer.interrupt(fadeOutMs: 0)
                self.asrService?.stopListening()
                self.activeStatusLine = "通话已被系统音频中断"
            } else {
                self.activeStatusLine = nil
                self.enterListeningState()
            }
        }
    }

    private func wireASRCallbacks() {
        asrService?.onPartialTranscript = { [weak self] partial in
            guard let self, self.phase.acceptsUserSpeech else { return }
            self.liveUserTranscript = partial
            if !partial.isEmpty && (self.phase == .listening || self.phase == .interrupted) {
                self.interruptedSettleTask?.cancel()
                self.interruptedSettleTask = nil
                self.phase = .hearing
            }
        }
        asrService?.onFinalTranscript = { [weak self] finalText in
            self?.handleCommittedUserTranscript(finalText)
        }
        asrService?.onError = { [weak self] message in
            guard let self, self.isActive else { return }
            self.errorMessage = message
            self.errorHapticToken &+= 1
            if self.phase.acceptsUserSpeech && !self.isMuted && self.interruptMode != .pushToTalk {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard let self, self.phase.acceptsUserSpeech, !self.isMuted else { return }
                    self.asrService?.startListening(languageCode: self.speechLanguageCode)
                }
            }
        }
    }

    private func startDurationTimer() {
        durationTimerTask?.cancel()
        durationTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.isActive else { return }
                self.elapsedSeconds += 1
            }
        }
    }

    private func cleanupRuntimeState(
        appendTimelineSummary: Bool,
        durationSeconds: Int = 0,
        turns: Int = 0
    ) {
        durationTimerTask?.cancel()
        durationTimerTask = nil
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        isPushToTalkActive = false
        callStartedAt = nil
        asrService?.stopListening()
        asrService = nil
        ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
        transport?.stop()
        transport = nil
        audioPipeline.stop()
        levelMeter.inputLevel = 0
        levelMeter.outputLevel = 0

        VoiceCallRuntimeRegistry.shared.deactivate(conversationId: activeConversationId)
        activeConversationId = nil

        if let owner = keepAliveOwner {
            keepAliveOwner = nil
            BackgroundAudioKeepAlive.shared.resume(for: owner)
        }

        if appendTimelineSummary, let viewModel = boundViewModel {
            viewModel.appendVoiceCallSummaryMarker(
                durationSeconds: durationSeconds,
                turnCount: turns
            )
        }
    }

    deinit {
        if let owner = keepAliveOwner {
            Task { @MainActor in
                BackgroundAudioKeepAlive.shared.resume(for: owner)
            }
        }
    }
}
