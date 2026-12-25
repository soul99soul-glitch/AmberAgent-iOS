import Foundation
import CryptoKit
import Observation
import OSLog
import SwiftUI
@preconcurrency import Shared

extension ChatViewModel {

    func enqueueSteerMessage(text: String, targetRunId: String? = nil, consumesComposer: Bool = true, routing: Bool = false, interruptTools: Bool = false,
                             in target: ChatConversationRun? = nil) -> Bool {
        let run = target ?? currentRun
        guard run === currentRun || !consumesComposer else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = consumesComposer ? pendingImages : []
        let selectedFile = consumesComposer ? pendingSelectedFilePreview : nil
        guard !trimmed.isEmpty || !images.isEmpty || selectedFile != nil else { return false }
        let state = run.state
        if run === currentRun {
            guard isGenerationActive else { return false }
        } else {
            guard let id = state.conversationId, isGenerationActive(conversationId: id) else { return false }
        }
        ensureSteerQueueLoaded(state: state)
        if !routing { state.clearChildResultWait() }
        let entry = IOSSteerQueueEntry(
            id: UUID().uuidString, text: trimmed, createdAt: Date(),
            images: images.map { IOSSteerQueueImage(dataUrl: $0.dataUrl, previewData: $0.previewData) },
            selectedFile: selectedFile.map(IOSSteerQueuedFile.init), targetRunId: targetRunId,
            status: routing ? .routing : .received
        )
        if let slot = targetRunId.flatMap(run.slot(forRunId:)), slot.isActiveOrQueued, !trimmed.isEmpty {
            slot.personaFollowupID = entry.id
            refreshPersonaStatus(for: slot, latest: trimmed, addition: true)
        }
        state.steerQueue.append(entry)
        inboxIO.persistQueue(state.steerQueue, for: state.conversationId)
        if consumesComposer {
            ChatUserSendEntranceGate.arm("local-user:\(entry.messageId)")
        }
        projectQueuedEntry(entry, receipt: routing ? nil : "queued", state: state, reason: .userAppend)
        if RingReadout.submission != nil, let message = state.messages.last, message.id.toHexDashString() == entry.messageId {
            RingReadout.shared.trackLocal(message)
        }
        Task { @MainActor [weak self] in
            guard state.pendingAssistantRegeneration == nil else { return }
            _ = await self?.persistMessages(state: state)
        }
        if !routing { signalSteer(for: entry, state: state, interruptTools: interruptTools) }
        if consumesComposer {
            inputText = ""
            invalidateSuggestionRequest()
            chatSuggestions = []
            pendingSelectedFilePreview = nil
            clearPendingImages()
            selectedFileContextError = nil
            state.selectedFollowupRunId = nil
        }
        return true
    }

    func signalSteer(for entry: IOSSteerQueueEntry, state: ChatConversationRunState, interruptTools: Bool = false) {
        let hasAttachments = !entry.images.isEmpty || entry.selectedFile != nil
        let immediateInterrupt = interruptTools || ChatInboundTurnTriage.requiresImmediateInterrupt(
            text: entry.text,
            attachments: hasAttachments
        )
        if let target = entry.targetRunId {
            let slot = runRegistry.existingRun(for: state.conversationId)?.slot(forRunId: target)
            if immediateInterrupt {
                slot?.interjections.signal()
                IOSChatBackgroundGenerationCoordinator.shared.interjectionSignal(runId: target)?.signal()
            } else {
                // Supplemental constraint: never abort an in-flight tool batch.
                // If a tool is currently executing, let it finish and inject at the post-tool
                // model round boundary; if the model stream is waiting, wake only the model boundary.
                if slot?.activityStage != .runningTool {
                    slot?.interjections.signalModelBoundaryOnly()
                }
                IOSChatBackgroundGenerationCoordinator.shared.interjectionSignal(runId: target)?.signalModelBoundaryOnly()
            }
        }
        if let id = state.conversationId?.toHexDashString() {
            Task { await inboxIO.signal(conversationIdHex: id) }
        }
    }

    /// 撤销一条排队消息；同步更新 sidecar（exactly once）。
    func removeSteerMessage(id: String) {
        restoreSteerMessageToComposer(id: id)
    }

