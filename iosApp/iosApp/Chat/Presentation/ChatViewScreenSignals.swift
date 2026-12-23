import SwiftUI
import Shared
import UIKit
import UniformTypeIdentifiers
import PhotosUI

@MainActor
final class ChatListSummaryScanCache {
    struct TailToolScanResult {
        let activeToolStep: ChatToolStepModel?
        let activeAvatarToolSlot: AmberPersonaMotionSlot?
        let failedToolStep: ChatToolStepModel?
    }

    var lastMessageIDsBox: ChatMessageIDSetBox?
    var lastBeforeLatestUserBox: ChatMessageIDSetBox?
    var lastMessageCount: Int = 0
    weak var lastTailMessage: UIMessage?
    var lastTailWasUser: Bool = false
    var cachedWebMountRecentUserTurnStartMillis: Int64?

    var lastTailWindow: [UIMessage] = []
    var lastFocusedWindow: [UIMessage] = []
    var lastMetadataEpoch: UInt64 = .max
    var cachedTailToolScan = TailToolScanResult(
        activeToolStep: nil,
        activeAvatarToolSlot: nil,
        failedToolStep: nil
    )

    func canReuseWebMountRecentUserTurnStartMillis(
        messages: [UIMessage],
        historySlice: ChatListSummaryHistoryCache.SummarySlice
    ) -> Bool {
        guard !messages.isEmpty else { return false }
        let tailIsUser = messages.last?.role == MessageRole.user
        // Fast path A: identical array or in-place non-user tail replacement.
        if messages.count == lastMessageCount,
           historySlice.messageIDsBox === lastMessageIDsBox,
           ((!lastTailWasUser && !tailIsUser) || messages.last === lastTailMessage) {
            return true
        }
        // Fast path B: single non-user message appended (user turn boundary untouched).
        if messages.count == lastMessageCount + 1,
           historySlice.messageIDsBeforeLatestUserBox === lastBeforeLatestUserBox,
           !tailIsUser {
            return true
        }
        return false
    }

    func recordWebMountScan(
        messages: [UIMessage],
        historySlice: ChatListSummaryHistoryCache.SummarySlice,
        millis: Int64?
    ) {
        lastMessageIDsBox = historySlice.messageIDsBox
        lastBeforeLatestUserBox = historySlice.messageIDsBeforeLatestUserBox
        lastMessageCount = messages.count
        lastTailMessage = messages.last
        lastTailWasUser = messages.last?.role == MessageRole.user
        cachedWebMountRecentUserTurnStartMillis = millis
    }
}

private struct UncheckedArtifactSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor @Observable
final class ChatArtifactIndexTaskController {
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored var isShelfOpen = false
    @ObservationIgnored private var olderMessages: [UIMessage] = []
    private(set) var olderMessageIDs = Set<String>()

    func schedule(
        conversationID: String?,
        store: IOSConversationStore,
        reason: ChatMessageUpdateReason,
        messageRevision: Int,
        messages: [UIMessage],
        widgetSettings: IOSGenerativeWidgetSettings,
        contentCache: ConversationArtifactContentCache,
        isForegroundRunning: Bool,
        allowArrival: Bool,
        onResult: @escaping @MainActor (ConversationArtifactIndex, String?, Int, Bool, Bool) -> Void
    ) {
        activeTask?.cancel()
        generation &+= 1
        let token = generation
        // Keep only the prefix outside the live window, and only while the shelf is open.
        // A branch change invalidates its selection; paging moves its suffix into the window.
        if !isShelfOpen || reason == .branchChange || reason == .conversationSwitch || reason == .initialLoad {
            clearHistory()
        } else if reason == .historyPrepended, let first = messages.first,
                  let boundary = olderMessages.lastIndex(where: { $0.id == first.id }) {
            olderMessageIDs.subtract(olderMessages[boundary...].map(ChatMessageProjector.messageId(for:)))
            olderMessages.removeSubrange(boundary...)
        }
        let loadHistory = isShelfOpen && olderMessages.isEmpty
            && store.currentConversationID?.toHexDashString() == conversationID
            && store.currentConversationID.map(store.hasOlder(for:)) == true
        let historySource = UncheckedArtifactSendableBox(loadHistory ? store.currentConversationID.map {
            (store.storage, $0, store.windowStartSeq(for: $0))
        } : nil)
        let cached = UncheckedArtifactSendableBox(olderMessages)
        let snapshotMessages = UncheckedArtifactSendableBox(messages)
        activeTask = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            let prefix: [UIMessage]
            if let (storage, id, before) = historySource.value {
                do {
                    let page = try await storage.loadOlderNodes(id: id, beforeSeq: before, limit: .max)
                    prefix = page.nodes.map(\.currentMessage)
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run { [weak self] in
                        guard self?.generation == token, store.currentConversationID == id else { return }
                        store.publishUserVisibleError(IOSUserVisibleError(
                            title: "产物架", message: "暂时无法读取早期消息，请重新打开产物架。", severity: .error
                        ))
                    }
                    return
                }
            } else {
                prefix = cached.value
            }
            guard !Task.isCancelled else { return }
            let loaded = historySource.value.map { _ in
                UncheckedArtifactSendableBox((prefix, Set(prefix.map(ChatMessageProjector.messageId(for:)))))
            }
            let items = UncheckedArtifactSendableBox(ChatRenderProbe.measureUsIfSlow("us:artifact-index", thresholdUs: 1_000) {
                ConversationArtifactIndex.make(
                    from: prefix + snapshotMessages.value,
                    widgetSettings: widgetSettings,
                    contentCache: contentCache
                )
            })
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                self.activeTask = nil
                if let loaded {
                    self.olderMessages = loaded.value.0
                    self.olderMessageIDs = loaded.value.1
                }
                onResult(items.value, conversationID, messageRevision, isForegroundRunning, allowArrival)
            }
        }
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        clearHistory()
    }

    private func clearHistory() {
        olderMessages = []
        if !olderMessageIDs.isEmpty { olderMessageIDs = [] }
    }
}

