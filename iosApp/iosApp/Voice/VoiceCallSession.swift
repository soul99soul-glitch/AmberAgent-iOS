import AVFoundation
import Foundation
import Observation
import UIKit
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

    private var statusPollTask: Task<Void, Never>?
    private var remotePollTask: Task<Void, Never>?
    private var trackedAssistantMessageId: String?
    private var localSlot: ChatAsyncTaskSlot?
    private(set) var finalLocalReply: String?
    private var deliveredAssistantCharCount = 0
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
        try await submitUtteranceInternal(text, delegationItemId: nil)
    }

    func submitDelegationUtterance(_ text: String, delegationItemId: String) async throws {
        try await submitUtteranceInternal(text, delegationItemId: delegationItemId)
    }

    private func submitUtteranceInternal(_ text: String, delegationItemId: String?) async throws {
        try Task.checkCancellation()
        guard let viewModel else { throw CodexRealtimeError.serverError(code: nil, message: "当前会话已关闭。") }
        cancelCurrentTurn()
        isTurnActive = true
        deliveredAssistantCharCount = 0
        trackedAssistantMessageId = nil
        finalLocalReply = nil
        lastObservedStatusLine = nil
        lastObservedActing = false

        if isCloudMainDialogueActive || executionTarget.endpointRole != nil {
            try await submitRemoteUtterance(text, viewModel: viewModel)
            return
        }

        guard let slot = viewModel.sendVoiceCallMessage(text, delegationItemId: delegationItemId) else {
            isTurnActive = false
            callbacks?.onAssistantTurnFailed(viewModel.configurationError ?? "语音任务未能启动，请检查当前会话和模型配置。")
            return
        }
        localSlot = slot
        observeLocalTimeline(viewModel: viewModel)
    }

    func cancelCurrentTurn() {
        let runToCancel = isTurnActive ? localSlot?.runId : nil
        isTurnActive = false
        localSlot?.onVoiceUpdate = nil
        localSlot = nil
        statusPollTask?.cancel()
        statusPollTask = nil
        remotePollTask?.cancel()
        remotePollTask = nil
        trackedAssistantMessageId = nil
        deliveredAssistantCharCount = 0
        if let runToCancel {
            _ = viewModel?.cancelGeneration(runId: runToCancel)
        }
    }

    func stop() {
        cancelCurrentTurn()
        callbacks = nil
    }

    // MARK: - Local Agent Streaming Observation

    private func observeLocalTimeline(viewModel: ChatViewModel) {
        localSlot?.onVoiceUpdate = { [weak self, weak viewModel] reason in
            guard let self, let viewModel, self.isTurnActive else { return }
            self.consumeLocalTimelineUpdate(reason: reason, viewModel: viewModel)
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

    private func consumeLocalTimelineUpdate(reason: ChatMessageUpdateReason, viewModel: ChatViewModel) {
        guard let slot = localSlot else { return }
        let candidate = viewModel.messages.last {
            $0.role == .assistant && slot.generatedMessageIds.contains(ChatMessageProjector.messageId(for: $0))
        }

        if let assistant = candidate {
            let msgId = ChatMessageProjector.messageId(for: assistant)
            if trackedAssistantMessageId != msgId {
                trackedAssistantMessageId = msgId
                deliveredAssistantCharCount = 0
            }
            let fullText = assistant.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
            finalLocalReply = fullText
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

        switch reason {
        case .generationCompleted:
            finishLocalTurn()
        case .generationFailed, .generationCancelled, .generationHandedOffToBackground:
            let message: String
            switch reason {
            case .generationCancelled: message = "回复已停止。"
            case .generationHandedOffToBackground: message = "任务已转到后台，结果可在聊天记录中查看。"
            default: message = viewModel.configurationError ?? "回复生成失败，请再试一次。"
            }
            isTurnActive = false
            cleanupObservers()
            callbacks?.onAssistantTurnFailed(message)
        default:
            break
        }
    }

    private func publishLocalStatusLine(viewModel: ChatViewModel) {
        let status: String?
        var isActing = false
        if let activeTask = localSlot {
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
        localSlot?.onVoiceUpdate = nil
        localSlot = nil
        statusPollTask?.cancel()
        statusPollTask = nil
    }

    // MARK: - Mac / Cloud Target Support

    private func submitRemoteUtterance(_ text: String, viewModel: ChatViewModel) async throws {
        let gateway = MacGatewayStore.shared
        let role = isCloudMainDialogueActive ? nil : executionTarget.endpointRole
        let store = role.map { gateway.slot(for: $0) } ?? gateway
        let spokenPrompt = "（语音通话）\(text)"
        let baselineSeq = store.cloudDialogueEvents.map(\.seq).max() ?? 0
        let requestId = UUID().uuidString.lowercased()
        let result: Result<MacGatewayCloudDialogueReceipt, Error>

        callbacks?.onStatusChanged("正在转交 \(executionTarget.shortTitle) 处理…", true)

        if let role {
            guard let convId = viewModel.currentConversationId?.toHexDashString() else {
                isTurnActive = false
                callbacks?.onAssistantTurnFailed("当前会话未就绪，无法委派到 \(role.displayName)。")
                return
            }
            result = await gateway.delegateInUnifiedTimeline(
                to: role,
                text: spokenPrompt,
                conversationId: convId,
                requestId: requestId,
                targetWorkItemId: nil
            )
        } else {
            result = await store.sendCloudDialogueMessage(
                text: spokenPrompt,
                requestId: requestId,
                conversationId: store.cloudMainConversationScope,
                replyTo: nil
            )
        }
        guard !Task.isCancelled, isTurnActive else { return }
        let receipt = try result.get()

        remotePollTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(90)
            while !Task.isCancelled && Date() < deadline {
                guard let self, self.isTurnActive else { return }
                _ = await store.pollCloudDialogueEvents()
                guard !Task.isCancelled, self.isTurnActive else { return }
                if let event = store.cloudDialogueEvents.first(where: {
                    $0.seq > baselineSeq && Self.isReply($0, to: receipt)
                }) {
                    self.isTurnActive = false
                    self.callbacks?.onStatusChanged(nil, false)
                    let text = stripAssistantBubbleSplitMarkers(text: event.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let outcome = event.outcome, outcome != .completed {
                        self.callbacks?.onAssistantTurnFailed(text.isEmpty ? outcome.displayTitle : text)
                    } else {
                        self.callbacks?.onAssistantTextDelta(text)
                        self.callbacks?.onAssistantTurnCompleted()
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(900))
            }
            if let self, !Task.isCancelled, self.isTurnActive {
                self.isTurnActive = false
                self.callbacks?.onStatusChanged(nil, false)
                self.callbacks?.onAssistantTurnFailed("远端回复超时，完整结果稍后会同步到聊天记录。")
            }
        }
    }

    static func isReply(_ event: MacGatewayCloudDialogueEvent, to receipt: MacGatewayCloudDialogueReceipt) -> Bool {
        guard event.role == "assistant", event.outcomeUnknown != true,
              event.kind == .assistantReply || event.kind == .taskResult else { return false }
        guard event.isSuccessfulReplyCompletion || event.outcome == .failed ||
                event.outcome == .blocked || event.outcome == .cancelled else { return false }
        if let requestId = event.causedByRequestId { return requestId == receipt.requestId }
        if let inputId = event.causedByInputId { return inputId == receipt.eventId }
        return event.workItemId.map(receipt.workItemIds.contains) ?? false
    }
}

// MARK: - Reconnect Policy & Realtime Transport Build Context

/// Governs automatic reconnect backoff and recoverability classification for unexpected drops.
enum VoiceCallReconnectPolicy {
    static let defaultBackoffSeconds: [TimeInterval] = [1.0, 2.5, 5.0]

    static func reconnectingStatusLine(attempt: Int, totalAttempts: Int) -> String {
        let clampedAttempt = max(1, min(attempt, max(1, totalAttempts)))
        let clampedTotal = max(1, totalAttempts)
        return "网络中断，正在重连（\(clampedAttempt)/\(clampedTotal)）…"
    }

    static func isRecoverable(error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let realtimeError = error as? CodexRealtimeError {
            switch realtimeError {
            case .notSignedIn, .invalidURL:
                return false
            case .httpFailure(let statusCode, let message):
                if statusCode == 401 || statusCode == 403 {
                    return false
                }
                return isRecoverable(reason: message)
            case .sidebandConnectFailed(let statusCode, let message):
                if statusCode == 401 || statusCode == 403 {
                    return false
                }
                return isRecoverable(reason: message)
            case .serverError(let code, let message):
                let combined = "\(code ?? "") \(message)"
                return isRecoverable(reason: combined)
            case .webRTCFailure(let reason):
                return isRecoverable(reason: reason)
            case .invalidLocationHeader, .invalidAnswerSDP, .sidebandNotConnected:
                return true
            }
        }
        return isRecoverable(reason: error.localizedDescription)
    }

    static func isRecoverable(reason: String) -> Bool {
        let lowered = reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return true }
        let unrecoverableTokens = [
            "401", "403", "unauthorized", "authentication", "forbidden", "invalid_api_key",
            "insufficient_quota", "quota", "billing",
            "microphone permission", "recording permission",
            "尚未登录", "登录已失效", "重新登录", "额度不足", "麦克风权限", "语音识别权限", "缺少语音通话所需权限"
        ]
        return !unrecoverableTokens.contains { lowered.contains($0) }
    }
}

/// Snapshot of resolved prompt/context inputs used when constructing a realtime transport
/// (for both initial connection and automatic reconnects).
struct RealtimeVoiceTransportBuildContext: Equatable, Sendable {
    let instructions: String
    let initialItems: [CodexRealtimeInitialItem]
    let voice: CodexRealtimeVoice
    let isReconnect: Bool
}

// MARK: - VoiceCallSession Orchestrator

private final class VoiceCallTeardownHandle: @unchecked Sendable {
    var transport: (any VoiceCallTransport)?
    var asrService: (any VoiceASRServiceProtocol)?
    var audioPipeline: (any VoiceAudioPipelineControlling)?
    var cuePlayer: (any VoiceCallCuePlaying)?
    var ttsPlayer: IOSTTSPlayer?
    var keepAliveOwner: String?
    var conversationId: String?
    var audioInterruptionObserver: NSObjectProtocol?
    var reconnectBackgroundTask = UIBackgroundTaskIdentifier.invalid

    func removeAudioInterruptionObserver() {
        if let audioInterruptionObserver {
            NotificationCenter.default.removeObserver(audioInterruptionObserver)
            self.audioInterruptionObserver = nil
        }
    }

    @MainActor
    func endReconnectBackgroundTask() {
        let task = reconnectBackgroundTask
        reconnectBackgroundTask = .invalid
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }

    @MainActor
    func teardown() {
        removeAudioInterruptionObserver()
        endReconnectBackgroundTask()
        asrService?.stopListening()
        asrService = nil
        transport?.stop()
        transport = nil
        cuePlayer?.stop()
        cuePlayer = nil
        if let pipeline = audioPipeline {
            ttsPlayer?.interrupt(fadeOutMs: 0)
            pipeline.stop()
            audioPipeline = nil
        }
        ttsPlayer = nil
        if let owner = keepAliveOwner {
            keepAliveOwner = nil
            VoiceCallRuntimeRegistry.shared.deactivate(conversationId: conversationId)
            BackgroundAudioKeepAlive.shared.resume(for: owner)
        }
        conversationId = nil
    }
}

@MainActor
@Observable
final class VoiceCallSession {
    static let appSession = VoiceCallSession()
    static var startInsideApp: ((String) async -> String)?

    nonisolated static var toolDeclaration: Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: VoiceCallTool.name, version: "1", description: VoiceCallTool.description,
            inputsJson: VoiceCallTool.schema, effectClass: "pure"
        )
        return Tool(
            name: base.name, description: base.description_, parameters: base.parameters,
            systemPrompt: base.systemPrompt, needsApproval: false, allowsAutoApproval: true,
            mandatoryApproval: false, execute: base.execute
        )
    }

    static func executeTool(_ input: String, conversationID: String?, expectedEpoch: Int? = nil) async -> String {
        guard !Task.isCancelled, let request = VoiceCallTool.Request.parse(input) else {
            return VoiceCallTool.result(Task.isCancelled ? "cancelled" : "invalid_arguments", ok: false)
        }
        let session = appSession
        let appActive = UIApplication.shared.applicationState == .active
        switch request.action {
        case .status:
            let mode = session.isActive ? session.callEngineMode : IOSSharedSettingsStore.readVoiceSettings().callEngineMode
            return VoiceCallTool.status(
                phase: session.phase,
                realtime: mode == .codexRealtime,
                conversationID: session.isActive ? session.activeConversationId : nil,
                appActive: appActive, microphone: microphonePermission
            )
        case .end:
            return session.endFromTool(
                conversationID: conversationID, expectedEpoch: expectedEpoch, immediate: request.immediate == true
            )
        case .start:
            guard let conversationID else { return VoiceCallTool.result("conversation_unavailable", ok: false) }
            if let result = session.existingCallResult(conversationID: conversationID) { return result }
            guard appActive else {
                return await IOSLocalNotificationService.shared.sendVoiceCallInvitation(conversationID: conversationID)
            }
            guard microphonePermission == "granted" else {
                return VoiceCallTool.result("permission_required", ok: false, fields: ["permission": "microphone"])
            }
            guard let startInsideApp else { return VoiceCallTool.result("conversation_unavailable", ok: false) }
            return await startInsideApp(conversationID)
        }
    }

    static var microphonePermission: String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: "granted"
        case .denied: "denied"
        case .undetermined: "not_determined"
        @unknown default: "unknown"
        }
    }

    func existingCallResult(conversationID: String) -> String? {
        guard isActive else { return nil }
        let sameConversation = activeConversationId == conversationID
        return VoiceCallTool.result(sameConversation ? "already_active" : "busy_in_other_conversation", ok: sameConversation)
    }

    func endIfConversationChanged(to conversationID: String?) {
        if activeConversationId != conversationID { endCall() }
    }

    func startInChat(viewModel: ChatViewModel, sharedSettings: IOSSharedSettingsStore) async {
        let bot = SpecialistBotStore.shared.findByConversationId(viewModel.currentConversationId?.toHexDashString())
        let gateway = MacGatewayStore.shared
        await startCall(
            viewModel: viewModel, sharedSettings: sharedSettings,
            executionTarget: ChatView.resolvedEffectiveExecutionTarget(
                isSpecialistBotActive: bot != nil, mainHostTarget: gateway.effectiveComposerTarget
            ),
            isCloudMainDialogueActive: bot == nil && gateway.connection != nil && gateway.isCloudMainDialogueSelected,
            agentDisplayName: bot?.name ?? AgentSoulStore.shared.displayName
        )
    }

    var phase: VoiceCallPhase = .idle
    /// Default to in-place composer TalkBar (Poki PR #250); user can expand to immersive Orb anytime.
    var presentationMode: VoiceCallPresentationMode = .inlineTalkBar
    var isMuted = false
    var audioRoute: VoiceAudioRoute = .speaker
    var interruptMode: IOSVoiceCallInterruptMode = .auto
    var asrMode: IOSVoiceASRMode = .onDevicePreferred
    var callEngineMode: IOSVoiceCallEngineMode = .cascaded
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

    var isRealtimeFullDuplex: Bool {
        activeCallUsesFullDuplexAudio || transport?.handlesFullDuplexAudio == true
    }

    /// Monotonic sensory feedback tokens consumed by SwiftUI `.sensoryFeedback`.
    var readyHapticToken = 0
    var interruptedHapticToken = 0
    var errorHapticToken = 0

    @ObservationIgnored let levelMeter = VoiceAudioLevelMeter()

    @ObservationIgnored private let permissionChecker: any VoiceCallPermissionChecking
    @ObservationIgnored private let audioPipeline: any VoiceAudioPipelineControlling
    @ObservationIgnored private let cuePlayer: any VoiceCallCuePlaying
    @ObservationIgnored private let ttsPlayer: IOSTTSPlayer
    @ObservationIgnored private let soulStore: AgentSoulStore
    @ObservationIgnored private let specialistBotStore: SpecialistBotStore
    @ObservationIgnored private let reconnectBackoffSeconds: [TimeInterval]
    @ObservationIgnored private var asrService: (any VoiceASRServiceProtocol)?
    @ObservationIgnored private var transport: (any VoiceCallTransport)?
    @ObservationIgnored private weak var boundViewModel: ChatViewModel?
    @ObservationIgnored private weak var boundSettingsStore: IOSSharedSettingsStore?
    @ObservationIgnored private var lastExecutionTarget: AmberComposerExecutionTarget = .local
    @ObservationIgnored private var lastIsCloudMainDialogueActive = false
    @ObservationIgnored private var activeConversationId: String?
    @ObservationIgnored private var callGeneration = 0
    @ObservationIgnored private var transportGeneration = 0
    @ObservationIgnored private var activeCallUsesFullDuplexAudio = false
    @ObservationIgnored private let gracefulHangup = VoiceCallGracefulHangup()
    @ObservationIgnored private var keepAliveOwner: String?
    @ObservationIgnored private var teardownHandle: VoiceCallTeardownHandle?
    @ObservationIgnored private var durationTimerTask: Task<Void, Never>?
    @ObservationIgnored private var thinkingCueTask: Task<Void, Never>?
    @ObservationIgnored private var interruptedSettleTask: Task<Void, Never>?
    @ObservationIgnored private var fallbackNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var asrRestartTask: Task<Void, Never>?
    @ObservationIgnored private var submitTurnTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectAttemptError: String?
    @ObservationIgnored private var isAudioSessionInterrupted = false
    @ObservationIgnored private var resumeAudioAfterStart = false
    @ObservationIgnored private var customASRFactory: ((IOSVoiceASRMode) -> any VoiceASRServiceProtocol)?
    @ObservationIgnored private var customTransportFactory: (() -> any VoiceCallTransport)?
    @ObservationIgnored private var customRealtimeTransportFactory: ((RealtimeVoiceTransportBuildContext) -> any VoiceCallTransport)?
    @ObservationIgnored private var memoryRecordsProvider: (() -> [MemoryRecord])?
    @ObservationIgnored private var memoryProfileProvider: (() -> IOSMemoryProfile?)?
    @ObservationIgnored private var allowsGlobalMemoryProvider: ((String?) -> Bool)?
    @ObservationIgnored private let fallbackNoticeAutoClearSeconds: TimeInterval
    @ObservationIgnored private var hasReceivedTextInCurrentTurn = false
    @ObservationIgnored private var didAgentFinishStreamingText = false
    @ObservationIgnored private var isTTSStillPlaying = false
    @ObservationIgnored private var speechLanguageCode = "zh-CN"
    @ObservationIgnored private var detectedBargeIn = false
    @ObservationIgnored private var isSpeakingASRActive = false
    @ObservationIgnored private var didStartCascadedAudioPipeline = false
    @ObservationIgnored private var pendingUserTranscript = ""
    @ObservationIgnored private var provisionalUserMessageId: String?
    @ObservationIgnored private var activeCallId: String?
    @ObservationIgnored private var realtimeAssistantBuffer = ""
    @ObservationIgnored private var isDelegationInFlight = false
    @ObservationIgnored private var suppressNextDelegationVoiceBubble = false

    var isActive: Bool { phase.isActive }
    var keepsCallSurfaceVisible: Bool { phase.keepsCallSurfaceVisible }

    var formattedDuration: String {
        VoiceCallSummaryFormatter.formatDuration(seconds: elapsedSeconds)
    }

    init(
        permissionChecker: any VoiceCallPermissionChecking = DefaultVoiceCallPermissionChecker(),
        audioPipeline: any VoiceAudioPipelineControlling = VoiceAudioPipeline(),
        cuePlayer: any VoiceCallCuePlaying = VoiceCallCuePlayer(),
        ttsPlayer: IOSTTSPlayer = .shared,
        asrFactory: ((IOSVoiceASRMode) -> any VoiceASRServiceProtocol)? = nil,
        transportFactory: (() -> any VoiceCallTransport)? = nil,
        realtimeTransportFactory: ((RealtimeVoiceTransportBuildContext) -> any VoiceCallTransport)? = nil,
        soulStore: AgentSoulStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared,
        memoryRecordsProvider: (() -> [MemoryRecord])? = nil,
        memoryProfileProvider: (() -> IOSMemoryProfile?)? = nil,
        allowsGlobalMemoryProvider: ((String?) -> Bool)? = nil,
        reconnectBackoffSeconds: [TimeInterval] = VoiceCallReconnectPolicy.defaultBackoffSeconds,
        fallbackNoticeAutoClearSeconds: TimeInterval = 4.5
    ) {
        self.permissionChecker = permissionChecker
        self.audioPipeline = audioPipeline
        self.cuePlayer = cuePlayer
        self.ttsPlayer = ttsPlayer
        self.customASRFactory = asrFactory
        self.customTransportFactory = transportFactory
        self.customRealtimeTransportFactory = realtimeTransportFactory
        self.soulStore = soulStore
        self.specialistBotStore = specialistBotStore
        self.memoryRecordsProvider = memoryRecordsProvider
        self.memoryProfileProvider = memoryProfileProvider
        self.allowsGlobalMemoryProvider = allowsGlobalMemoryProvider
        self.reconnectBackoffSeconds = reconnectBackoffSeconds
        self.fallbackNoticeAutoClearSeconds = fallbackNoticeAutoClearSeconds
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
        cuePlayer.stop()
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
        callEngineMode = voicePrefs.callEngineMode
        interruptMode = voicePrefs.callInterruptMode
        asrMode = voicePrefs.asrMode
        showLiveTranscript = voicePrefs.showLiveTranscriptInCall
        speechLanguageCode = IOSTTSPlayer.resolvedAppLanguageCode()
        errorMessage = nil
        clearFallbackNotice()
        requiresSettingsRedirect = false
        liveUserTranscript = ""
        liveAgentCaption = ""
        activeStatusLine = nil
        callStartedAt = nil
        elapsedSeconds = 0
        turnCount = 0
        isMuted = false
        pendingUserTranscript = ""
        provisionalUserMessageId = nil
        activeCallId = UUID().uuidString.lowercased()
        realtimeAssistantBuffer = ""
        isDelegationInFlight = false
        suppressNextDelegationVoiceBubble = false
        presentationMode = .inlineTalkBar
        reconnectTask?.cancel()
        reconnectTask = nil
        callGeneration &+= 1
        transportGeneration &+= 1
        gracefulHangup.reset()
        let generation = callGeneration
        phase = .connecting

        // Setup transport first so permission checks know whether Speech Recognition is needed.
        let resolvedTransport = makeTransport(
            viewModel: viewModel,
            sharedSettings: sharedSettings,
            executionTarget: executionTarget,
            isCloudMainDialogueActive: isCloudMainDialogueActive,
            generation: generation,
            isReconnect: false
        )
        activeCallUsesFullDuplexAudio = resolvedTransport.handlesFullDuplexAudio

        if resolvedTransport.handlesFullDuplexAudio {
            let targetSuffix = isCloudMainDialogueActive ? "云端" : executionTarget.shortTitle
            self.executionTargetLabel = "极速 · \(targetSuffix)"
        }

        let requiresSpeechPermission = !resolvedTransport.handlesFullDuplexAudio && asrMode == .onDevicePreferred
        let perm = await permissionChecker.ensurePermissions(requireSpeechRecognition: requiresSpeechPermission)
        guard callGeneration == generation, phase == .connecting else { return }
        guard perm.granted else {
            activeCallUsesFullDuplexAudio = false
            failInline(
                message: perm.message ?? "缺少语音通话所需权限",
                requiresSettings: perm.needsSettings
            )
            return
        }
        guard !Task.isCancelled else {
            endCall()
            return
        }

        // Coordinate with BackgroundAudioKeepAlive so lock-screen/background audio stays clean.
        ttsPlayer.stop()
        let owner = "voice-call-\(UUID().uuidString)"
        keepAliveOwner = owner
        BackgroundAudioKeepAlive.shared.suspend(for: owner)

        // Inject spoken telephone style prompt ONLY while this call is active.
        VoiceCallRuntimeRegistry.shared.activate(conversationId: activeConversationId)

        let handle = VoiceCallTeardownHandle()
        handle.keepAliveOwner = owner
        handle.conversationId = activeConversationId
        handle.transport = resolvedTransport
        handle.cuePlayer = cuePlayer
        teardownHandle = handle

        attachTransport(resolvedTransport, callGeneration: generation)

        if resolvedTransport.handlesFullDuplexAudio {
            handle.audioInterruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                MainActor.assumeIsolated {
                    guard let self, self.callGeneration == generation else { return }
                    self.isAudioSessionInterrupted = type == .began
                    if type == .began, self.phase == .reconnecting {
                        self.finishRealtimeDisconnect("通话已被系统音频中断，请重试。")
                    }
                }
            }
            do {
                resolvedTransport.setInputMuted(isMuted)
                try await resolvedTransport.start()
                guard callGeneration == generation, isActive else {
                    resolvedTransport.stop()
                    return
                }
                guard !Task.isCancelled else {
                    endCall()
                    return
                }
            } catch {
                guard callGeneration == generation, isActive else { return }
                cleanupRuntimeState(appendTimelineSummary: false)
                failInline(message: error.localizedDescription, requiresSettings: false)
                return
            }

            callStartedAt = Date()
            startDurationTimer()
            if phase == .connecting { phase = .listening }
            readyHapticToken &+= 1
            return
        }

        // Setup ASR track for cascaded mode.
        let resolvedASR = makeASRService(mode: asrMode, sharedSettings: sharedSettings)
        asrService = resolvedASR
        teardownHandle?.asrService = resolvedASR
        wireASRCallbacks()

        do {
            audioPipeline.setMuted(isMuted)
            didStartCascadedAudioPipeline = true
            teardownHandle?.audioPipeline = audioPipeline
            teardownHandle?.ttsPlayer = ttsPlayer
            try await audioPipeline.start()
            guard callGeneration == generation, phase == .connecting else { return }
            guard !Task.isCancelled else {
                endCall()
                return
            }
            audioRoute = audioPipeline.currentRoute
        } catch {
            guard callGeneration == generation, phase == .connecting else { return }
            cleanupRuntimeState(appendTimelineSummary: false)
            failInline(message: "音频引擎启动失败：\(error.localizedDescription)", requiresSettings: false)
            return
        }

        callStartedAt = Date()
        startDurationTimer()
        enterListeningState()
        readyHapticToken &+= 1
        if resumeAudioAfterStart {
            resumeAudioAfterStart = false
            handleAudioPipelineInterruption(began: false)
        } else if !isAudioSessionInterrupted {
            audioPipeline.playReadyCue()
        }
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

    func toolEpoch(for conversationID: String?) -> Int? {
        isActive && activeConversationId == conversationID ? callGeneration : nil
    }

    func endFromTool(conversationID: String?, expectedEpoch: Int?, immediate: Bool) -> String {
        guard isActive else { return VoiceCallTool.result("not_in_call") }
        guard let conversationID, activeConversationId == conversationID else {
            return VoiceCallTool.result("busy_in_other_conversation", ok: false)
        }
        guard expectedEpoch == nil || expectedEpoch == callGeneration else {
            return VoiceCallTool.result("stale_call", ok: false)
        }
        if immediate || phase == .reconnecting {
            endCall()
            return VoiceCallTool.result("ended")
        }
        let generation = callGeneration
        gracefulHangup.request(realtime: isRealtimeFullDuplex) { [weak self] in
            guard let self, self.callGeneration == generation else { return }
            self.endCall()
        }
        if !isRealtimeFullDuplex, phase.acceptsUserSpeech, !isTTSStillPlaying {
            gracefulHangup.finish(after: .milliseconds(800))
        }
        return VoiceCallTool.result("ending")
    }

    func endCall() {
        guard keepsCallSurfaceVisible else { return }
        if phase == .failed {
            dismissFailedState()
            return
        }
        if isRealtimeFullDuplex { flushPendingRealtimeTranscriptsOnDisconnect() }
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
        if isRealtimeFullDuplex {
            transport?.setInputMuted(isMuted)
            if isMuted && phase == .hearing {
                phase = .listening
            }
            return
        }
        audioPipeline.setMuted(isMuted)
        if isMuted {
            asrRestartTask?.cancel()
            isSpeakingASRActive = false
            isPushToTalkActive = false
            asrService?.stopListening()
            if phase == .hearing {
                phase = .listening
            }
        } else if phase == .speaking {
            updateSpeakingASR()
        } else if phase.acceptsUserSpeech && interruptMode != .pushToTalk {
            startASR()
        }
    }

    func setRemoteVolume(_ value: Double) {
        transport?.setRemoteVolume(value)
    }

    func toggleSpeakerRoute() {
        if isRealtimeFullDuplex {
            transport?.toggleSpeakerRoute()
            return
        }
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
        updateSpeakingASR()
        if phase.acceptsUserSpeech && mode != .pushToTalk && !isMuted {
            startASR()
        } else if phase.acceptsUserSpeech && mode == .pushToTalk && !isPushToTalkActive {
            asrRestartTask?.cancel()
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
        guard isActive, phase != .connecting, phase != .reconnecting, !isAudioSessionInterrupted else { return }
        if phase == .speaking || phase == .thinking || phase == .acting {
            interruptAndListen(startASRNatively: false)
        }
        isPushToTalkActive = true
        isMuted = false
        audioPipeline.setMuted(false)
        liveUserTranscript = ""
        phase = .hearing
        startASR()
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

        if isRealtimeFullDuplex {
            phase = .interrupted
            interruptedHapticToken &+= 1
            submitTurnTask?.cancel()
            transport?.cancelCurrentTurn()
            activeStatusLine = nil
            liveAgentCaption = ""
            liveUserTranscript = ""
            let bannerMs = Int(VoiceBargeInPolicy.interruptedBannerDuration * 1000)
            interruptedSettleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(bannerMs))
                guard let self, !Task.isCancelled, self.phase == .interrupted else { return }
                self.phase = .listening
            }
            return
        }

        phase = .interrupted
        interruptedHapticToken &+= 1
        isTTSStillPlaying = false
        ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
        submitTurnTask?.cancel()
        transport?.cancelCurrentTurn()
        activeStatusLine = nil
        liveAgentCaption = ""
        liveUserTranscript = ""
        updatePipelineSpeakingGate()
        isSpeakingASRActive = false

        if startASRNatively && !isMuted && interruptMode != .pushToTalk {
            startASR()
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
        guard isActive, !isAudioSessionInterrupted, !trimmed.isEmpty else { return }

        // Explicit stop command ("停" / "先别发了") immediately aborts without spawning a new turn.
        if VoiceBargeInPolicy.isExplicitStopCommand(trimmed) {
            thinkingCueTask?.cancel()
            thinkingCueTask = nil
            interruptedSettleTask?.cancel()
            interruptedSettleTask = nil
            ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
            submitTurnTask?.cancel()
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
                } else if phase == .speaking && isSpeakingASRActive {
                    startASR()
                }
                return
            }
        }

        if phase == .speaking {
            guard detectedBargeIn else {
                if isSpeakingASRActive { startASR() }
                return
            }
            interruptAndListen(startASRNatively: false)
        }
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        liveUserTranscript = trimmed
        liveAgentCaption = ""
        errorMessage = nil
        clearFallbackNotice()
        turnCount += 1
        asrRestartTask?.cancel()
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

        submitTurnTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.transport?.submitUserUtterance(trimmed)
            } catch {
                guard !Task.isCancelled else { return }
                self.handleAssistantTurnFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Internal Event Handling

    private func failInline(message: String, requiresSettings: Bool) {
        gracefulHangup.reset()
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
        isPushToTalkActive = false
        isSpeakingASRActive = false
        liveUserTranscript = ""
        updatePipelineSpeakingGate()
        if autoStartASR && !isMuted && interruptMode != .pushToTalk {
            startASR()
        }
    }

    private func startASR() {
        guard !isAudioSessionInterrupted else { return }
        asrRestartTask?.cancel()
        detectedBargeIn = false
        asrService?.startListening(languageCode: speechLanguageCode)
    }

    private func updateSpeakingASR() {
        guard phase == .speaking else { return }
        let shouldListen = !isMuted && !isAudioSessionInterrupted && allowsAutomaticBargeIn
        guard shouldListen != isSpeakingASRActive else { return }
        isSpeakingASRActive = shouldListen
        if shouldListen {
            startASR()
        } else {
            asrService?.stopListening()
        }
    }

    private func handleTransportStatusChanged(line: String?, isActing: Bool) {
        guard phase != .reconnecting else { return }
        if !isAudioSessionInterrupted { activeStatusLine = line }
        guard isActive else { return }
        if isRealtimeFullDuplex {
            if isActing {
                phase = .acting
            } else if phase == .acting {
                phase = .listening
            }
            return
        }
        guard !hasReceivedTextInCurrentTurn else { return }
        if isActing && phase == .thinking {
            phase = .acting
        } else if !isActing && phase == .acting {
            phase = .thinking
        }
    }

    private func handleRealtimeUserTranscriptDelta(_ delta: String, id _: String?) {
        guard isActive, !delta.isEmpty else { return }
        clearFallbackNotice()
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        if phase == .listening || phase == .interrupted || phase == .speaking {
            phase = .hearing
        }
        if pendingUserTranscript.isEmpty {
            suppressNextDelegationVoiceBubble = false
        }
        pendingUserTranscript.append(delta)
        liveUserTranscript = String(pendingUserTranscript.suffix(120))
    }

    private func handleRealtimeUserTurnCompleted(_ transcript: String, id _: String?) {
        guard isActive else { return }
        gracefulHangup.realtimeTurnBegan()
        clearFallbackNotice()
        let buffered = pendingUserTranscript
        pendingUserTranscript = ""
        liveUserTranscript = ""
        let existingUserMsgId = provisionalUserMessageId
        provisionalUserMessageId = nil
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedText = trimmed.isEmpty ? buffered.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        if existingUserMsgId == nil && buffered.isEmpty { suppressNextDelegationVoiceBubble = false }
        if phase != .reconnecting {
            if isDelegationInFlight {
                phase = .acting
            } else if phase == .hearing || phase == .listening || phase == .interrupted {
                phase = .thinking
            }
        }

        guard !resolvedText.isEmpty else { return }
        turnCount += 1
        if let viewModel = boundViewModel,
           viewModel.currentConversationId?.toHexDashString() == activeConversationId {
            if let existingUserMsgId {
                viewModel.updateRealtimeVoiceTranscriptMessage(id: existingUserMsgId, text: resolvedText)
            } else {
                viewModel.appendRealtimeVoiceTranscriptMessage(
                    role: .user,
                    text: resolvedText,
                    voiceCallId: activeCallId
                )
            }
        }
    }

    private func handleRealtimeDelegationStarted(itemId _: String) {
        guard isActive else { return }
        clearFallbackNotice()
        isDelegationInFlight = true
        suppressNextDelegationVoiceBubble = false
        realtimeAssistantBuffer = ""
        // Flush pending spoken user transcript synchronously BEFORE main brain appends
        // its hidden delegation trigger so timeline order stays strictly user -> main brain.
        let text = pendingUserTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if provisionalUserMessageId == nil,
           !text.isEmpty,
           let viewModel = boundViewModel,
           viewModel.currentConversationId?.toHexDashString() == activeConversationId,
           let appendedId = viewModel.appendRealtimeVoiceTranscriptMessage(
               role: .user,
               text: text,
               voiceCallId: activeCallId
           ) {
            provisionalUserMessageId = appendedId
        }
    }

    private func handleRealtimeDelegationFinished(itemId _: String, producedVisibleTimelineReply: Bool) {
        isDelegationInFlight = false
        suppressNextDelegationVoiceBubble = producedVisibleTimelineReply
    }

    private func handleRealtimePhaseChanged(_ nextPhase: VoiceCallPhase) {
        guard isActive, phase != .reconnecting else { return }
        if phase == .speaking && nextPhase != .speaking {
            gracefulHangup.realtimeTurnFinished()
        }
        phase = nextPhase
        if nextPhase == .listening {
            liveUserTranscript = ""
            liveAgentCaption = ""
        }
    }

    private func handleRealtimeConnectionClosed(_ reason: String, isRecoverable: Bool) {
        guard isActive else { return }
        if gracefulHangup.isPending {
            endCall()
            return
        }

        let sameConversation = boundViewModel?.currentConversationId?.toHexDashString() == activeConversationId
        let canAutoReconnect = isRealtimeFullDuplex
            && callStartedAt != nil
            && isRecoverable
            && !isAudioSessionInterrupted
            && !reconnectBackoffSeconds.isEmpty
            && boundViewModel != nil
            && boundSettingsStore != nil
            && sameConversation

        guard canAutoReconnect else {
            finishRealtimeDisconnect(reason)
            return
        }

        flushPendingRealtimeTranscriptsOnDisconnect()
        if reconnectTask != nil {
            reconnectAttemptError = reason
            detachRealtimeTransport()
            return
        }
        startRealtimeAutoReconnect(initialReason: reason)
    }

    private func finishRealtimeDisconnect(_ reason: String) {
        if isRealtimeFullDuplex { flushPendingRealtimeTranscriptsOnDisconnect() }
        cleanupRuntimeState(
            appendTimelineSummary: turnCount > 0,
            durationSeconds: elapsedSeconds,
            turns: turnCount,
            playDisconnectCue: true
        )
        presentationMode = .inlineTalkBar
        failInline(message: reason, requiresSettings: false)
    }

    /// Safely persists any in-flight spoken user or assistant fragment before tearing down
    /// the dropped transport so reconnect `initial_items` never loses the last half-sentence
    /// and never produces duplicate bubbles.
    private func flushPendingRealtimeTranscriptsOnDisconnect() {
        let sameConversationViewModel: ChatViewModel? = {
            guard let vm = boundViewModel,
                  vm.currentConversationId?.toHexDashString() == activeConversationId else { return nil }
            return vm
        }()

        let raw = pendingUserTranscript
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingUserMsgId = provisionalUserMessageId
        pendingUserTranscript = ""
        provisionalUserMessageId = nil
        liveUserTranscript = ""
        if !trimmed.isEmpty, let viewModel = sameConversationViewModel {
            if let existingUserMsgId {
                viewModel.updateRealtimeVoiceTranscriptMessage(id: existingUserMsgId, text: trimmed)
                turnCount += 1
            } else if viewModel.appendRealtimeVoiceTranscriptMessage(
                role: .user,
                text: trimmed,
                voiceCallId: activeCallId
            ) != nil {
                turnCount += 1
            }
        }

        let pendingAssistant = realtimeAssistantBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        realtimeAssistantBuffer = ""
        liveAgentCaption = ""
        if !pendingAssistant.isEmpty,
           !isDelegationInFlight,
           !suppressNextDelegationVoiceBubble,
           let viewModel = sameConversationViewModel {
            viewModel.appendRealtimeVoiceTranscriptMessage(
                role: .assistant,
                text: pendingAssistant,
                voiceCallId: activeCallId
            )
            turnCount = max(turnCount, 1)
        }

        isDelegationInFlight = false
        suppressNextDelegationVoiceBubble = false
    }

    private func startRealtimeAutoReconnect(initialReason: String) {
        let generation = callGeneration
        let delays = reconnectBackoffSeconds
        let totalAttempts = delays.count

        phase = .reconnecting
        errorMessage = nil
        clearFallbackNotice()
        activeStatusLine = VoiceCallReconnectPolicy.reconnectingStatusLine(attempt: 1, totalAttempts: totalAttempts)
        // The old peer stops audio during backoff, so a locked device needs time to rebuild it.
        if let handle = teardownHandle {
            handle.reconnectBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Amber voice reconnect") {
                [weak self, weak handle] in
                defer { handle?.endReconnectBackgroundTask() }
                guard let self, self.callGeneration == generation, self.phase == .reconnecting else { return }
                self.finishRealtimeDisconnect("后台重连已超时，请重新拨打。")
            }
        }
        // The cue acquires its audio-session activation before the old transport releases its own.
        cuePlayer.play(.reconnecting)
        detachRealtimeTransport()
        gracefulHangup.reset()
        levelMeter.inputLevel = 0
        levelMeter.outputLevel = 0

        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var lastErrorMessage: String?

            for (index, delaySeconds) in delays.enumerated() {
                let attempt = index + 1
                self.activeStatusLine = VoiceCallReconnectPolicy.reconnectingStatusLine(
                    attempt: attempt,
                    totalAttempts: totalAttempts
                )

                let delayMs = max(0, Int((delaySeconds * 1_000).rounded()))
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }

                guard !Task.isCancelled,
                      self.callGeneration == generation,
                      self.phase == .reconnecting else { return }
                guard let viewModel = self.boundViewModel,
                      let settings = self.boundSettingsStore,
                      viewModel.currentConversationId?.toHexDashString() == self.activeConversationId else {
                    self.endCall()
                    return
                }

                let nextTransport = self.makeTransport(
                    viewModel: viewModel,
                    sharedSettings: settings,
                    executionTarget: self.lastExecutionTarget,
                    isCloudMainDialogueActive: self.lastIsCloudMainDialogueActive,
                    generation: generation,
                    isReconnect: true
                )
                self.reconnectAttemptError = nil
                self.attachTransport(nextTransport, callGeneration: generation)
                nextTransport.setInputMuted(self.isMuted)

                do {
                    try await nextTransport.start()
                    guard !Task.isCancelled,
                          self.callGeneration == generation,
                          self.phase == .reconnecting else { return }
                    if let reason = self.reconnectAttemptError {
                        throw CodexRealtimeError.serverError(code: nil, message: reason)
                    }
                    guard viewModel.currentConversationId?.toHexDashString() == self.activeConversationId else {
                        self.endCall()
                        return
                    }
                    self.reconnectTask = nil
                    self.teardownHandle?.endReconnectBackgroundTask()
                    self.activeStatusLine = nil
                    self.errorMessage = nil
                    if self.isDelegationInFlight {
                        self.phase = .acting
                    } else if !self.realtimeAssistantBuffer.isEmpty {
                        self.phase = .speaking
                    } else {
                        self.phase = self.pendingUserTranscript.isEmpty ? .listening : .hearing
                    }
                    self.readyHapticToken &+= 1
                    self.cuePlayer.play(.ready)
                    return
                } catch {
                    guard !Task.isCancelled,
                          self.callGeneration == generation,
                          self.phase == .reconnecting else {
                        return
                    }
                    if self.transport === nextTransport {
                        self.flushPendingRealtimeTranscriptsOnDisconnect()
                        self.detachRealtimeTransport()
                    }
                    lastErrorMessage = self.reconnectAttemptError ?? error.localizedDescription
                    if self.reconnectAttemptError == nil, !VoiceCallReconnectPolicy.isRecoverable(error: error) {
                        break
                    }
                }
            }

            guard !Task.isCancelled,
                  self.callGeneration == generation,
                  self.phase == .reconnecting else {
                return
            }
            self.reconnectTask = nil
            self.finishRealtimeDisconnect(lastErrorMessage ?? initialReason)
        }
    }

    private func detachRealtimeTransport() {
        transportGeneration &+= 1
        let detachedTransport = transport
        transport = nil
        teardownHandle?.transport = nil
        detachedTransport?.stop()
    }

    private func makeRealtimeTransportBuildContext(
        viewModel: ChatViewModel,
        sharedSettings: IOSSharedSettingsStore,
        isReconnect: Bool
    ) -> RealtimeVoiceTransportBuildContext {
        let persona = CodexRealtimePromptBuilder.resolvePersonaContext(
            conversationId: activeConversationId,
            fallbackAgentName: agentDisplayName,
            sharedSettings: sharedSettings,
            soulStore: soulStore,
            specialistBotStore: specialistBotStore
        )
        let memoryContext = CodexRealtimePromptBuilder.resolveLocalMemoryContext(
            conversationId: activeConversationId,
            messages: viewModel.messages,
            sharedSettings: sharedSettings,
            allowsGlobalMemory: allowsGlobalMemoryProvider?(activeConversationId),
            records: memoryRecordsProvider?(),
            profile: memoryProfileProvider?()
        )
        let instructions = CodexRealtimePromptBuilder.buildInstructions(
            persona: persona,
            memoryContext: memoryContext,
            isReconnectContinuation: isReconnect
        )
        let initialItems = CodexRealtimePromptBuilder.buildInitialItems(from: viewModel.messages)
        return RealtimeVoiceTransportBuildContext(
            instructions: instructions,
            initialItems: initialItems,
            voice: sharedSettings.voiceSettings.codexRealtimeVoice,
            isReconnect: isReconnect
        )
    }

    private func makeTransport(
        viewModel: ChatViewModel,
        sharedSettings: IOSSharedSettingsStore,
        executionTarget: AmberComposerExecutionTarget,
        isCloudMainDialogueActive: Bool,
        generation: Int,
        isReconnect: Bool
    ) -> any VoiceCallTransport {
        if let customTransportFactory {
            return customTransportFactory()
        }
        if let customRealtimeTransportFactory,
           isReconnect || sharedSettings.voiceSettings.callEngineMode == .codexRealtime {
            let context = makeRealtimeTransportBuildContext(
                viewModel: viewModel,
                sharedSettings: sharedSettings,
                isReconnect: isReconnect
            )
            return customRealtimeTransportFactory(context)
        }
        if sharedSettings.voiceSettings.callEngineMode == .codexRealtime || isReconnect {
            let credentialProvider = IOSCodexRealtimeCredentialProvider(settingsStore: sharedSettings)
            let signalingClient = CodexRealtimeSignalingClient(credentialProvider: credentialProvider)
            let conversationID = activeConversationId
            let localHangup: (() -> String)?
            if isCloudMainDialogueActive || executionTarget.endpointRole != nil {
                // The mic belongs to this device even when the selected main brain is remote.
                localHangup = { [weak self] in
                    self?.endFromTool(conversationID: conversationID, expectedEpoch: generation, immediate: false)
                        ?? VoiceCallTool.result("not_in_call")
                }
            } else {
                localHangup = nil
            }
            let delegationExecutor = AmberMainBrainDelegationExecutor(
                viewModel: viewModel,
                executionTarget: executionTarget,
                isCloudMainDialogueActive: isCloudMainDialogueActive,
                localHangupForRemoteHost: localHangup
            )
            let context = makeRealtimeTransportBuildContext(
                viewModel: viewModel,
                sharedSettings: sharedSettings,
                isReconnect: isReconnect
            )
            return CodexRealtimeVoiceTransport(
                signalingClient: signalingClient,
                delegationExecutor: delegationExecutor,
                voice: context.voice,
                instructions: context.instructions,
                initialItems: context.initialItems
            )
        }
        return CascadedVoiceCallTransport(
            viewModel: viewModel,
            executionTarget: executionTarget,
            isCloudMainDialogueActive: isCloudMainDialogueActive
        )
    }

    private func attachTransport(_ targetTransport: any VoiceCallTransport, callGeneration generation: Int) {
        transportGeneration &+= 1
        let boundTransportGen = transportGeneration
        transport = targetTransport
        teardownHandle?.transport = targetTransport
        targetTransport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { [weak self] delta in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleAssistantTextDelta(delta)
            },
            onAssistantTurnCompleted: { [weak self] in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleAssistantTurnCompleted()
            },
            onAssistantTurnFailed: { [weak self] message in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleAssistantTurnFailed(message)
            },
            onStatusChanged: { [weak self] line, isActing in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleTransportStatusChanged(line: line, isActing: isActing)
            },
            onUserTranscriptDelta: { [weak self] id, delta in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeUserTranscriptDelta(delta, id: id)
            },
            onUserTurnCompleted: { [weak self] id, transcript in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeUserTurnCompleted(transcript, id: id)
            },
            onAssistantTranscriptCompleted: { [weak self] transcript, acknowledgement in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                if acknowledgement {
                    guard self.realtimeAssistantBuffer.isEmpty else { return }
                } else if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.realtimeAssistantBuffer = transcript
                }
                self.handleAssistantTurnCompleted(acknowledgement: acknowledgement)
            },
            onRealtimePhaseChanged: { [weak self] nextPhase in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimePhaseChanged(nextPhase)
            },
            onAudioLevelsChanged: { [weak self] inputLevel, outputLevel in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.levelMeter.inputLevel = inputLevel
                self.levelMeter.outputLevel = outputLevel
                if self.isRealtimeFullDuplex {
                    self.gracefulHangup.updateRealtimeOutput(level: outputLevel)
                }
            },
            onAudioRouteChanged: { [weak self] route in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.audioRoute = route
            },
            onConnectionClosed: { [weak self] reason in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeConnectionClosed(
                    reason,
                    isRecoverable: VoiceCallReconnectPolicy.isRecoverable(reason: reason)
                )
            },
            onDelegationStarted: { [weak self] itemId in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeDelegationStarted(itemId: itemId)
            },
            onDelegationFinished: { [weak self] itemId, producedVisibleTimelineReply in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeDelegationFinished(
                    itemId: itemId,
                    producedVisibleTimelineReply: producedVisibleTimelineReply
                )
            },
            onUnexpectedDisconnect: { [weak self] reason, isRecoverable in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleRealtimeConnectionClosed(
                    reason,
                    isRecoverable: isRecoverable && VoiceCallReconnectPolicy.isRecoverable(reason: reason)
                )
            },
            onAssistantTranscriptDelta: { [weak self] delta, acknowledgement in
                guard let self, self.callGeneration == generation, self.transportGeneration == boundTransportGen else { return }
                self.handleAssistantTextDelta(delta, acknowledgement: acknowledgement)
            }
        ))
    }

    private func handleAssistantTextDelta(_ delta: String, acknowledgement: Bool = false) {
        guard isActive, !delta.isEmpty else { return }
        if isRealtimeFullDuplex {
            gracefulHangup.realtimeTurnBegan()
            clearFallbackNotice()
            if !isDelegationInFlight && !acknowledgement {
                realtimeAssistantBuffer.append(delta)
                if phase != .speaking && phase != .reconnecting {
                    phase = .speaking
                    liveUserTranscript = ""
                }
            }
            let cleaned = SpeechTextNormalizer.normalizeForSpeech(delta)
            if !cleaned.isEmpty {
                liveAgentCaption = String((liveAgentCaption + cleaned).suffix(120))
            }
            return
        }
        if !hasReceivedTextInCurrentTurn {
            hasReceivedTextInCurrentTurn = true
            thinkingCueTask?.cancel()
            thinkingCueTask = nil
            phase = .speaking
            isTTSStillPlaying = true
            updatePipelineSpeakingGate()
            updateSpeakingASR()
        }
        let cleaned = SpeechTextNormalizer.normalizeForSpeech(delta)
        if !cleaned.isEmpty {
            liveAgentCaption = String((liveAgentCaption + cleaned).suffix(120))
        }
        if !isAudioSessionInterrupted { ttsPlayer.feedStreamingDelta(delta) }
        if let notice = ttsPlayer.fallbackNotice {
            showTransientFallbackNotice(notice)
        }
    }

    private func handleAssistantTurnCompleted(acknowledgement: Bool = false) {
        guard isActive else { return }
        if isRealtimeFullDuplex {
            gracefulHangup.realtimeTurnFinished()
            let finalText = realtimeAssistantBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            realtimeAssistantBuffer = ""
            liveAgentCaption = ""
            if isDelegationInFlight || acknowledgement {
                // Ack-filler spoken while Amber main brain is working: live caption only.
                if phase != .reconnecting { phase = isDelegationInFlight ? .acting : .listening }
                return
            }
            if phase != .reconnecting { phase = .listening }
            if suppressNextDelegationVoiceBubble {
                // Main brain already wrote the authoritative reply to the timeline;
                // let Realtime speak the concise summary without duplicating bubbles.
                suppressNextDelegationVoiceBubble = false
                return
            }
            if !finalText.isEmpty {
                turnCount = max(turnCount, 1)
                if let viewModel = boundViewModel,
                   viewModel.currentConversationId?.toHexDashString() == activeConversationId {
                    viewModel.appendRealtimeVoiceTranscriptMessage(
                        role: .assistant,
                        text: finalText,
                        voiceCallId: activeCallId
                    )
                }
            }
            return
        }
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        didAgentFinishStreamingText = true
        ttsPlayer.finishStreamingSession()
        if !ttsPlayer.isSpeaking && (phase == .thinking || phase == .acting || phase == .speaking) {
            handleTTSPlaybackFinishedAll()
        }
    }

    private func handleAssistantTurnFailed(_ message: String) {
        guard isActive else { return }
        if isRealtimeFullDuplex {
            guard phase != .reconnecting else { return }
            activeStatusLine = nil
            errorHapticToken &+= 1
            showTransientFallbackNotice(message)
            if !isDelegationInFlight && phase != .acting {
                phase = .listening
            }
            return
        }
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        ttsPlayer.interrupt(fadeOutMs: 0)
        errorMessage = message
        activeStatusLine = nil
        errorHapticToken &+= 1
        showTransientFallbackNotice(message)
        enterListeningState()
    }

    private func showTransientFallbackNotice(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        fallbackNoticeTask?.cancel()
        fallbackNotice = trimmed
        let delayMs = max(50, Int(fallbackNoticeAutoClearSeconds * 1000))
        fallbackNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            if self.fallbackNotice == trimmed {
                self.fallbackNotice = nil
            }
            self.fallbackNoticeTask = nil
        }
    }

    private func clearFallbackNotice() {
        fallbackNoticeTask?.cancel()
        fallbackNoticeTask = nil
        fallbackNotice = nil
    }

    private func handleTTSPlaybackFinishedAll() {
        isTTSStillPlaying = false
        guard isActive, didAgentFinishStreamingText else { return }
        gracefulHangup.finish(after: hasReceivedTextInCurrentTurn ? .zero : .milliseconds(800))
        fallbackNotice = ttsPlayer.fallbackNotice
        enterListeningState(autoStartASR: !isSpeakingASRActive)
    }

    private func updatePipelineSpeakingGate() {
        audioPipeline.setAgentSpeaking(phase == .speaking, allowAutoBargeIn: allowsAutomaticBargeIn)
    }

    private var allowsAutomaticBargeIn: Bool {
        audioPipeline.supportsAutomaticBargeIn &&
            VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: interruptMode, route: audioRoute)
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
            guard let self, !self.isAudioSessionInterrupted, self.phase.acceptsUserSpeech || self.isSpeakingASRActive else { return }
            self.asrService?.appendAudioBuffer(buffer)
        }
        audioPipeline.onInputLevelChanged = { [weak self] level in
            self?.levelMeter.inputLevel = level
        }
        audioPipeline.onSpeechActivityChanged = { [weak self] isSpeaking in
            guard let self, !self.isMuted,
                  self.phase.acceptsUserSpeech || self.isSpeakingASRActive,
                  self.interruptMode != .pushToTalk || self.isPushToTalkActive else { return }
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
            guard let self, self.isSpeakingASRActive else { return }
            self.detectedBargeIn = true
        }
        audioPipeline.onRouteChanged = { [weak self] route in
            guard let self else { return }
            self.audioRoute = route
            self.updatePipelineSpeakingGate()
            self.updateSpeakingASR()
        }
        audioPipeline.onSessionInterrupted = { [weak self] began in
            self?.handleAudioPipelineInterruption(began: began)
        }
    }

    private static let audioInterruptionStatusLine = "音频暂时中断，等待恢复…"

    private func handleAudioPipelineInterruption(began: Bool) {
        guard isActive, didStartCascadedAudioPipeline else { return }
        if began {
            resumeAudioAfterStart = false
            isAudioSessionInterrupted = true
            interruptionRecoveryTask?.cancel()
            interruptionRecoveryTask = nil
            asrRestartTask?.cancel()
            asrRestartTask = nil
            isSpeakingASRActive = false
            isPushToTalkActive = false
            asrService?.stopListening()
            if phase == .speaking {
                isTTSStillPlaying = false
                ttsPlayer.interrupt(fadeOutMs: 0)
            }
            activeStatusLine = Self.audioInterruptionStatusLine
            return
        }

        guard isAudioSessionInterrupted, interruptionRecoveryTask == nil else { return }
        if phase == .connecting {
            resumeAudioAfterStart = true
            return
        }
        let generation = callGeneration
        interruptionRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.audioPipeline.resumeAfterInterruption()
                guard !Task.isCancelled,
                      self.callGeneration == generation,
                      self.isActive else { return }
                self.interruptionRecoveryTask = nil
                self.isAudioSessionInterrupted = false
                if self.activeStatusLine == Self.audioInterruptionStatusLine {
                    self.activeStatusLine = nil
                }
                self.audioRoute = self.audioPipeline.currentRoute
                self.updatePipelineSpeakingGate()
                if self.phase == .speaking || self.phase == .listening || self.phase == .hearing || self.phase == .interrupted {
                    self.enterListeningState()
                }
            } catch {
                guard !Task.isCancelled,
                      self.callGeneration == generation,
                      self.isActive else { return }
                self.interruptionRecoveryTask = nil
                let shouldAppendSummary = self.turnCount > 0
                self.cleanupRuntimeState(
                    appendTimelineSummary: shouldAppendSummary,
                    durationSeconds: self.elapsedSeconds,
                    turns: self.turnCount
                )
                self.presentationMode = .inlineTalkBar
                self.failInline(message: "通话音频中断后未能恢复，请重试。", requiresSettings: false)
            }
        }
    }

    private func wireASRCallbacks() {
        asrService?.onPartialTranscript = { [weak self] partial in
            guard let self, !self.isAudioSessionInterrupted, self.phase.acceptsUserSpeech else { return }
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
            if self.interruptMode == .pushToTalk {
                self.enterListeningState(autoStartASR: false)
            } else if (self.phase.acceptsUserSpeech || self.isSpeakingASRActive) && !self.isMuted {
                self.asrRestartTask?.cancel()
                self.asrRestartTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard let self, !Task.isCancelled,
                          self.phase.acceptsUserSpeech || self.isSpeakingASRActive,
                          !self.isMuted, self.interruptMode != .pushToTalk else { return }
                    self.startASR()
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
        turns: Int = 0,
        playDisconnectCue: Bool = false
    ) {
        callGeneration &+= 1
        transportGeneration &+= 1
        activeCallUsesFullDuplexAudio = false
        gracefulHangup.reset()
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttemptError = nil
        teardownHandle?.removeAudioInterruptionObserver()
        teardownHandle?.endReconnectBackgroundTask()
        asrRestartTask?.cancel()
        asrRestartTask = nil
        submitTurnTask?.cancel()
        submitTurnTask = nil
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        isAudioSessionInterrupted = false
        resumeAudioAfterStart = false
        isSpeakingASRActive = false
        durationTimerTask?.cancel()
        durationTimerTask = nil
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        interruptedSettleTask?.cancel()
        interruptedSettleTask = nil
        clearFallbackNotice()
        pendingUserTranscript = ""
        provisionalUserMessageId = nil
        let finishedCallId = activeCallId
        activeCallId = nil
        realtimeAssistantBuffer = ""
        isDelegationInFlight = false
        suppressNextDelegationVoiceBubble = false
        isPushToTalkActive = false
        callStartedAt = nil
        asrService?.stopListening()
        asrService = nil
        transport?.stop()
        transport = nil
        cuePlayer.stop()
        if didStartCascadedAudioPipeline {
            didStartCascadedAudioPipeline = false
            ttsPlayer.interrupt(fadeOutMs: VoiceBargeInPolicy.interruptFadeOutMs)
            audioPipeline.stop()
        }
        if playDisconnectCue { cuePlayer.play(.disconnected) }
        levelMeter.inputLevel = 0
        levelMeter.outputLevel = 0

        if let owner = keepAliveOwner {
            VoiceCallRuntimeRegistry.shared.deactivate(conversationId: activeConversationId)
            keepAliveOwner = nil
            BackgroundAudioKeepAlive.shared.resume(for: owner)
        }
        teardownHandle = nil

        if appendTimelineSummary, let viewModel = boundViewModel,
           viewModel.currentConversationId?.toHexDashString() == activeConversationId {
            viewModel.appendVoiceCallSummaryMarker(
                durationSeconds: durationSeconds,
                turnCount: turns,
                voiceCallId: finishedCallId
            )
        }
        activeConversationId = nil
    }

    deinit {
        reconnectTask?.cancel()
        asrRestartTask?.cancel()
        submitTurnTask?.cancel()
        interruptionRecoveryTask?.cancel()
        durationTimerTask?.cancel()
        thinkingCueTask?.cancel()
        interruptedSettleTask?.cancel()
        fallbackNoticeTask?.cancel()
        if let handle = teardownHandle {
            Task { @MainActor in
                handle.teardown()
            }
        }
    }
}