    /// 工具循环边界消费：出队全部排队消息 → 作为真实 user 消息上屏并按既有路径
    /// 持久化进会话，返回生成的消息供下一轮 upload 折入。队列为空或 run 不属于
    /// 当前会话时零操作（不同会话的队列不串）。
    @discardableResult
    func drainSteerQueue(conversationId: KotlinUuid?) async -> [UIMessage] {
        guard isCurrentConversation(conversationId) else { return [] }
        return await drainSteerQueue(state: currentRun.state)
    }

    func drainSteerQueue(state: ChatConversationRunState) async -> [UIMessage] {
        ensureSteerQueueLoaded(state: state)
        return await commitSteerQueueEntries(state.steerQueue.filter { $0.status == .received && $0.targetRunId == nil }, state: state)
    }

    /// Keep the sidecar authoritative until the conversation contains this batch.
    /// Stable IDs make a successful write followed by an interrupted dequeue safe to replay.
    func commitSteerQueueEntries(
        _ entries: [IOSSteerQueueEntry], state: ChatConversationRunState
    ) async -> [UIMessage] {
        // A regenerated answer owns its variant transaction until terminal commit.
        // Inbound user/report messages must not prematurely close that transaction.
        guard !entries.isEmpty else { return [] }
        while state.isCommittingSteerQueue {
            await withCheckedContinuation { state.steerCommitWaiters.append($0) }
        }
        // A terminal continuation can rebind pending input while another slot is saving.
        let entries = entries.filter { entry in
            state.steerQueue.contains { $0.id == entry.id && $0.targetRunId == entry.targetRunId && $0.status == .received }
        }
        guard !Task.isCancelled, state.pendingAssistantRegeneration == nil, !entries.isEmpty else { return [] }
        state.isCommittingSteerQueue = true
        defer {
            state.isCommittingSteerQueue = false
            let waiting = state.steerCommitWaiters
            state.steerCommitWaiters.removeAll()
            for waiter in waiting { waiter.resume() }
            let restoreTargets = state.steerQueueRestoreTargetsAfterCommit
            if !restoreTargets.isEmpty {
                state.steerQueueRestoreTargetsAfterCommit = []
                restoreSteerQueueLeftoverToComposer(state: state, targetRunIds: restoreTargets)
            }
        }
        let drained = entries.map { queuedUserMessage($0, receipt: "applied") }
        for entry in entries { projectQueuedEntry(entry, receipt: "applied", state: state) }
        guard await persistMessages(state: state) else {
            for entry in entries {
                let cancelled = state.steerQueue.first(where: { $0.id == entry.id })?.status == .cancelled
                projectQueuedEntry(entry, receipt: cancelled ? "not_applied" : "queued", state: state)
            }
            return []
        }
        let consumedIds = Set(entries.filter { entry in
            state.steerQueue.first(where: { $0.id == entry.id })?.status == .received
        }.map(\.id))
        state.steerQueue.removeAll { consumedIds.contains($0.id) }
        inboxIO.persistQueue(state.steerQueue, for: state.conversationId)
        if isCurrentConversation(state.conversationId) {
            invalidateSuggestionRequest()
            chatSuggestions = []
            selectedFileContextError = nil
        }
        return drained.filter { message in entries.contains { consumedIds.contains($0.id) && $0.messageId == message.id.toHexDashString() } }
    }

    /// run 终态：成功则出队头一条上屏并自动开下一轮；取消/失败则回填 composer。
    func handleSteerQueueAtRunTerminal(for conversationId: KotlinUuid?, autoContinue: Bool) {
        guard isCurrentConversation(conversationId) else { return }
        handleSteerQueueAtRunTerminal(state: currentRun.state, autoContinue: autoContinue)
    }