extension ChatView {

    func locateShelfSource(_ source: ConversationArtifactIndex.Source) -> Bool {
        guard let id = currentConversationIdString else { return false }
        if let anchor = ConversationArtifactIndex.anchor(
            for: source, conversationID: id, messages: viewModel.messages, requestToken: UUID()
        ) {
            requestedMessageAnchor = anchor
            return true
        }
        guard artifactIndexController.olderMessageIDs.contains(source.messageID) else {
            showArtifactError("原消息不在当前分支中，无法定位。")
            return false
        }
        let revision = conversationStore.conversationSwitchedRevision
        Task { @MainActor in
            while conversationStore.conversationSwitchedRevision == revision {
                let count = await viewModel.loadOlderPage()
                guard conversationStore.conversationSwitchedRevision == revision else { return }
                guard count > 0 else {
                    showArtifactError("暂时无法定位原消息，请稍后重试。")
                    return
                }
                if let anchor = ConversationArtifactIndex.anchor(
                    for: source, conversationID: id, messages: Array(viewModel.messages.prefix(count)), requestToken: UUID()
                ) {
                    requestedMessageAnchor = anchor
                    return
                }
            }
        }
        return true
    }

    func refreshArtifactShelf(reason: ChatMessageUpdateReason, messageRevision: Int? = nil) {
        let isReload = reason == .initialLoad || reason == .conversationSwitch || reason == .branchChange
            || reason == .settingsRefresh || reason == .historyPrepended
        let conversationID = currentConversationIdString
        let revision = messageRevision ?? viewModel.artifactUpdateSignal.revision
        let isForegroundRunning = scenePhase == .active && viewModel.artifactUpdateWasRunning
        let widgetSettings = IOSGenerativeWidgetSettings(sharedSettings.agentRuntime.generativeUi)
        let messages = viewModel.messages
        artifactIndexController.schedule(
            conversationID: conversationID,
            store: conversationStore,
            reason: reason,
            messageRevision: revision,
            messages: messages,
            widgetSettings: widgetSettings,
            contentCache: artifactContentCache,
            isForegroundRunning: isForegroundRunning,
            allowArrival: !isReload
        ) { items, targetConversationID, targetRevision, wasForegroundRunning, allowArrival in
            guard currentConversationIdString == targetConversationID,
                  targetRevision >= viewModel.artifactUpdateSignal.revision else { return }
            artifactShelf.update(
                items,
                conversationID: targetConversationID,
                isForegroundRunning: wasForegroundRunning,
                allowArrival: allowArrival
            )
        }
    }

    static func resolvedIsAtEmptyEpisodeBoundary(
        conversationId: String?,
        messages: [UIMessage],
        episodeStore: ChatEpisodeStore = .shared
    ) -> Bool {
        !episodeStore.episodes(for: conversationId).isEmpty
            && episodeStore.isAtEmptyBoundary(
                conversationId: conversationId,
                messages: messages
            )
    }