    func handleSteerQueueAtRunTerminal(
        state: ChatConversationRunState,
        autoContinue: Bool,
        completedIds: Set<String> = []
    ) {
        ensureSteerQueueLoaded(state: state)
        if let selected = state.selectedFollowupRunId, completedIds.contains(selected) {
            state.selectedFollowupRunId = nil
        }
        if !autoContinue { state.steerQueueAutoContinueTask?.cancel() }
        guard state.steerQueue.contains(where: { entry in
            entry.status == .received && (entry.targetRunId == nil || entry.targetRunId.map(completedIds.contains) == true)
        }) else { return }
        if autoContinue {
            let predecessor = state.steerQueueAutoContinueTask
            state.terminalContinuationCount += 1
            state.steerQueueAutoContinueTask = Task { @MainActor [weak self] in
                await predecessor?.value
                defer {
                    state.terminalContinuationCount -= 1
                    if state.terminalContinuationCount == 0 { state.steerQueueAutoContinueTask = nil }
                }
                await self?.sendNextSteerQueueEntry(state: state, completedIds: completedIds)
            }
            return
        }
        restoreSteerQueueLeftoverToComposer(state: state)
    }

    /// 出队头一条 → 上屏 →（若开启自动生成）立刻开下一轮。剩余同任务补充重绑到续答槽位。
    private func sendNextSteerQueueEntry(state: ChatConversationRunState, completedIds: Set<String> = []) async {
        guard let entry = state.steerQueue.first(where: {
            $0.status == .received && ($0.targetRunId == nil || $0.targetRunId.map(completedIds.contains) == true)
        }) else { return }
        let prompt = Self.promptText(
            userText: entry.text,
            selectedFilePreview: entry.selectedFile?.asSelectedDocument
        )
        let digest = chatInputDigest(for: prompt.isEmpty ? "[image]" : prompt)
        guard !Task.isCancelled,
              !(await commitSteerQueueEntries([entry], state: state)).isEmpty,
              !Task.isCancelled else { return }
        let run = runRegistry.current(for: state.conversationId)
        let continuationSlot = startInterjectionTask(entry, in: run, digest: digest)
        if !completedIds.isEmpty {
            var didUpdate = false
            for index in state.steerQueue.indices where [.received, .routing].contains(state.steerQueue[index].status) {
                if let target = state.steerQueue[index].targetRunId, completedIds.contains(target) {
                    state.steerQueue[index].targetRunId = continuationSlot?.runId
                    didUpdate = true
                }
            }
            if didUpdate {
                inboxIO.persistQueue(state.steerQueue, for: state.conversationId)
            }
        }
    }

    @discardableResult
    func startInterjectionTask(_ entry: IOSSteerQueueEntry, in run: ChatConversationRun, digest: String,
                               phoneControlUserInitiated: Bool = false) -> ChatAsyncTaskSlot? {
        let state = run.state
        if autoGenerateResponses,
           !run.orderedSlots.contains(where: { $0.isActiveOrQueued && $0.anchorUserMessageId == entry.messageId }) {
            if isCurrentConversation(state.conversationId) {
                generateResponse(
                    inputDigest: digest,
                    conversationId: state.conversationId,
                    phoneControlUserInitiated: phoneControlUserInitiated,
                    anchorUserMessageId: entry.messageId,
                    allowsConcurrentBackgroundJob: true,
                    personaMessage: entry.text
                )
                return run.orderedSlots.last {
                    $0.isActiveOrQueued && $0.anchorUserMessageId == entry.messageId
                }
            } else if let configuration = state.generationConfiguration,
                      let conversationId = state.conversationId {
#if DEBUG
                let overridden = generationActiveOverrideForTesting?(conversationId) == true
#else
                let overridden = false
#endif
                if !overridden {
                    let anchorId = entry.messageId
                    let baseline = buildTaskBaselineMessages(in: run, anchorUserMessageId: anchorId)
                    let slot = ChatAsyncTaskSlot(
                        conversationId: conversationId,
                        inputDigest: digest,
                        anchorUserMessageId: anchorId,
                        phoneControlUserInitiated: phoneControlUserInitiated && !state.isOrchestratedChild,
                        providerSetting: configuration.provider,
                        params: configuration.params,
                        toolExposureBridge: state.toolExposureBridge,
                        recipeCatalogSnapshot: configuration.dynamicSnapshot,
                        baselineMessages: baseline
                    )
                    _ = startOrEnqueueTaskSlot(slot, in: run)
                    return slot
                }
            }
        }
        return nil
    }

    /// 取消/失败终态：纯文本 leftover 拼回 composer；含附件条目留队防丢媒体。
    func restoreSteerQueueLeftoverToComposer(for conversationId: KotlinUuid?) {
        guard isCurrentConversation(conversationId) else { return }
        restoreSteerQueueLeftoverToComposer(state: currentRun.state)
    }

    func restoreSteerQueueLeftoverToComposer(
        state: ChatConversationRunState,
        targetRunIds: Set<String?> = [nil]
    ) {
        let restoreUntargeted = targetRunIds.contains(nil)
        if restoreUntargeted { state.steerQueueAutoContinueTask?.cancel() }
        ensureSteerQueueLoaded(state: state)
        // A cancellation may arrive while the queue's conversation write is in
        // flight. Restore only what remains after its actual commit result.
        if state.isCommittingSteerQueue {
            state.steerQueueRestoreTargetsAfterCommit.formUnion(targetRunIds)
            return
        }
        var textOnly: [IOSSteerQueueEntry] = []
        let remaining = state.steerQueue.compactMap { entry -> IOSSteerQueueEntry? in
            guard [.received, .cancelled].contains(entry.status), targetRunIds.contains(entry.targetRunId) else { return entry }
            guard entry.hasAttachments else {
                textOnly.append(entry)
                return nil
            }
            // Keep media available for manual refill. Only release its target
            // when another run cannot consume it as an untargeted follow-up.
            var retained = entry
            if restoreUntargeted { retained.targetRunId = nil }
            return retained
        }
        guard remaining != state.steerQueue else { return }
        for entry in textOnly { projectQueuedEntry(entry, receipt: "not_applied", state: state) }
        state.steerQueue = remaining
        inboxIO.persistQueue(state.steerQueue, for: state.conversationId)
        guard !textOnly.isEmpty else { return }
        if state.pendingAssistantRegeneration == nil {
            Task { @MainActor [weak self] in
                _ = await self?.persistMessages(state: state)
            }
        }
        let joined = textOnly.map(\.text).joined(separator: "\n")
        let current = state.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        state.inputText = current.isEmpty ? joined : current + "\n" + joined
    }

    /// 后台 job 走到终态（完成/失败/取消）时同步收敛该会话的前台残留槽位、活跃态与排队消息。
    func handleBackgroundRunTerminal(
        conversationId: KotlinUuid,
        runId: String,
        finalMessages: [UIMessage],
        displayBaseline: [UIMessage],
        terminalStatusOverride: AgentRunStatus? = nil
    ) async {
        refreshIntelligentUIReceipts(messages: finalMessages, conversationID: conversationId.toHexDashString())
        let terminal = try? await runStore.snapshot(runId: runId)
        let resolvedStatus = terminalStatusOverride ?? terminal?.status
        if let terminal, terminal.status.isTerminal, terminal.finishedAt != nil {
            let state = runRegistry.run(for: conversationId)?.state
            if state?.isOrchestratedChild != true, state?.waitingForChildRunId != runId {
                wakeScheduler.pluginTurnEnded(
                    conversationId: conversationId.toHexDashString(), runId: runId,
                    hadError: terminal.status != .completed,
                    scheduled: wakeScheduler.task(forRunID: runId) != nil
                        || ChatRuntimeContextBuilder.isScheduledWakeConversation(displayBaseline)
                )
            }
            await wakeScheduler.recordRunTerminal(
                runID: runId, status: terminal.status.wireName,
                result: IOSWakeTaskOutput.text(in: finalMessages, baseline: displayBaseline),
                sourceMessages: finalMessages
            )
        }
        if let run = runRegistry.run(for: conversationId) ?? (isCurrentConversation(conversationId) ? currentRun : nil) {
            settleBackgroundSteerQueue(in: run, runId: runId, succeeded: resolvedStatus == .completed)
        }
        notifyConversationMayBeIdleForReturnResult(conversationId)
        await orchestrationToolService.notifyRunTerminal(
            conversationId: conversationId,
            runId: runId,
            finalMessages: finalMessages,
            displayBaseline: displayBaseline,
            terminalStatus: resolvedStatus,
            terminalReason: terminal?.terminalReason
        )
    }