    func refreshChatListSummary(resetTitleSeed: Bool = false) {
        let messages = viewModel.messages
        let historySlice = summaryHistoryCache.resolve(
            messages: messages,
            conversationId: currentConversationIdString
        )
        let scanCache = summaryHistoryCache.scanCache
        let canReuseWebMount = scanCache.canReuseWebMountRecentUserTurnStartMillis(
            messages: messages,
            historySlice: historySlice
        )

        // Single reverse scan collects both the latest conversation message (for awaiting-chunk,
        // open-reasoning, and browser-task-title) and the 6th-most-recent user turn timestamp
        // when the user-turn prefix changed.
        var lastConversationMessage: UIMessage?
        var webMountMillis: Int64? = canReuseWebMount
            ? scanCache.cachedWebMountRecentUserTurnStartMillis
            : nil
        var userTurnsSeen = 0
        for message in messages.reversed() {
            if lastConversationMessage == nil, ChatMessageProjector.isConversationMessage(message) {
                lastConversationMessage = message
            }
            if !canReuseWebMount, userTurnsSeen < 6, message.role == MessageRole.user {
                userTurnsSeen += 1
                webMountMillis = ChatContextSnapshot.epochMillis(from: message.createdAt)
            }
            if lastConversationMessage != nil && (canReuseWebMount || userTurnsSeen >= 6) {
                break
            }
        }
        scanCache.recordWebMountScan(
            messages: messages,
            historySlice: historySlice,
            millis: webMountMillis
        )

        let awaitingFirstAssistantChunk = isStreamingFollowActive
            && lastConversationMessage?.role == MessageRole.user

        var lastAssistantHasOpenReasoning = false
        var browserTaskTitleCandidate: String?
        if let lastConv = lastConversationMessage, lastConv.role == MessageRole.assistant {
            let parts = ChatPreparedMessageIdentityCache.shared.identity(for: lastConv).cachedParts
            var lastWebMountTool: UIMessagePart.Tool?
            for part in parts {
                if !lastAssistantHasOpenReasoning,
                   let reasoning = part as? UIMessagePart.Reasoning,
                   reasoning.finishedAt == nil {
                    lastAssistantHasOpenReasoning = true
                } else if let tool = part as? UIMessagePart.Tool,
                          tool.toolName.hasPrefix("wm_") {
                    lastWebMountTool = tool
                }
            }
            if let lastWebMountTool {
                browserTaskTitleCandidate = ChatToolStepModel(tool: lastWebMountTool).title.nilIfBlank
            }
        }

        let focusedSlice = viewModel.focusedActiveTask.map { $0.generatedMessages.suffix(3) }
        let tailSlice = messages.suffix(3)
        let tailToolScan = Self.scanTailToolSignals(
            tailSlice: tailSlice,
            focusedSlice: focusedSlice,
            cache: scanCache
        )
        let taskCounts = taskCountCache.counts(messages: messages, isGenerationActive: viewModel.isGenerationActive)
        liveSummaryState.update(
            awaitingFirstAssistantChunk: awaitingFirstAssistantChunk,
            lastAssistantHasOpenReasoning: lastAssistantHasOpenReasoning,
            activeToolStep: tailToolScan.activeToolStep,
            activeAvatarToolSlot: tailToolScan.activeAvatarToolSlot,
            failedToolStep: tailToolScan.failedToolStep,
            browserTaskTitleCandidate: browserTaskTitleCandidate,
            inChatActiveTaskCount: taskCounts.active,
            inChatNeedsAttentionCount: taskCounts.needsAttention
        )

        var next = chatListSummary
        next.hasMessages = !messages.isEmpty
        next.webMountRecentUserTurnStartMillis = webMountMillis
        next.messageIDsBox = historySlice.messageIDsBox
        next.messageIDsBeforeLatestUserBox = historySlice.messageIDsBeforeLatestUserBox
        next.userMessageCount = historySlice.userMessageCount
        next.lastMessageID = historySlice.lastMessageID
        next.lastMessageIsAssistant = historySlice.lastMessageIsAssistant
        next.recapBranchID = conversationStore.currentRecapBranchID ?? ""
        next.isAtEmptyEpisodeBoundary = historySlice.isAtEmptyEpisodeBoundary
        if resetTitleSeed || next.firstUserTitleSeed == nil {
            let activeMessages = ChatEpisodeStore.shared.unsealedNonSystemMessages(
                for: currentConversationIdString,
                in: messages
            )
            let seedMessages = activeMessages.isEmpty ? messages : activeMessages
            next.firstUserTitleSeed = seedMessages.first(where: { $0.role == MessageRole.user })?
                .toText()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if next != chatListSummary {
            chatListSummary = next
        }
    }

    private static func scanTailToolSignals(
        tailSlice: ArraySlice<UIMessage>,
        focusedSlice: ArraySlice<UIMessage>?,
        cache: ChatListSummaryScanCache
    ) -> ChatListSummaryScanCache.TailToolScanResult {
        let metadataEpoch = ChatTimelineUpdates.partMetadataMutationEpoch
        // Verify live identity. Recycled addresses cannot stand in for previous messages.
        if cache.lastMetadataEpoch == metadataEpoch,
           cache.lastTailWindow.elementsEqual(tailSlice, by: { $0 === $1 }),
           cache.lastFocusedWindow.elementsEqual(focusedSlice ?? [], by: { $0 === $1 }) {
            return cache.cachedTailToolScan
        }

        func inspectMessage(
            _ message: UIMessage,
            needActiveStep: Bool,
            needFailedStep: Bool,
            bestSlot: inout AmberPersonaMotionSlot?,
            activeTool: inout UIMessagePart.Tool?,
            failedTool: inout UIMessagePart.Tool?
        ) {
            let parts = ChatPreparedMessageIdentityCache.shared.identity(for: message).cachedParts
            var hasAssistantReplyText = false
            for part in parts {
                if let text = part as? UIMessagePart.Text, text.text.contains(where: { !$0.isWhitespace }) {
                    hasAssistantReplyText = true
                    break
                }
            }
            for part in parts.reversed() {
                guard let tool = part as? UIMessagePart.Tool else { continue }
                if tool.output.isEmpty {
                    let excludedBackground: Bool
                    if hasAssistantReplyText {
                        let lower = tool.toolName.lowercased()
                        excludedBackground = lower.contains("subagent")
                            || lower.contains("cloud")
                            || lower.contains("background")
                    } else {
                        excludedBackground = false
                    }
                    if !excludedBackground {
                        if needActiveStep && activeTool == nil {
                            activeTool = tool
                        }
                        if bestSlot != .handoff,
                           let slot = AmberPersonaMotionSlot.classifyTool(
                            name: tool.toolName,
                            title: nil,
                            input: tool.input
                           ),
                           bestSlot == nil || slot.activePriority > bestSlot!.activePriority {
                            bestSlot = slot
                        }
                    }
                } else if needFailedStep && failedTool == nil {
                    if ChatToolOutputFormatter.analysis(for: tool).failureReason != nil {
                        failedTool = tool
                    }
                }
            }
        }

        var activeTool: UIMessagePart.Tool?
        var failedTool: UIMessagePart.Tool?
        var bestSlot: AmberPersonaMotionSlot?

        if let focusedSlice {
            for message in focusedSlice.reversed() {
                inspectMessage(
                    message,
                    needActiveStep: true,
                    needFailedStep: false,
                    bestSlot: &bestSlot,
                    activeTool: &activeTool,
                    failedTool: &failedTool
                )
            }
        }
        for message in tailSlice.reversed() {
            inspectMessage(
                message,
                needActiveStep: activeTool == nil,
                needFailedStep: failedTool == nil,
                bestSlot: &bestSlot,
                activeTool: &activeTool,
                failedTool: &failedTool
            )
            if activeTool != nil && failedTool != nil && bestSlot == .handoff {
                break
            }
        }

        let result = ChatListSummaryScanCache.TailToolScanResult(
            activeToolStep: activeTool.map(ChatToolStepModel.init(tool:)),
            activeAvatarToolSlot: bestSlot,
            failedToolStep: failedTool.map(ChatToolStepModel.init(tool:))
        )
        cache.lastMetadataEpoch = metadataEpoch
        cache.lastTailWindow = Array(tailSlice)
        cache.lastFocusedWindow = Array(focusedSlice ?? [])
        cache.cachedTailToolScan = result
        return result
    }

    /// Evaluates all currently pending tools in parallel using priority `handoff > searching > working`
    /// instead of tail-order scanning so concurrent tools do not mask cross-device or search activity.
    static func highestPriorityActiveAvatarToolSlot(
        messages: [UIMessage],
        focusedMessages: [UIMessage]? = nil
    ) -> AmberPersonaMotionSlot? {
        func bestSlot(in candidates: [UIMessage]) -> AmberPersonaMotionSlot? {
            var best: AmberPersonaMotionSlot?
            for message in candidates {
                let hasAssistantReplyText = message.parts.contains { part in
                    guard let text = part as? UIMessagePart.Text else { return false }
                    return text.text.contains { !$0.isWhitespace }
                }
                for part in message.parts {
                    guard let tool = part as? UIMessagePart.Tool, tool.output.isEmpty else { continue }
                    if hasAssistantReplyText {
                        let lower = tool.toolName.lowercased()
                        if lower.contains("subagent") || lower.contains("cloud") || lower.contains("background") {
                            continue
                        }
                    }
                    let slot = AmberPersonaMotionSlot.classifyTool(
                        name: tool.toolName,
                        title: nil,
                        input: tool.input
                    )
                    if let slot, best == nil || slot.activePriority > best!.activePriority {
                        best = slot
                        if best == .handoff { return .handoff }
                    }
                }
            }
            return best
        }
        let focusedBest = focusedMessages.flatMap(bestSlot(in:))
        if focusedBest == .handoff { return .handoff }
        let tailBest = bestSlot(in: Array(messages.suffix(3)))
        switch (focusedBest, tailBest) {
        case let (lhs?, rhs?):
            return lhs.activePriority >= rhs.activePriority ? lhs : rhs
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        case (nil, nil):
            return nil
        }
    }

    func refreshStreamingChatListSummary() {
        let last = viewModel.focusedActiveTask?.generatedMessages.last ?? viewModel.messages.last
        guard let last, last.role == .assistant else { return }
        if liveSummaryState.awaitingFirstAssistantChunk { liveSummaryState.awaitingFirstAssistantChunk = false }
        let hasOpenReasoning = last.parts.contains {
            guard let reasoning = $0 as? UIMessagePart.Reasoning else { return false }
            return reasoning.finishedAt == nil
        }
        if liveSummaryState.lastAssistantHasOpenReasoning != hasOpenReasoning {
            liveSummaryState.lastAssistantHasOpenReasoning = hasOpenReasoning
        }
    }

    /// 活动岛呈现的唯一入口：topIslandState 变化 → presentation（含 settle/terminalHold）。
    func syncIslandPresentation() {
        let now = ProcessInfo.processInfo.systemUptime
        let previous = islandPresentation ?? .idle(topIslandState)
        let next = ChatIslandPresentationReducer.stateChanged(
            prev: previous,
            next: topIslandState,
            failedToolID: liveSummaryState.failedToolStep?.id,
            now: now,
            reduceMotion: reduceMotion
        )
        guard next != previous else { return }
        islandPresentation = next
        guard let deadline = next.holdDeadline else { return }
        islandHoldToken &+= 1
        let token = islandHoldToken
        Task {
            try? await Task.sleep(for: .seconds(max(0, deadline - now)))
            guard !Task.isCancelled, token == islandHoldToken else { return }
            islandPresentation = ChatIslandPresentationReducer.timeout(
                prev: islandPresentation ?? .idle(topIslandState),
                now: ProcessInfo.processInfo.systemUptime
            )
        }
    }

    var conversationTitleForIsland: String {
        if let activeBot = activeSpecialistBot {
            return activeBot.name
        }
        let soulName = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSoulName = soulName.isEmpty ? "Amber" : soulName
        if MacGatewayStore.shared.connection != nil && MacGatewayStore.shared.isCloudMainDialogueSelected {
            return "\(resolvedSoulName) · 云端"
        }
        if !chatListSummary.isAtEmptyEpisodeBoundary {
            let storedTitle = conversationStore.currentTitle?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !storedTitle.isEmpty {
                return storedTitle.replacingOccurrences(of: "\n", with: " ")
            }
            if let firstUserText = chatListSummary.firstUserTitleSeed,
               !firstUserText.isEmpty {
                return firstUserText.replacingOccurrences(of: "\n", with: " ")
            }
        }
        if let activeHubTitle = AmberHubStore.shared.activeHub?.title,
           !activeHubTitle.isEmpty {
            return activeHubTitle
        }
        return resolvedSoulName
    }

    func compactIslandText(_ raw: String, limit: Int) -> String {
        ChatActivityIslandMapping.compactText(raw, limit: limit)
    }

    func islandTint(for step: ChatToolStepModel) -> ChatActivityIslandTint {
        switch step.state {
        case .failed:
            return .red
        case .done:
            return .green
        case .cancelled:
            return .neutral
        case .active:
            return step.visualKind.activeIslandTint
        }
    }

    var topIslandState: ChatActivityIslandState {
        .conversationTitle(conversationTitleForIsland)
    }

    /// Four-state live persona avatar routing for the top bar (idle / working / handoff / searching)
    /// while preserving legacy 4-row mood semantics (`idle` / `running` / `needsInput` / `blocked`).
    /// Evaluated inside an isolated avatar leaf view so `liveSummaryState` and `focusedActiveTask`
    /// (`runActivityRevision`) never invalidate `ChatView.body`.
    static func resolvePersonaAvatarState(
        context: ChatTopBarPersonaAvatarContext
    ) -> AmberPersonaAvatarRuntimeState {
        let viewModel = context.viewModel
        let liveSummaryState = context.liveSummaryState
        let focusedTask = viewModel.focusedActiveTask
        let activeStep = liveSummaryState.activeToolStep
        let focusedToolSlot = focusedTask.flatMap {
            AmberPersonaMotionSlot.classifyTool(name: $0.activeToolName, title: $0.activeToolTitle)
        }
        let summaryToolSlot = liveSummaryState.activeAvatarToolSlot
            ?? activeStep?.personaMotionSlot
            ?? AmberPersonaMotionSlot.classifyTool(name: activeStep?.tool?.toolName, title: activeStep?.title)
        let prioritizedToolSlot: AmberPersonaMotionSlot? = {
            switch (focusedToolSlot, summaryToolSlot) {
            case let (lhs?, rhs?):
                return lhs.activePriority >= rhs.activePriority ? lhs : rhs
            case let (lhs?, nil):
                return lhs
            case let (nil, rhs?):
                return rhs
            case (nil, nil):
                return nil
            }
        }()

        let isGeneratingOrBusy = viewModel.isGenerationActive
            || viewModel.isLoading
            || viewModel.completionFeedback.hasActiveOrDrainingRun
            || !viewModel.activeTaskRunIdsForCurrentConversation.isEmpty
            || viewModel.isBackgroundGenerationWaitingForForegroundResume
            || context.isWebBrowsing

        let mood: AmberAgentPersonaMood
        if viewModel.hasPendingUserGate {
            mood = .needsInput
        } else if context.showsTaskFailure && focusedTask == nil {
            mood = .blocked
        } else if isGeneratingOrBusy {
            mood = .running
        } else {
            mood = .idle
        }

        let slot = AmberPersonaMotionSlot.resolve(
            mood: mood,
            activeToolName: isGeneratingOrBusy ? (focusedTask?.activeToolName ?? activeStep?.tool?.toolName) : nil,
            activeToolTitle: isGeneratingOrBusy ? (focusedTask?.activeToolTitle ?? activeStep?.title) : nil,
            projectedToolSlot: isGeneratingOrBusy ? prioritizedToolSlot : nil,
            isCrossDeviceHandoff: context.isPresentingRemoteScreenPeek,
            isWebBrowsing: context.isWebBrowsing
        )
        return AmberPersonaAvatarRuntimeState(mood: mood, motionSlot: slot)
    }

    var personaAvatarState: AmberPersonaAvatarRuntimeState {
        let isWebBrowsing = displayedWebMountSession.map {
            $0.controlOwner == .agent || $0.status == IOSWebMountRuntimeStatus.loading.rawValue
        } ?? false
        return Self.resolvePersonaAvatarState(
            context: ChatTopBarPersonaAvatarContext(
                viewModel: viewModel,
                liveSummaryState: liveSummaryState,
                showsTaskFailure: showsTaskFailure,
                isPresentingRemoteScreenPeek: isPresentingRemoteScreenPeek,
                isWebBrowsing: isWebBrowsing,
                timelineScrollActivity: timelineScrollActivity
            )
        )
    }

    var timelineActivityState: ChatActivityIslandState {
        activeTimelinePresentation ?? .conversationTitle(conversationTitleForIsland)
    }

    var activeTimelinePresentation: ChatActivityIslandState? {
        if viewModel.hasPendingUserGate {
            return ChatActivityIslandState.activity(
                kind: .awaitingUser,
                title: IOSAppLocalization.string("等待确认", defaultValue: "等待确认"),
                detail: viewModel.pendingAskUser != nil
                    ? IOSAppLocalization.string("回答问题", defaultValue: "回答问题")
                    : (viewModel.pendingToolOutcomeUnknown != nil
                        ? IOSAppLocalization.string("确认操作结果", defaultValue: "确认操作结果")
                        : IOSAppLocalization.string("工具审批", defaultValue: "工具审批")),
                systemImage: "checkmark.circle",
                tint: .amber,
                toolID: pendingUserGateRequestID
            )
        }

        if viewModel.isBackgroundGenerationWaitingForForegroundResume {
            return ChatActivityIslandState.activity(
                kind: .waiting,
                title: IOSAppLocalization.string("正在恢复", defaultValue: "正在恢复"),
                detail: IOSAppLocalization.string(
                    "正在检查可安全恢复方式",
                    defaultValue: "正在检查可安全恢复方式"
                ),
                systemImage: "arrow.triangle.2.circlepath",
                tint: .amber
            )
        }

        if showsTaskFailure && viewModel.focusedActiveTask == nil {
            return ChatActivityIslandState.activity(
                kind: .waiting, title: IOSAppLocalization.string("任务未完成", defaultValue: "任务未完成"),
                systemImage: "exclamationmark.circle", tint: .red
            )
        }

        if let record = displayedWebMountSession {
            let toolID = "webmount:\(record.id)"
            if record.controlOwner == .user {
                return .activity(kind: .awaitingUser,
                                 title: IOSAppLocalization.string("浏览器等待你处理", defaultValue: "浏览器等待你处理"),
                                 systemImage: "person.crop.circle.badge.exclamationmark", tint: .amber, toolID: toolID)
            }
            if viewModel.focusedActiveTask == nil && record.needsReopen {
                return .activity(kind: .awaitingUser,
                                 title: IOSAppLocalization.string("浏览器需要重新打开", defaultValue: "浏览器需要重新打开"),
                                 systemImage: "arrow.clockwise", tint: .amber, toolID: toolID)
            }
            if viewModel.focusedActiveTask == nil && record.status == IOSWebMountRuntimeStatus.failed.rawValue {
                return .activity(kind: .waiting,
                                 title: IOSAppLocalization.string("浏览失败", defaultValue: "浏览失败"),
                                 systemImage: "exclamationmark.triangle", tint: .red, toolID: toolID)
            }
        }

        if viewModel.contextCompactState.isVisible && viewModel.contextCompactState.status != .completed {
            let summary = viewModel.contextCompactState.summary
            let title = summary.isEmpty ? "正在准备上下文" : compactIslandText(summary, limit: 18)
            return ChatActivityIslandState.activity(
                kind: .waiting,
                title: title,
                systemImage: "text.badge.checkmark", tint: .amber
            )
        }

        if let task = viewModel.focusedActiveTask {
            if task.isQueuedForConcurrencySlot {
                return ChatActivityIslandState.activity(
                    kind: .waiting, title: IOSAppLocalization.string("等待执行", defaultValue: "等待执行"),
                    systemImage: "clock", tint: .amber
                )
            }
            switch task.activityStage {
            case .thinking:
                return ChatActivityIslandState.activity(
                    kind: .thinking, title: "正在思考",
                    systemImage: "brain.head.profile", tint: .amber
                )
            case .generating:
                if let step = liveSummaryState.activeToolStep {
                    return ChatActivityIslandState.activity(
                        kind: step.visualKind.isImageTool ? .image : .tool,
                        title: compactIslandText(ChatToolStepModel.runningActivityTitle(step.title), limit: 18),
                        detail: step.detail.map { compactIslandText($0, limit: 20) },
                        systemImage: step.systemImage, tint: islandTint(for: step), toolID: step.id
                    )
                }
                return ChatActivityIslandState.activity(
                    kind: .generating, title: IOSAppLocalization.string("正在整理回复", defaultValue: "正在整理回复"),
                    systemImage: "text.bubble", tint: .accent
                )
            case .failed:
                return ChatActivityIslandState.activity(
                    kind: .waiting, title: IOSAppLocalization.string("任务未完成", defaultValue: "任务未完成"),
                    systemImage: "exclamationmark.circle", tint: .red
                )
            case .runningTool:
                if let title = task.activeToolTitle {
                    return ChatActivityIslandState.activity(
                        kind: .tool, title: title,
                        systemImage: "wrench.and.screwdriver", tint: .amber
                    )
                }
                if let step = liveSummaryState.activeToolStep,
                   task.activeToolName == nil || step.tool?.toolName == task.activeToolName {
                    return ChatActivityIslandState.activity(
                        kind: step.visualKind.isImageTool ? .image : .tool,
                        title: compactIslandText(ChatToolStepModel.runningActivityTitle(step.title), limit: 18),
                        detail: step.detail.map { compactIslandText($0, limit: 20) },
                        systemImage: step.systemImage, tint: islandTint(for: step), toolID: step.id
                    )
                }
                if let name = task.activeToolName {
                    return ChatActivityIslandState.activity(
                        kind: .tool, title: ChatToolStepModel.runningActivityTitle(ChatToolStepModel.friendlyToolTitle(name, executed: false)),
                        systemImage: "wrench.and.screwdriver", tint: .amber
                    )
                }
                return ChatActivityIslandState.activity(
                    kind: .waiting, title: IOSAppLocalization.string("正在执行工具", defaultValue: "正在执行工具"),
                    systemImage: "wrench.and.screwdriver", tint: .amber
                )
            default:
                return ChatActivityIslandState.activity(
                    kind: .thinking, title: "正在思考",
                    systemImage: "brain.head.profile", tint: .amber
                )
            }
        }

        if let record = displayedWebMountSession,
           record.controlOwner == .agent || record.status == IOSWebMountRuntimeStatus.loading.rawValue {
            return .activity(kind: .tool,
                             title: IOSAppLocalization.string("正在浏览网页", defaultValue: "正在浏览网页"), systemImage: "globe",
                             tint: .amber, toolID: "webmount:\(record.id)")
        }

        if (viewModel.isGenerationActive || viewModel.isLoading), let step = liveSummaryState.activeToolStep {
            return ChatActivityIslandState.activity(
                kind: step.visualKind.isImageTool ? .image : .tool,
                title: compactIslandText(ChatToolStepModel.runningActivityTitle(step.title), limit: 18),
                detail: step.detail.map { compactIslandText($0, limit: 20) },
                systemImage: step.systemImage,
                tint: islandTint(for: step),
                toolID: step.id
            )
        }

        if viewModel.isRecognizingImages {
            return ChatActivityIslandState.activity(
                kind: .image,
                title: IOSAppLocalization.string("识别图片", defaultValue: "识别图片"),
                detail: viewModel.visionRecognitionImageCount > 1
                    ? IOSAppLocalization.formatted(
                        "共 %lld 张",
                        defaultValue: "共 %lld 张",
                        arguments: [Int64(viewModel.visionRecognitionImageCount)]
                    ) : nil,
                systemImage: "viewfinder",
                tint: .cyan
            )
        }

        if liveSummaryState.awaitingFirstAssistantChunk ||
            (viewModel.isLoading && viewModel.pendingDeferredGenerationAnchorId != nil) {
            return ChatActivityIslandState.activity(
                kind: .thinking,
                title: IOSAppLocalization.string("正在思考", defaultValue: "正在思考"),
                systemImage: "brain.head.profile",
                tint: .amber
            )
        }

        if viewModel.isGenerationActive {
            if liveSummaryState.lastAssistantHasOpenReasoning {
                return ChatActivityIslandState.activity(
                    kind: .thinking,
                    title: IOSAppLocalization.string("正在思考", defaultValue: "正在思考"),
                    systemImage: "brain.head.profile",
                    tint: .amber
                )
            }
            return ChatActivityIslandState.activity(
                kind: .generating,
                title: IOSAppLocalization.string("正在生成回复", defaultValue: "正在生成回复"),
                systemImage: "text.bubble",
                tint: .accent
            )
        }

        return nil
    }

    var currentTimelineActivity: ChatTimelineActivity? {
        guard let presentation = activeTimelinePresentation else { return nil }
        if let deferredAnchor = viewModel.pendingDeferredGenerationAnchorId {
            return ChatTimelineActivity(
                anchorMessageID: deferredAnchor,
                hasAssistant: false,
                presentation: presentation,
                tool: nil,
                taskSlot: nil,
                plannedStages: [],
                stagePlanStartedUptime: nil,
                liveReasoningSummary: nil,
                tracksTaskLiveness: false,
                showsThought: false
            )
        }
        let task = viewModel.focusedActiveTask
        let assistant = task?.generatedMessages.last(where: { candidate in
            guard candidate.role == .assistant else { return false }
            let id = ChatMessageProjector.messageId(for: candidate)
            // A live assistant can be spliced before the next structural summary refresh.
            return viewModel.currentRun.state.liveTaskTailMessageIds.contains(id) || chatListSummary.messageIDs.contains(id)
        })
        guard let rawAnchor = (showsTaskFailure && task == nil ? failureMessageID : nil)
            ?? assistant.map(ChatMessageProjector.messageId(for:))
            ?? task?.anchorUserMessageId ?? chatListSummary.lastMessageID else { return nil }
        let (anchor, hasAssistant) = chatListSummary.timelineActivityAnchor(
            rawAnchor: rawAnchor,
            hasAssistant: assistant != nil,
            isTargetedFollowup: viewModel.selectedFollowupRunId != nil
        )
        let tool: UIMessagePart.Tool?
        if let step = liveSummaryState.activeToolStep,
           (presentation.kind == .tool || presentation.kind == .image),
           task?.activeToolName == nil || task?.activeToolName == step.tool?.toolName {
            tool = step.tool
        } else {
            tool = nil
        }
        let tracksTaskLiveness = task != nil && task?.isQueuedForConcurrencySlot == false &&
            !viewModel.hasPendingUserGate && !viewModel.isBackgroundGenerationWaitingForForegroundResume &&
            !(viewModel.contextCompactState.isVisible && viewModel.contextCompactState.status != .completed) &&
            presentation.tint != .red
        let showsThought = tracksTaskLiveness &&
            (presentation.kind == .thinking || (presentation.kind == .waiting && presentation.title == "正在思考"))
        return ChatTimelineActivity(anchorMessageID: anchor, hasAssistant: hasAssistant,
                                    presentation: presentation, tool: tool, taskSlot: task,
                                    plannedStages: task?.plannedActivityStages ?? [],
                                    stagePlanStartedUptime: task?.stagePlanStartedUptime,
                                    liveReasoningSummary: task?.liveReasoningSummary,
                                    tracksTaskLiveness: tracksTaskLiveness, showsThought: showsThought)
    }

    var pendingUserGateRequestID: String? {
        [viewModel.pendingAskUser?.id, viewModel.pendingMemoryApproval?.id,
         viewModel.pendingSearchApproval?.id, viewModel.pendingWebMountApproval?.id,
         viewModel.pendingWorkspaceApproval?.id, viewModel.pendingIshHandoffApproval?.id,
         viewModel.pendingMcpApproval?.id, viewModel.pendingCouncilApproval?.id,
         viewModel.pendingRecipeApproval?.id, viewModel.pendingToolOutcomeUnknown?.toolCallId]
            .compactMap { $0 }.first
    }

    func handleIslandTap(_ presentation: ChatIslandPresentation) {
        if let record = displayedWebMountSession,
           presentation.displayedState.toolID == "webmount:\(record.id)" {
            openWebMountSession(sessionId: record.id)
            return
        }
        if presentation.displayedState.kind == .tool {
            isPresentingDuetTasks = true
            return
        }
        guard let conversationID = currentConversationIdString else { return }
        switch ChatIslandNavigation.target(
            for: presentation, conversationID: conversationID, messages: viewModel.messages,
            pendingRequestID: pendingUserGateRequestID, requestToken: UUID()
        ) {
        case .none: break
        case .bottom:
            scrollToBottomSource = .button
            scrollToBottomTrigger &+= 1
        case .anchor(let anchor):
            requestedMessageAnchor = anchor
        case .pendingGate:
            guard viewModel.hasPendingUserGate else { return }
            dismissKeyboard()
            composerState.gateHighlightRequest = UUID()
        }
    }

    func openActivityConversation(_ id: String) async -> Bool {
        let opened = await openSubAgentSourceConversation(id)
        conversationActivityCenter.didOpenConversation(
            id: id, succeeded: opened, isTranscript: opened && currentConversationIdString != id
        )
        if !opened && conversationStore.lastUserVisibleError == nil {
            conversationStore.publishUserVisibleError(IOSUserVisibleError(
                title: "无法打开对话", message: "该对话已不存在或暂时无法读取。", severity: .warning
            ))
        }
        return opened
    }

    func handleChatListAction(_ action: ChatListAction) {
        switch action {
        case let .regenerate(messageId):
            viewModel.regenerate(messageId: messageId)
        case let .requestEdit(messageId, currentText):
            guard viewModel.editableMessageIndex(for: messageId) != nil else { return }
            messageEditDraft = ChatMessageEditDraft(messageId: messageId, text: currentText)
        case let .edit(messageId, newText):
            viewModel.editMessage(messageId: messageId, newText: newText)
        case let .delete(messageId):
            pendingDeleteMessageId = messageId
        case let .selectVariant(messageId, variantIndex):
            viewModel.selectVariant(messageId: messageId, variantIndex: variantIndex)
        case let .generativeWidget(prompt):
            guard !viewModel.isGenerationActive else { return }
            viewModel.inputText = prompt
            latestViewportState.value.followPaused = false
            viewModel.sendMessage(startsGenerationAfterInsertion: true)
        case let .modifyGeneratedImage(urlString, prompt, aspectRatio):
            guard !viewModel.isGenerationActive else { return }
            latestViewportState.value.followPaused = false
            viewModel.modifyGeneratedImage(
                sourceImageURL: urlString,
                prompt: prompt,
                aspectRatio: aspectRatio
            )
        case let .openMiniApp(appId):
            router.navigate(to: .miniAppRunner(appId: appId))
        case .openMiniApps:
            router.navigate(to: .miniApps)
        case let .openSubagentConversation(id):
            router.navigate(to: .subAgentConversation(id: id))
        case let .openToolDetail(tool):
            duetSelectedToolTarget = ToolDetailTarget(tool: tool)
        case let .retryVoiceMinutes(id):
            viewModel.retryVoiceMinutes(id)
        case let .openVoiceCallTranscript(summary):
            let entries = ChatVoiceCallMetadata.transcriptEntries(
                forCallId: summary.callId,
                in: viewModel.messages
            )
            let resolvedAgentName = activeSpecialistBot?.name
                ?? AgentSoulStore.shared.displayName
            selectedVoiceCallSheet = VoiceCallTranscriptSheetTarget(
                summary: summary,
                entries: entries,
                agentDisplayName: resolvedAgentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? AgentSoulStore.defaultDisplayName
                    : resolvedAgentName
            )
        case let .openLocalQuote(conversationID, messageID):
            guard conversationID == currentConversationIdString else { return }
            requestedMessageAnchor = ChatMessageAnchor(conversationID: conversationID, messageID: messageID, requestToken: UUID())
        case let .quoteScopedCloudMessage(draft):
            let cloud = MacGatewayStore.shared
            guard draft.scope == MacGatewayDialogueReadScope(store: cloud, conversationId: currentConversationIdString) else { return }
            _ = composerState.takeUnifiedMacTarget()
            composerState.localPendingReplyTo = nil
            composerState.scopedCloudReply = draft
            cloud.composerExecutionTarget = .cloud
            composerState.isInputFocused = true
        case let .quoteReply(reply):
            composerState.scopedCloudReply = nil
            let convId = conversationStore.currentConversation?.id.toHexDashString() ?? reply.conversationId
            composerState.localPendingReplyTo = MacGatewayCloudDialogueReplyTo(
                conversationId: convId,
                originLedgerId: "local:\(convId)",
                eventId: reply.eventId,
                role: reply.role,
                preview: reply.preview
            )
        case let .toggleLocalReaction(messageId, emoji):
            let convId = conversationStore.currentConversation?.id.toHexDashString() ?? "local"
            conversationStore.interactionStore.toggleLocalUserReaction(
                emoji: emoji,
                for: messageId,
                in: convId
            )
        case .primaryConfiguration:
            openPrimaryConfigurationAction()
        case .modelDefaults:
            openModelDefaults()
        }
    }

    func openPrimaryConfigurationAction() {
        switch configurationIssue {
        case .some(.missingModel):
            openModelDefaults()
        case .some(.missingAPIKey), .some(.invalidBaseURL), .some(.missingProvider),
             .some(.unsupportedProvider), .some(.codexNotSignedIn), .some(.chatGptSiwcNotSignedIn), .some(.grokNotSignedIn),
             .some(.geminiNotSignedIn), .some(.providerDisabled), .none:
            router.navigate(to: .providers)
        }
    }

    func openModelDefaults() {
        router.navigate(to: .modelDefaults)
    }

    @discardableResult
    func repairCurrentChatModelIfNeeded() -> Bool {
        sharedSettings.repairCurrentChatModelIfNeeded(settingsStore)
    }

    func popoverBinding(for panel: ComposerPanel) -> Binding<Bool> {
        Binding(
            get: { composerState.activeComposerPanel == panel },
            set: { isPresented in
                if isPresented {
                    composerState.activeComposerPanel = panel
                } else if composerState.activeComposerPanel == panel {
                    composerState.activeComposerPanel = nil
                }
            }
        )
    }

    var isStreamingFollowActive: Bool {
        viewModel.isGenerationActive || viewModel.isLoading
    }

    func dismissKeyboard() {
        ChatRenderProbe.record("keyboard-dismiss")
        ChatRenderProbe.measureUs("us:keyboard-dismiss") {
            _ = composerInputController.resignFirstResponderIfNeeded()
            if composerState.isInputFocused {
                composerState.isInputFocused = false
            }
        }
    }

    func applyCollectionViewportState(_ newState: ChatViewportState) {
        latestViewportState.value = newState
        // ChatScrollToBottomOverlay 独立观察 scrollToBottomState.isVisible；
        // 避免拖拽/惯性/跨回底阈值时触发整棵 ChatView（顶栏、输入栏、时间线外壳）重算。
        scrollToBottomState.setVisibleDeferred(newState.showScrollToBottom)
        topBarDynamicSignals.updateViewportScrolledOffBottom(!newState.isAtBottom)
    }

}