    private func settleBackgroundSteerQueue(in run: ChatConversationRun, runId: String, succeeded: Bool) {
        let state = run.state
        let slot = run.slot(forRunId: runId)
        if let slot, !slot.isTerminal { markTaskSlotTerminal(slot, in: run) }
        var terminalRunIds: Set<String> = [runId]
        if let slot {
            terminalRunIds.formUnion([slot.runId, slot.slotId])
        }
        if let selected = state.selectedFollowupRunId, terminalRunIds.contains(selected) {
            state.selectedFollowupRunId = nil
        }
        refreshLiveTaskMessageIds(in: run)
        runActivityRevision &+= 1
        ensureSteerQueueLoaded(state: state)

        if succeeded {
            handleSteerQueueAtRunTerminal(state: state, autoContinue: true, completedIds: terminalRunIds)
            return
        }

        var terminalTargets = Set(terminalRunIds.map(Optional.some))
        // Untargeted entries can still belong to another run or its continuation.
        if !run.hasActiveOrQueuedTask, state.steerQueueAutoContinueTask == nil,
           let conversationId = state.conversationId,
           !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: conversationId, excludingRunId: runId) {
            terminalTargets.insert(nil)
        }
        restoreSteerQueueLeftoverToComposer(state: state, targetRunIds: terminalTargets)
        clearResidualQueuedReceipts(in: state, targetRunIds: terminalTargets)
    }

    /// Recover unconsumed input and close legacy receipt metadata after its owner exits.
    @discardableResult
    func reconcileOrphanSteerQueueIfIdle(state: ChatConversationRunState) -> Bool {
#if DEBUG
        if generationActiveOverrideForTesting?(state.conversationId) == true { return false }
#endif
        if let conversationId = state.conversationId {
            guard !isGenerationActive(conversationId: conversationId),
                  !IOSChatBackgroundGenerationCoordinator.shared.isWaitingForForegroundResume(conversationId: conversationId) else {
                return false
            }
        } else {
            let run = runRegistry.current(for: nil)
            guard !run.hasActiveOrQueuedTask, run.host?.isRunning != true else {
                return false
            }
        }
        guard state.steerQueueAutoContinueTask == nil, !state.isCommittingSteerQueue else { return false }
        ensureSteerQueueLoaded(state: state)

        var didChange = false
        let hasReceivedEntries = state.steerQueue.contains { $0.status == .received }
        if hasReceivedEntries {
            var didMutateQueue = false
            for index in state.steerQueue.indices where state.steerQueue[index].status == .received {
                if state.steerQueue[index].targetRunId != nil {
                    state.steerQueue[index].targetRunId = nil
                    didMutateQueue = true
                }
            }
            if state.selectedFollowupRunId != nil {
                state.selectedFollowupRunId = nil
            }
            if didMutateQueue {
                inboxIO.persistQueue(state.steerQueue, for: state.conversationId)
            }
            restoreSteerQueueLeftoverToComposer(state: state)
            didChange = true
        }
        if clearResidualQueuedReceipts(in: state) {
            didChange = true
        }
        return didChange
    }

    // MARK: - Mailbox 消费（P1-b）

    /// Owned by the visible chat's task. Re-subscribing when a run becomes
    /// idle also catches reports that arrived between yield and teardown.
    func observeIdleMailboxResults(conversationId: KotlinUuid?) async {
        guard let conversationId else { return }
        await orchestratedStatusRefreshTask?.value
        guard !Task.isCancelled, isCurrentConversation(conversationId),
              !isGenerationActive, !currentConversationIsOrchestratedChild else { return }
        let stream = await inboxIO.events(for: conversationId.toHexDashString())
        await previewIdleMailboxResults(conversationId: conversationId)
        for await _ in stream {
            guard !Task.isCancelled else { break }
            await previewIdleMailboxResults(conversationId: conversationId)
        }
    }



    func previewIdleMailboxResults(conversationId: KotlinUuid) async {
        guard !Task.isCancelled, isCurrentConversation(conversationId),
              !isGenerationActive, !currentConversationIsOrchestratedChild else { return }
        let state = currentRun.state
        guard let reports = try? await inboxIO.pendingResults(forConversationId: conversationId) else { return }
#if DEBUG
        await beforeIdleMailboxPreviewApplyForTesting?()
#endif
        // A run or conversation switch may happen while Room reads. Because
        // this was only a peek, declining the UI update leaves all mail intact.
        guard !Task.isCancelled, isCurrentConversation(conversationId),
              !isGenerationActive, !state.isOrchestratedChild else { return }
        _ = appendMailboxEnvelopes(reports, state: state)
    }

    /// Own the subscription at conversation scope, independent of the visible
    /// ChatView. Subscribe before peeking so completion during teardown is caught.
    /// Jev 完成校验：运行结束后异步判断，不影响终态处理。
    @discardableResult
    static func checkCompletionClaim(
        state: ChatConversationRunState,
        runId: String,
        messages: [UIMessage],
        needsVerification: @escaping @MainActor ([UIMessage], String) async -> Bool = { messages, runId in
            await IOSJevCompletionCheckService.shared.needsVerification(messages: messages, runKey: runId)
        }
    ) -> Task<Void, Never>? {
        state.jevCompletionNoticeMessageId = nil
        guard let finalId = messages.last?.id.description() else { return nil }
        return Task { @MainActor in
            guard await needsVerification(messages, runId),
                  state.messages.last?.id.description() == finalId else { return }
            state.jevCompletionNoticeMessageId = finalId
        }
    }

    func observeYieldedChildResults(state: ChatConversationRunState, runId: String) {
        guard state.waitingForChildRunId == runId, let id = state.conversationId else { return }
        state.childResultWakeTask?.cancel()
        let center = inboxIO
        state.childResultWakeTask = Task { @MainActor [weak self, weak state] in
            let events = await center.events(for: id.toHexDashString())
            var iterator = events.makeAsyncIterator()
            var retrySeconds = 1
            while !Task.isCancelled {
                do {
                    if try await self?.resumeYieldedRunIfReady(state: state, runId: runId) != false { return }
                    retrySeconds = 1
                    guard await iterator.next() != nil else { return }
                } catch {
                    // Protected files/Room can be temporarily unavailable. Keep
                    // ownership and retry without requiring another child signal.
                    guard !Task.isCancelled else { return }
                    NSLog("[AmberChat] Child-result resume deferred: %@", error.localizedDescription)
                    do { try await Task.sleep(for: .seconds(retrySeconds)) }
                    catch { return }
                    retrySeconds = min(30, retrySeconds * 2)
                }
            }
        }
    }

    /// A newer send/start/cancel clears ownership synchronously. Recheck after
    /// every read; previews never acknowledge mail, the resumed run does that.
    private func resumeYieldedRunIfReady(state: ChatConversationRunState?, runId: String) async throws -> Bool {
        guard let state, !Task.isCancelled, state.waitingForChildRunId == runId,
              let id = state.conversationId, host(for: id) != nil,
              !isGenerationActive(conversationId: id) else { return true }
        let reports = try await inboxIO.pendingResults(forConversationId: id)
#if DEBUG
        try await beforeChildResultWakeApplyForTesting?()
#endif
        guard !Task.isCancelled, state.waitingForChildRunId == runId,
              !isGenerationActive(conversationId: id) else { return true }
        guard !reports.isEmpty else { return false }
        guard let store = conversationStore,
              try await store.conversationExistsOrThrow(id: id) else {
            state.clearChildResultWait()
            return true
        }
        guard !Task.isCancelled, state.waitingForChildRunId == runId,
              !isGenerationActive(conversationId: id),
              let configuration = state.generationConfiguration else { return true }
        // Consume the permission before starting. All pending reports share one
        // run, and its normal mailbox boundary acknowledges them exactly once.
        state.waitingForChildRunId = nil
        state.childResultWakeTask = nil
        _ = appendMailboxEnvelopes(reports, state: state)
        let run = runRegistry.current(for: id)
        let anchorId = state.messages.last.map(ChatMessageProjector.messageId(for:))
        let baseline = buildTaskBaselineMessages(in: run, anchorUserMessageId: anchorId)
        let slot = ChatAsyncTaskSlot(
            conversationId: id,
            inputDigest: chatInputDigest(for: "child-results:\(runId)"),
            anchorUserMessageId: anchorId,
            phoneControlUserInitiated: false,
            providerSetting: configuration.provider,
            params: configuration.params,
            toolExposureBridge: state.toolExposureBridge,
            recipeCatalogSnapshot: configuration.dynamicSnapshot,
            baselineMessages: baseline
        )
        _ = startOrEnqueueTaskSlot(slot, in: run)
        return true
    }

    /// 工具循环/新 run 首轮边界消费 mailbox：先持久化稳定信封消息，再确认投递。
    /// 保存失败保留 pending；提交后 ACK 失败的重放通过消息 ID 去重。
    /// 结果由 timeline 投影为独立代理卡片，不伪装成用户发送，也不改变草稿或附件提示。
    /// 未消费信封不回 composer，留在 Room 等下次 run。
    @discardableResult
    func drainMailbox(conversationId: KotlinUuid?) async -> [UIMessage] {
        guard isCurrentConversation(conversationId) else { return [] }
        return await drainMailbox(state: currentRun.state)
    }

    func drainMailbox(state: ChatConversationRunState) async -> [UIMessage] {
        guard state.pendingAssistantRegeneration == nil else { return [] }
        do {
            let envelopes = try await inboxIO.pendingEnvelopes(forConversationId: state.conversationId)
            guard !envelopes.isEmpty, state.pendingAssistantRegeneration == nil else { return [] }
            let existingIDs = Set(state.messages.map { $0.id.toHexDashString().lowercased() })
            let drained = mailboxMessages(envelopes).filter {
                !existingIDs.contains($0.id.toHexDashString().lowercased())
            }
            guard await persistInboxMessages(state.messages + drained, state: state) else { return [] }
            _ = appendMailboxEnvelopes(envelopes, state: state, persistPreview: false)
            do { try await inboxIO.acknowledge(envelopes) }
            catch { conversationStore?.publishIOError(operation: "确认代理消息投递", detail: error.localizedDescription) }
            return drained
        } catch {
            conversationStore?.publishIOError(operation: "接收代理消息", detail: error.localizedDescription)
            return []
        }
    }

    private func persistInboxMessages(_ messages: [UIMessage], state: ChatConversationRunState) async -> Bool {
        // Merge and publish inside the write gate before the next live snapshot starts.
        await persistMessages(state: state, appending: messages)
    }

    private func mailboxMessages(_ envelopes: [IOSMailboxStore.EnvelopeSnapshot]) -> [UIMessage] {
        envelopes.map { envelope in
            amberMailboxMessage(
                envelopeId: envelope.id, authorThreadId: envelope.authorThreadId,
                type: envelope.type, payload: envelope.payload
            )
        }
    }

    private func appendMailboxEnvelopes(
        _ envelopes: [IOSMailboxStore.EnvelopeSnapshot], state: ChatConversationRunState,
        persistPreview: Bool = true
    ) -> [UIMessage] {
        guard !envelopes.isEmpty else { return [] }
        let existingIDs = Set(state.messages.map { $0.id.toHexDashString().lowercased() })
        let drained = mailboxMessages(envelopes).filter {
            !existingIDs.contains($0.id.toHexDashString().lowercased())
        }
        guard !drained.isEmpty else { return [] }
        withAnimation(.smooth(duration: 0.3)) {
            state.messages.append(contentsOf: drained)
            if isCurrentConversation(state.conversationId) {
                // A mailbox update is not a user's send action and must not
                // resume following while the user reads history.
                bumpMessageRevision(reason: .toolResultAppended)
            }
        }
        if persistPreview {
            Task { @MainActor [weak self] in
                guard state.pendingAssistantRegeneration == nil else { return }
                _ = await self?.persistMessages(state: state)
            }
        }
        return drained
    }

    func ensureSteerQueueLoaded(state: ChatConversationRunState) {
        guard !state.steerQueueLoaded else { return }
        state.steerQueue = inboxIO.loadQueue(conversationId: state.conversationId)
        state.steerQueueLoaded = true
        recoverQueuedFollowups(state: state)
    }


}
