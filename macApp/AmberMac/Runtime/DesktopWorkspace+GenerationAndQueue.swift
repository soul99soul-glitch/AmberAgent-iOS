import AppKit
import Foundation
import Observation
@preconcurrency import GatewayCore

extension DesktopConversation {
    func assistantsForSpeech(assistantID: UUID?, owned: Set<UUID>) -> [DesktopMessage] {
        messages.filter { $0.role == .assistant && ($0.id == assistantID || owned.contains($0.id)) }
    }
}

extension DesktopWorkspace {
    // MARK: - Task-Level Active Generation & Supplement Targeting

    func activeTasks(in conversationID: UUID) -> [ActiveGeneration] {
        activeTaskOrder.compactMap { activeTasks[$0] }.filter { $0.conversationID == conversationID }
    }

    var selectedConversationActiveTasks: [ActiveGeneration] {
        selectedID.map(activeTasks(in:)) ?? []
    }

    func activeOwnedMessageGroups(in conversationID: UUID) -> [[UUID]] {
        activeTasks(in: conversationID).map(\.ownedMessageIDs).filter { !$0.isEmpty }
    }

    func activeTask(forMessageID messageID: UUID) -> ActiveGeneration? {
        for token in activeTaskOrder.reversed() {
            guard let task = activeTasks[token] else { continue }
            if task.assistantID == messageID
                || task.initialAssistantID == messageID
                || task.effectiveTrailingStatusRowID == messageID
                || task.detachedStatusRowID == messageID
                || task.ownedMessageIDs.contains(messageID)
                || task.userMessageID == messageID {
                return task
            }
        }
        return nil
    }

    func isTaskGenerating(_ token: UUID) -> Bool {
        generatingTaskIDs.contains(token)
    }

    func isTaskStopping(_ token: UUID) -> Bool {
        stoppingTaskIDs.contains(token)
    }

    func isMessageStreamingInActiveTask(_ messageID: UUID) -> Bool {
        activeTask(forMessageID: messageID) != nil
    }

    var selectedSupplementRunID: UUID? {
        guard let selectedID, let runID = supplementTargets[selectedID],
              let active = activeTasks[runID], active.conversationID == selectedID,
              backgroundTokens[runID] == nil, !stoppingTaskIDs.contains(runID) else {
            return nil
        }
        return runID
    }

    var selectedSupplementTask: ActiveGeneration? {
        selectedSupplementRunID.flatMap { activeTasks[$0] }
    }

    // Match mobile focus: explicit selection first, otherwise the newest local chat turn.
    var composerFollowupTask: ActiveGeneration? {
        guard !generatingTaskIDs.isEmpty else { return nil }
        return selectedSupplementTask ?? selectedConversationActiveTasks.last {
            $0.acceptsComposerFollowups && backgroundTokens[$0.token] == nil && !stoppingTaskIDs.contains($0.token)
        }
    }

    // Show the user's input immediately without putting a pending message in saved or provider history.
    // The canonical transcript takes over the same ID when the engine consumes it.
    // Only live or continuing supplements appear in the active followup rail; unconsumed supplements
    // left behind by a failed/stopped run are projected at their original timeline anchor via
    // `anchoredStalledSupplements(in:)` so they neither vanish nor float under later turns.
    func pendingFollowupBubbles(in owner: UUID) -> [DesktopMessage] {
        instructionQueue.compactMap { item in
            guard item.conversationID == owner, item.kind == .supplement else { return nil }
            if let active = activeTasks[item.runID] {
                guard !active.ownedMessageIDs.contains(item.id) else { return nil }
            } else {
                guard item.status == .pending, readySupplementRuns[owner]?.contains(item.runID) == true else { return nil }
            }
            let text = item.originalDraft?.text ?? item.text
            let names = item.attachments.map(\.name).joined(separator: "、")
            return DesktopMessage(id: item.id, role: .user, text: [text, names].filter { !$0.isEmpty }.joined(separator: "\n"),
                                  replyTo: item.replyTo)
        }
    }

    /// Unconsumed pending supplements whose target run ended without consuming them (e.g. failed or
    /// stopped), paired with the message ID where they chronologically occurred so they stay in
    /// place without floating beneath later turns or hijacking a new run's status line.
    func anchoredStalledSupplements(in owner: UUID) -> [(anchorMessageID: UUID?, message: DesktopMessage)] {
        instructionQueue.compactMap { item in
            guard item.conversationID == owner,
                  item.kind == .supplement,
                  item.status == .pending,
                  activeTasks[item.runID] == nil,
                  readySupplementRuns[owner]?.contains(item.runID) != true else { return nil }
            let text = item.originalDraft?.text ?? item.text
            let names = item.attachments.map(\.name).joined(separator: "、")
            let msg = DesktopMessage(
                id: item.id,
                role: .user,
                text: [text, names].filter { !$0.isEmpty }.joined(separator: "\n"),
                replyTo: item.replyTo
            )
            return (item.stalledAfterMessageID, msg)
        }
    }

    func selectSupplementTarget(_ runID: UUID?, in conversationID: UUID? = nil) {
        let owner = conversationID ?? runID.flatMap { activeTasks[$0]?.conversationID } ?? selectedID
        guard let owner else { return }
        if let runID, let task = activeTasks[runID], task.conversationID == owner, !stoppingTaskIDs.contains(runID) {
            supplementTargets[owner] = runID
        } else {
            supplementTargets[owner] = nil
        }
    }

    func toggleSupplementTarget(_ runID: UUID) {
        if selectedSupplementRunID == runID {
            selectSupplementTarget(nil)
        } else {
            selectSupplementTarget(runID)
        }
    }

    func canStartNewTaskImmediately(in conversationID: UUID) -> Bool {
        guard !isTerminating, !isStorageReadOnlyLegacyFallback else { return false }
        let perCap = max(1, maxConcurrentTasks)
        let totalCap = max(perCap, maxTotalConcurrentTasks)
        return activeTasks(in: conversationID).count < perCap && activeTasks.count < totalCap
    }

    var isSelectedConversationAtConcurrencyLimit: Bool {
        selectedID.map { !canStartNewTaskImmediately(in: $0) } ?? false
    }

    func syncConversationGenerationFlags(_ conversationID: UUID) {
        let tasks = activeTasks(in: conversationID)
        if tasks.isEmpty {
            generatingConversationIDs.remove(conversationID)
            stoppingConversationIDs.remove(conversationID)
            generationOrder.removeAll { $0 == conversationID }
            supplementTargets[conversationID] = nil
            if let cloudSelf { cloudSelf.chatSync.schedule(cloudSelf) }
            scheduleReturnResultFlushIfIdle(for: conversationID)
        } else {
            generatingConversationIDs.insert(conversationID)
            if !generationOrder.contains(conversationID) {
                generationOrder.append(conversationID)
            }
            if tasks.allSatisfy({ stoppingTaskIDs.contains($0.token) }) {
                stoppingConversationIDs.insert(conversationID)
            } else {
                stoppingConversationIDs.remove(conversationID)
            }
            if let target = supplementTargets[conversationID],
               activeTasks[target] == nil || stoppingTaskIDs.contains(target) {
                supplementTargets[conversationID] = nil
            }
        }
    }

    static func shortTaskTitle(from text: String, attachments: [DesktopImportedDocument] = []) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !collapsed.isEmpty {
            return collapsed.count > 28 ? String(collapsed.prefix(27)) + "…" : collapsed
        }
        if let first = attachments.first?.name, !first.isEmpty {
            return first
        }
        return "当前任务"
    }

    // MARK: - Send & Queue

    func send() {
        send(widgetAction: nil)
    }

    func sendIndependentTask() {
        send(widgetAction: nil, independent: true)
    }

    func sendWidgetAction(_ prompt: String, owner: UUID) {
        let widgetSettings = DesktopGenerativeUiRequestPolicy.widgetSettings(enabled: settings.intelligentUIEnabled)
        guard widgetSettings.enabled, widgetSettings.enableActions,
              selectedID == owner, !generatingConversationIDs.contains(owner) else { return }
        send(widgetAction: prompt)
    }

    func startInspectorTodo(_ item: DesktopPersonalTodoItem) async {
        guard personalTodos.findById(item.id) == item, !item.isDoneBucket else { return }
        if let owner = item.conversationId.flatMap(UUID.init(uuidString:)), isChatDestination(owner) {
            select(owner)
        } else if let owner = resolvedMainConversationID { select(owner) }
        if let target = selectedID {
            await loadConversation(target)?.value
            guard selectedID == target, personalTodos.findById(item.id) == item,
                  conversations.contains(where: { $0.id == target }) else { return }
        }
        cloudDialoguePresented = false
        let prompt = "请帮我处理这项待办：" + item.title + (item.note.isEmpty ? "" : "\n补充背景：" + item.note)
        // Use the existing independent submission path so a draft or selected supplement stays untouched.
        send(widgetAction: prompt)
    }

    private func send(widgetAction: String?, independent: Bool = false) {
        guard allowConversationWrite() else { return }
        if let selectedID, hasBackgroundWriter(selectedID) {
            errorMessage = "后台任务正在这条会话中运行，请等它结束后再发送。"; return
        }
        let composerSend = widgetAction == nil
        guard !isLoading, !isSelectedConversationMutatingBranch,
              !isManagingBackup, !selectedConversationUnavailable else { return }
        if composerSend, isReadingAttachments {
            errorMessage = "附件正在读取，请稍候再发送。"
            return
        }
        let rawDraft = widgetAction ?? draft
        let text = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentAttachments = composerSend ? pendingAttachments : []
        let currentAnchors = composerSend ? selectedID.flatMap { attachmentDraftAnchors[$0] } ?? [:] : [:]
        guard !text.isEmpty || !currentAttachments.isEmpty else { return }
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        autonomy?.interrupt()
        #endif
        if composerSend, !independent, let task = composerFollowupTask {
            guard !detaching.contains(task.token) else {
                errorMessage = "任务正在转后台，请稍后再发送。"
                return
            }
            queueInstruction(for: task.token)
            return
        }
        do {
            let deferCreds = provider.supportsDeferredCredentialLoading
            let resolvedConfiguration: DesktopProviderConfiguration
            let resolvedAPIKey: String
            if deferCreds {
                resolvedConfiguration = try requestConfigurationWithoutCredential(submission: composerSend ? nil : [], chatText: composerSend ? text : nil)
                resolvedAPIKey = ""
            } else {
                let request = try requestConfiguration(submission: composerSend ? nil : [], chatText: composerSend ? text : nil)
                resolvedConfiguration = request.0
                resolvedAPIKey = request.1
            }
            if selectedID == nil { createConversation() }
            guard let id = selectedID, let index = conversations.firstIndex(where: { $0.id == id }) else { return }
            let pendingReply = composerSend ? pendingReplyDrafts[id] : nil
            let continuation = (composerSend && currentAttachments.isEmpty && !generatingConversationIDs.contains(id))
                ? try resolveIntelligentUIContinuation(for: text, conversationID: id)
                : nil
            let effectiveDraft = continuation?.prompt(request: text) ?? rawDraft
            let submission = DesktopMessageAttachment.composeSubmission(
                draft: effectiveDraft,
                documents: currentAttachments,
                anchors: currentAnchors
            )
            let taskTitle = Self.shortTaskTitle(from: text, attachments: currentAttachments)
            // User sent a real message: cancel any queued auto-greet and mark continuity auto-greeted
            // so the handoff background flows directly into this user turn without a redundant opener.
            pendingAutoGreetByConversation[id] = nil
            DesktopContinuityContextRecord.markAutoGreeted(for: id, defaults: cloudSelf?.defaults ?? .standard)
            if !canStartNewTaskImmediately(in: id) {
                instructionQueue.append(
                    DesktopQueuedInstruction(
                        id: UUID(),
                        conversationID: id,
                        runID: UUID(),
                        kind: .newTask,
                        targetTitle: taskTitle,
                        text: submission.text,
                        attachments: submission.attachments,
                        directComposerInput: composerSend,
                        originalDraft: composerSend ? .init(text: rawDraft, documents: currentAttachments, anchors: currentAnchors) : nil,
                        replyTo: pendingReply,
                        status: .pending
                    )
                )
                let transitionID = Self.transitionStatusRowID(for: id)
                if id == selectedID, bubbleArrivals[.local(id, transitionID)] == nil {
                    bubbleArrivals.insert(.local(id, transitionID))
                }
                if composerSend { clearComposerAfterSend(in: id) }
                return
            }
            var message = try provider.userMessage(id: UUID(), text: submission.text, attachments: submission.attachments)
            let convString = id.uuidString.lowercased()
            message.originRef = DesktopMessageOriginRef(
                conversationId: convString,
                originLedgerId: "local:\(convString)",
                eventId: message.id.uuidString.lowercased()
            )
            message.replyTo = pendingReply
            if message.effectiveCreatedAt == nil {
                message.createdAt = Date()
            }
            announceInsertion(message, in: id, localSend: composerSend)
            conversations[index].messages.append(message)
            if conversations[index].messages.count == 1 {
                conversations[index].title = String((text.isEmpty ? currentAttachments.first?.name ?? "附件对话" : text).prefix(60))
                // persistMetadata synchronously records the nonempty history before observers see the send.
                persistMetadata(conversations[index])
            }
            lastLocalSendID = message.id
            if let continuation {
                intelligentUIHost.recordReceipt(continuation, userMessageID: message.id)
            }
            let preflightRollback: (draft: DesktopQueuedInstruction.OriginalDraft?, replyTo: DesktopReplyTo?, userMessageID: UUID)? =
                (deferCreds && composerSend)
                    ? (DesktopQueuedInstruction.OriginalDraft(text: rawDraft, documents: currentAttachments, anchors: currentAnchors), pendingReply, message.id)
                    : nil
            if composerSend { clearComposerAfterSend(in: id) }
            startGeneration(
                conversationID: id,
                configuration: resolvedConfiguration,
                apiKey: resolvedAPIKey,
                deferCredentialLoad: deferCreds,
                preflightDraftRollback: preflightRollback,
                triggerUserMessageID: message.id,
                directComposerInput: composerSend,
                taskTitle: taskTitle,
                statusInput: rawDraft
            )
        } catch { errorMessage = error.localizedDescription }
    }

    private func clearComposerAfterSend(in owner: UUID) {
        supplementTargets[owner] = nil
        pendingReplyDrafts[owner] = nil
        draft = ""
        pendingAttachments = []
        drafts[owner] = nil
        attachments[owner] = nil
        attachmentDraftAnchors[owner] = nil
    }

    @discardableResult
    func queueInstruction(for runID: UUID? = nil) -> Bool {
        guard let owner = selectedID, !selectedConversationUnavailable else { return false }
        let resolvedRunID = runID
            ?? selectedSupplementRunID
            ?? activeTasks(in: owner).last(where: { !stoppingTaskIDs.contains($0.token) })?.token
        guard let targetRunID = resolvedRunID,
              let active = activeTasks[targetRunID],
              active.conversationID == owner,
              backgroundTokens[targetRunID] == nil, !stoppingTaskIDs.contains(targetRunID) else { return false }
        guard !isReadingAttachments else { return false }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return false }
        let anchors = attachmentDraftAnchors[owner] ?? [:]
        let submission = DesktopMessageAttachment.composeSubmission(draft: draft, documents: pendingAttachments, anchors: anchors)
        if !submission.attachments.isEmpty {
            do { _ = try requestConfiguration(submission: submission.attachments) }
            catch { recordError(error.localizedDescription, owner: owner); return false }
        }
        let item = DesktopQueuedInstruction(
            conversationID: owner, runID: active.token, targetTitle: active.title,
            text: submission.text, attachments: submission.attachments,
            directComposerInput: true,
            originalDraft: pendingAttachments.isEmpty ? nil : .init(text: draft, documents: pendingAttachments, anchors: anchors),
            replyTo: pendingReplyDrafts[owner]
        )
        instructionQueue.append(item)
        clearComposerAfterSend(in: owner)
        bubbleArrivals.insert(.local(owner, item.id), localSend: true)
        if owner == selectedID, bubbleArrivals[.local(owner, active.detachedStatusRowID)] == nil {
            bubbleArrivals.insert(.local(owner, active.detachedStatusRowID))
        }
        lastLocalSendID = item.id
        if liveSupplements(owner: owner, token: active.token).last?.id == item.id {
            wakeForSupplement(item, active: active)
        }
        return true
    }

    /// Enqueues a plain-text targeted supplement for an active foreground generation without touching
    /// the composer's unsent `draft`, `pendingAttachments`, `pendingReplyDrafts`, or `selectedID`.
    func enqueueDirectForegroundSupplement(text: String, for targetRunID: UUID) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let active = activeTasks[targetRunID],
              backgroundTokens[targetRunID] == nil,
              !stoppingTaskIDs.contains(targetRunID) else {
            throw DesktopRuntimeError.message("当前任务正在停止或已结束，无法定向补充。")
        }
        let owner = active.conversationID
        let item = DesktopQueuedInstruction(
            conversationID: owner,
            runID: active.token,
            targetTitle: active.title,
            text: trimmed,
            attachments: [],
            directComposerInput: true,
            originalDraft: nil,
            replyTo: nil
        )
        instructionQueue.append(item)
        bubbleArrivals.insert(.local(owner, item.id), localSend: true)
        if owner == selectedID, bubbleArrivals[.local(owner, active.detachedStatusRowID)] == nil {
            bubbleArrivals.insert(.local(owner, active.detachedStatusRowID))
        }
        lastLocalSendID = item.id
        if liveSupplements(owner: owner, token: active.token).last?.id == item.id {
            wakeForSupplement(item, active: active)
        }
    }

    private func liveSupplements(owner: UUID, token: UUID) -> ArraySlice<DesktopQueuedInstruction> {
        instructionQueue.filter {
            $0.conversationID == owner && $0.kind == .supplement && $0.runID == token && $0.status == .pending
        }.prefix(while: \.canInjectLive)
    }

    /// Returns the `runID` of the latest pending supplement bubble visible in `owner`, if any.
    func pendingFollowupTargetRunID(in owner: UUID) -> UUID? {
        instructionQueue.last { item in
            guard item.conversationID == owner, item.kind == .supplement else { return false }
            if let active = activeTasks[item.runID] {
                return !active.ownedMessageIDs.contains(item.id)
            }
            return item.status == .pending && readySupplementRuns[owner]?.contains(item.runID) == true
        }?.runID
    }

    /// Synthetic live status row projected at the bottom of the transcript whenever an active
    /// foreground run has consumed a follow-up (so `assistantID == nil` while waiting for the next
    /// model token), has pending follow-up bubbles below an existing visible reply, or is handing
    /// off a queued follow-up / new task across persistence. Never mutates saved conversation history.
    func liveTrailingStatusInfo(
        in owner: UUID,
        hasPendingFollowups: Bool
    ) -> (message: DesktopMessage, task: ActiveGeneration?, fallbackPhrase: String)? {
        let foregroundTasks = activeTasks(in: owner).filter { backgroundTokens[$0.token] == nil }
        let followupRunID = hasPendingFollowups ? pendingFollowupTargetRunID(in: owner) : nil
        let hasActiveFollowup = followupRunID != nil
        let targetActive: ActiveGeneration? = {
            if let followupRunID, let matched = foregroundTasks.first(where: { $0.token == followupRunID }) {
                return matched
            }
            if let awaitingNextTurn = foregroundTasks.last(where: { $0.assistantID == nil }) {
                return awaitingNextTurn
            }
            return nil
        }()
        if let active = targetActive {
            let stopping = stoppingTaskIDs.contains(active.token)
            let hasRunningTool = conversations.first(where: { $0.id == owner })?.messages.contains(where: { msg in
                active.ownedMessageIDs.contains(msg.id)
                    && msg.tools.contains(where: { $0.status == .running || $0.status == .pending })
            }) ?? false
            let fallback: String
            if stopping {
                fallback = "正在停止…"
            } else if hasRunningTool, let toolHeadline = activeToolHeadlines[active.token], !toolHeadline.isEmpty {
                fallback = toolHeadline
            } else if let modelWait = activeModelWaitPhrases[active.token], !modelWait.isEmpty {
                fallback = modelWait
            } else if let toolHeadline = activeToolHeadlines[active.token], !toolHeadline.isEmpty {
                fallback = toolHeadline
            } else if hasActiveFollowup || active.ownedMessageIDs.contains(where: { id in
                conversations.first(where: { $0.id == owner })?.messages.first(where: { $0.id == id })?.role == .user
            }) {
                fallback = "已收到补充，接着处理…"
            } else {
                fallback = "在等对面回话呢…"
            }
            // Always use `detachedStatusRowID` for synthetic trailing rows so they NEVER collide with
            // an existing assistant row's `rowIdentity` still mounted above pending follow-ups.
            let row = DesktopMessage(id: active.detachedStatusRowID, role: .assistant, text: "", state: .streaming)
            return (row, active, fallback)
        }
        let hasReadyTransition = readySupplementRuns[owner]?.isEmpty == false
            || (queuedRequestTasks[owner] != nil && instructionQueue.contains { $0.conversationID == owner && $0.status == .pending })
        if hasReadyTransition {
            let row = DesktopMessage(id: Self.transitionStatusRowID(for: owner), role: .assistant, text: "", state: .streaming)
            return (row, nil, "正在衔接下一轮…")
        }
        let hasWaitingQueuedNewTask = instructionQueue.contains {
            $0.conversationID == owner
                && $0.kind == .newTask
                && $0.status == .pending
                && !failedQueuedNewTaskIDs.contains($0.id)
        }
        let hasRunningWorkHoldingSlot = !activeTasks.isEmpty || queuedRequestTasks[owner] != nil
        let waitingForCapacity = hasRunningWorkHoldingSlot
            && (!canStartQueuedNewTask(in: owner) || activeTasks.count >= max(1, maxTotalConcurrentTasks))
        if hasWaitingQueuedNewTask, foregroundTasks.isEmpty, waitingForCapacity {
            let row = DesktopMessage(id: Self.transitionStatusRowID(for: owner), role: .assistant, text: "", state: .streaming)
            return (row, nil, "已排队，等待上一项完成…")
        }
        return nil
    }

    private static func transitionStatusRowID(for owner: UUID) -> UUID {
        var bytes = owner.uuid
        bytes.15 ^= 0x5A
        bytes.14 ^= 0xA5
        return UUID(uuid: bytes)
    }

    private func hasVisibleStreamingReply(for active: ActiveGeneration, in conversation: DesktopConversation) -> Bool {
        // When the run tracks per-step model requests, only visible output produced by the
        // CURRENT in-flight model request blocks supplement interruption. Prior steps' narrations
        // or completed tool turns must never prevent interrupting a silent/stalled next request.
        let targetAssistantID: UUID? = active.run.tracksModelRequests
            ? active.run.currentModelRequestMessageID
            : active.assistantID
        guard let assistantID = targetAssistantID,
              let message = conversation.messages.first(where: { $0.id == assistantID }),
              message.role == .assistant, message.state == .streaming else {
            return false
        }
        if !message.images.isEmpty || !message.videos.isEmpty || !message.audios.isEmpty {
            return true
        }
        if message.parts.contains(where: { $0.genUiSurfaceJSON != nil || $0.tool?.genUiSurfaceJSON != nil }) {
            return true
        }
        // An immediate-ack filler written before the primary model's first visible body arrives
        // must not lock out mid-stream steering before the real answer starts.
        if !active.hasMainVisibleBodyArrived, active.emittedImmediateAckText != nil {
            return false
        }
        if settings.replyDeliveryMode == .segmentedBlocks {
            let blocks = message.orderedDisplayBlocks(streaming: true)
            return blocks.enumerated().contains { index, block in
                guard case .text(let segment) = block else { return false }
                let open = DesktopSegmentedMarkdownCommitPolicy.isOpenTextBlock(
                    in: message, blockIndex: index, totalBlockCount: blocks.count
                )
                let text = settings.intelligentUIEnabled ? segment
                    : GenUISegmentedFenceFilter.displayText(segment, streaming: open)
                return !DesktopFinalBubbles.visible(text, streaming: open).isEmpty
            }
        }
        return !message.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func wakeForSupplement(_ item: DesktopQueuedInstruction, active: ActiveGeneration) {
        let owner = item.conversationID
        let text = item.text
        let conversation = conversations.first(where: { $0.id == owner })
        // Never abort an in-flight model stream that has already committed visible reply content
        // to the screen; let it finish cleanly and pick up the supplement at the next boundary.
        let visibleReplyInFlight = conversation.map { hasVisibleStreamingReply(for: active, in: $0) } ?? false
        if !visibleReplyInFlight {
            active.run.onSupplement?()
        }
        if let conversation {
            active.personaStatus?.refresh(soul: agentSoul, systemPrompt: settings.systemPrompt, history: insights.currentTopic(conversation.messages, owner: conversation.id),
                                         latest: text, isAddition: true)
            if active.immediateAckEnabled {
                active.personaStatus?.refreshImmediateAck(
                    soul: agentSoul,
                    systemPrompt: settings.systemPrompt,
                    history: insights.currentTopic(conversation.messages, owner: conversation.id),
                    latest: text,
                    enabledCapabilityDomains: active.immediateAckDomains,
                    isAddition: true
                ) { [weak self] ack in
                    self?.applyPublishedImmediateAck(ack, conversationID: owner, token: active.token, isAddition: true)
                }
            }
        }
    }

    func withdrawQueuedInstruction(_ id: UUID) {
        guard let item = instructionQueue.first(where: { $0.id == id }), item.status == .pending,
              summaries.contains(where: { $0.id == item.conversationID }) else { return }
        let existing = item.conversationID == selectedID ? draft : drafts[item.conversationID] ?? ""
        let owner = item.conversationID
        if let original = item.originalDraft, !original.documents.isEmpty {
            let current = owner == selectedID ? pendingAttachments : attachments[owner] ?? []
            guard existing.isEmpty, current.isEmpty, attachmentLoadCounts[owner] == nil,
                  pendingReplyDrafts[owner] == nil else {
                recordError("请先处理当前草稿，再撤回带附件的任务。任务仍在队列中。", owner: owner)
                return
            }
        }
        if let reply = item.replyTo {
            if let current = pendingReplyDrafts[item.conversationID], current.originRef != reply.originRef {
                recordError("请先发送或取消当前草稿的引用。", owner: item.conversationID)
                return
            }
            pendingReplyDrafts[item.conversationID] = reply
        }
        if let original = item.originalDraft, !original.documents.isEmpty {
            attachments[owner] = original.documents
            attachmentDraftAnchors[owner] = original.anchors
            if owner == selectedID { pendingAttachments = original.documents }
        }
        let restored = [existing, item.originalDraft?.text ?? item.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if item.conversationID == selectedID { draft = restored }
        drafts[item.conversationID] = restored
        let prior = liveSupplements(owner: owner, token: item.runID)
        instructionQueue.removeAll { $0.id == id }
        guard let active = activeTasks[item.runID], !stoppingTaskIDs.contains(item.runID) else { return }
        if prior.last?.id == id { active.personaStatus?.clear() }
        if prior.isEmpty, let next = liveSupplements(owner: owner, token: item.runID).last {
            wakeForSupplement(next, active: active)
        }
    }

    func sendQueuedInstructions() {
        guard allowConversationWrite() else { return }
        guard !isLoading, !isSelectedConversationMutatingBranch, !isManagingBackup,
              let value = selectedConversation, queuedRequestTasks[value.id] == nil else { return }
        let owner = value.id
        guard canStartNewTaskImmediately(in: owner) else { return }
        guard unsavedConversationIDs.contains(owner) else { startQueuedRequest(owner: owner, runID: nil); return }
        persist(value)
        let writer = persistence
        let token = UUID()
        let task = Task { [weak self] in
            await writer?.value
            guard let self, self.queuedRequestTasks[owner]?.token == token else { return }
            self.queuedRequestTasks[owner] = nil
            guard !Task.isCancelled else { return }
            self.startQueuedRequest(owner: owner, runID: nil)
        }
        queuedRequestTasks[owner] = (token, task)
    }

    func retryQueuedMessageSave() {
        guard let value = selectedConversation,
              selectedQueuedMessages.contains(where: { $0.status == .awaitingSave }) else { return }
        persist(value)
    }

    private func queuedMessage(_ item: DesktopQueuedInstruction) throws -> DesktopMessage {
        var message = try provider.userMessage(id: item.id, text: item.text, attachments: item.attachments)
        message.replyTo = item.replyTo
        return message
    }

    func drainQueuedInstructions(owner: UUID, token: UUID) -> [DesktopMessage] {
        if let id = backgroundTokens[token] { return agentTasks.backgroundNotes(id) }
        guard let active = activeTasks[token], active.conversationID == owner,
              !stoppingTaskIDs.contains(token) else { return [] }
        let pending = liveSupplements(owner: owner, token: token)
        guard !pending.isEmpty else { return [] }
        do {
            let messages = try pending.map(queuedMessage)
            let ids = Set(pending.map(\.id))
            for index in instructionQueue.indices where ids.contains(instructionQueue[index].id) {
                instructionQueue[index].status = .delivering
            }
            return messages
        } catch { recordError("排队指令尚未提交。\(error.localizedDescription)", owner: owner); return [] }
    }

    func startQueuedRequest(owner: UUID, runID: UUID?) {
        guard !mutatingBranchConversationIDs.contains(owner), !isManagingBackup,
              !hasBackgroundWriter(owner),
              let index = conversations.firstIndex(where: { $0.id == owner }),
              !unsavedConversationIDs.contains(owner),
              canStartNewTaskImmediately(in: owner) else { return }

        if runID == nil {
            if instructionQueue.contains(where: { $0.conversationID == owner && $0.kind == .newTask && $0.status == .pending }) {
                startNextQueuedNewTasks(preferredOwner: owner)
                return
            }
            guard !generatingConversationIDs.contains(owner) else { return }
        }
        let waiting = instructionQueue.filter {
            $0.conversationID == owner && $0.kind == .supplement && $0.status == .pending
                && (runID == nil || $0.runID == runID)
        }
        guard let first = waiting.first else { return }
        // Only adjacent plain inputs can share a request. A quote must be the triggering
        // user message, and media limits apply to each original submission.
        let pending = first.requiresSeparateRequest ? waiting.prefix(1) : waiting.prefix { !$0.requiresSeparateRequest }
        do {
            let messages = try pending.map(queuedMessage)
            let request = try requestConfiguration(
                conversationID: owner, submission: pending.flatMap(\.attachments),
                chatText: messages.map(\.text).joined(separator: "\n")
            )
            let ids = Set(pending.map(\.id))
            for queueIndex in instructionQueue.indices where ids.contains(instructionQueue[queueIndex].id) {
                instructionQueue[queueIndex].status = .delivering
            }
            for message in messages { announceInsertion(message, in: owner, localSend: true) }
            conversations[index].messages.append(contentsOf: messages)
            let next = UUID()
            if startGeneration(conversationID: owner, configuration: request.0, apiKey: request.1,
                               token: next, triggerUserMessageID: messages.last?.id,
                               directComposerInput: pending.last?.directComposerInput == true,
                               statusInput: pending.map { $0.originalDraft?.text ?? $0.text }.joined(separator: "\n")),
               waiting.count > pending.count {
                // The remainder advances only if this batch succeeds. New input cannot overtake it.
                let remaining = Set(waiting.dropFirst(pending.count).map(\.id))
                for index in instructionQueue.indices where remaining.contains(instructionQueue[index].id) {
                    instructionQueue[index].runID = next
                    instructionQueue[index].waitsForPreviousReply = true
                }
            }
        } catch { recordError("排队指令尚未发送，已保留在队列中。\(error.localizedDescription)", owner: owner) }
    }

    func startNextQueuedNewTasks(preferredOwner: UUID? = nil) {
        guard !isLoading, !isManagingBackup else { return }
        // One writer may cover several completions. Keep their run IDs until capacity returns.
        for owner in Array(readySupplementRuns.keys) where queuedRequestTasks[owner] == nil {
            while let token = readySupplementRuns[owner]?.first, canStartQueuedNewTask(in: owner) {
                readySupplementRuns[owner]?.removeFirst()
                startQueuedRequest(owner: owner, runID: token)
            }
            if readySupplementRuns[owner]?.isEmpty == true { readySupplementRuns[owner] = nil }
        }
        while activeTasks.count < max(1, maxTotalConcurrentTasks) {
            let candidateIndex = instructionQueue.indices.first { idx in
                let item = instructionQueue[idx]
                guard item.kind == .newTask, item.status == .pending, item.conversationID == preferredOwner else { return false }
                return canStartQueuedNewTask(in: item.conversationID)
            } ?? instructionQueue.indices.first { idx in
                let item = instructionQueue[idx]
                guard item.kind == .newTask, item.status == .pending else { return false }
                return canStartQueuedNewTask(in: item.conversationID)
            }
            guard let queueIndex = candidateIndex else { break }
            let item = instructionQueue[queueIndex]
            let owner = item.conversationID
            guard let convIndex = conversations.firstIndex(where: { $0.id == owner }) else { break }
            do {
                let request = try requestConfiguration(conversationID: owner, submission: item.attachments, chatText: item.text)
                let userMessage = try queuedMessage(item)
                failedQueuedNewTaskIDs.remove(item.id)
                instructionQueue[queueIndex].status = .delivering
                announceInsertion(userMessage, in: owner, localSend: true)
                conversations[convIndex].messages.append(userMessage)
                if conversations[convIndex].messages.count == 1 {
                    conversations[convIndex].title = String((item.targetTitle ?? item.text).prefix(60))
                    persistMetadata(conversations[convIndex])
                }
                startGeneration(
                    conversationID: owner,
                    configuration: request.0,
                    apiKey: request.1,
                    triggerUserMessageID: userMessage.id,
                    directComposerInput: item.directComposerInput,
                    taskTitle: item.targetTitle, statusInput: item.originalDraft?.text ?? item.text
                )
            } catch {
                failedQueuedNewTaskIDs.insert(item.id)
                recordError("排队任务未能开始，已保留在队列中。\(error.localizedDescription)", owner: owner)
                break
            }
        }
    }

    private func canStartQueuedNewTask(in owner: UUID) -> Bool {
        !mutatingBranchConversationIDs.contains(owner)
            && !hasBackgroundWriter(owner)
            && !unsavedConversationIDs.contains(owner)
            && conversations.contains(where: { $0.id == owner })
            && canStartNewTaskImmediately(in: owner)
    }

    // MARK: - Task Lifecycle, Streaming Apply & In-Place Slot Replacement

    @discardableResult
    func startGeneration(
        conversationID: UUID,
        configuration: DesktopProviderConfiguration,
        apiKey: String,
        deferCredentialLoad: Bool = false,
        preflightDraftRollback: (draft: DesktopQueuedInstruction.OriginalDraft?, replyTo: DesktopReplyTo?, userMessageID: UUID)? = nil,
        token: UUID = UUID(),
        preparedResponseID: UUID? = nil,
        triggerUserMessageID: UUID? = nil,
        directComposerInput: Bool = false,
        taskTitle: String? = nil,
        statusInput: String? = nil,
        voiceCallID: String? = nil,
        isVoiceDelegation: Bool = false,
        transientUserPrompt: String? = nil,
        disableTools: Bool = false,
        isPluginWake: Bool = false,
        autoGreetContinuityId: String? = nil,
        roundtripId: String? = nil,
        roundtripSourceDeviceName: String? = nil,
        generativeUiRequirementOverride: DesktopGenerativeUiRequirement? = nil,
        generativeUiRepairAttempted: Bool = false,
        generativeUiRepairNoticeID: UUID? = nil,
        generativeUiRetryPrompt: String = "",
        generativeUiRepairHistory: [DesktopMessage]? = nil,
        roundtripRepairOriginalAssistantIDs: Set<UUID> = []
    ) -> Bool {
        guard !isStorageReadOnlyLegacyFallback && !isTerminating else { return false }
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            if let roundtripId, !generativeUiRepairAttempted {
                inFlightRoundtripReplyIds.remove(roundtripId)
                Task { await self.finalizeCrossDeviceRoundtrip(roundtripId: roundtripId, terminal: .failed, replyText: "", replyImages: [], failureReason: "原会话不可用") }
            }
            return false
        }
        let otherOwnedIDs = Set(activeTasks(in: conversationID).flatMap(\.ownedMessageIDs))
        var messages = conversations[index].messages
        let replyID: UUID
        if let preparedResponseID {
            guard let reply = messages.last, reply.id == preparedResponseID, reply.role == .assistant else {
                if let greetId = autoGreetContinuityId {
                    inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
                }
                if let roundtripId {
                    inFlightRoundtripReplyIds.remove(roundtripId)
                }
                return false
            }
            replyID = preparedResponseID
            messages.removeLast()
        } else {
            let previousTransitionID = Self.transitionStatusRowID(for: conversationID)
            var reply = DesktopMessage(role: .assistant, text: "", state: .streaming, createdAt: Date())
            if let voiceCallID { reply.markCascadedSpokenReply(callID: voiceCallID) }
            replyID = reply.id
            announceInsertion(reply, in: conversationID)
            if let previousTicket = bubbleArrivals[.local(conversationID, previousTransitionID)] {
                bubbleArrivals[.local(conversationID, reply.rowIdentity)]?.inheritShown(
                    [.header, .status],
                    from: previousTicket
                )
            }
            if let generativeUiRepairNoticeID,
               let noticeIndex = messages.firstIndex(where: { $0.id == generativeUiRepairNoticeID }) {
                conversations[index].messages.insert(reply, at: noticeIndex + 1)
                messages = Array(messages[...noticeIndex])
            } else {
                conversations[index].messages.append(reply)
            }
            conversations[index].updatedAt = Date()
            persist(conversations[index])
        }
        let resolvedUserMessage = triggerUserMessageID.flatMap { targetID in
            messages.first(where: { $0.id == targetID })
        } ?? messages.last(where: { $0.role == .user })
        if let triggerUserMessageID, let cloudSelf, cloudSelf.cloudChatSyncEnabled,
           !isPluginWake, !generativeUiRepairAttempted, roundtripId == nil {
            var submitted = Set(instructionQueue.filter { $0.conversationID == conversationID && $0.status == .delivering }.map(\.id))
            submitted.insert(triggerUserMessageID)
            cloudSelf.chatSync.enqueue(messages.filter { submitted.contains($0.id) }, owner: conversationID, store: cloudSelf)
        }
        let resolvedTitle = taskTitle ?? Self.shortTaskTitle(from: resolvedUserMessage?.text ?? "")
        let prefixIDs = messages.map(\.id)
        // Exclude uncommitted in-flight assistant/tool messages owned by other concurrent tasks in this conversation
        // so this task's request history never contains an empty streaming assistant message or dangling tool call.
        let topic = insights.currentTopic(messages, owner: conversationID)
        var providerHistory = topic.filter { !otherOwnedIDs.contains($0.id) }
        if let generativeUiRepairHistory {
            providerHistory = generativeUiRepairHistory
        } else if roundtripId != nil, let anchor = triggerUserMessageID,
           let anchorIndex = providerHistory.firstIndex(where: { $0.id == anchor }) {
            providerHistory = Array(providerHistory[...anchorIndex])
        }
        let hasCompaction = insights.checkpoint(for: conversations[index]) != nil
        let continuity = if let roundtripId {
            DesktopPendingRoundtripReply.record(for: roundtripId, defaults: cloudSelf?.defaults ?? .standard)?.continuity
        } else {
            activeContinuityContext(for: conversationID)
        }
        let continuityContext = continuity.map {
            DesktopContinuityPromptBuilder.renderContextBlock(record: $0, compact: hasCompaction)
        } ?? ""
        let roundtripPrompt = roundtripId != nil
            ? Self.crossDeviceRoundtripSystemPrompt(sourceDeviceName: roundtripSourceDeviceName ?? "另一台设备")
            : ""
        let effectiveToolsEnabled = !disableTools && agentTasks.toolsEnabled
        let effectiveSubagentsEnabled = !disableTools && agentTasks.subagentsEnabled
        let isSpecialistBotForPlanning = specialistBots.find(conversationID: conversationID) != nil
        let generativeUiRequirement: DesktopGenerativeUiRequirement = {
            if let override = generativeUiRequirementOverride { return override }
            guard settings.intelligentUIEnabled,
                  !isSpecialistBotForPlanning,
                  voiceCallID == nil,
                  !isPluginWake, autoGreetContinuityId == nil else {
                return .none
            }
            let prefersNativeUI: Bool = {
                guard let latestUserIndex = providerHistory.lastIndex(where: { $0.role == .user }) else { return false }
                let previousAssistant = providerHistory[..<latestUserIndex].last(where: { $0.role == .assistant })
                return DesktopIntelligentUIRequestPolicy.needsCapabilityPrompt(
                    user: providerHistory[latestUserIndex],
                    previousAssistant: previousAssistant
                )
            }()
            return DesktopGenerativeUiRequestPolicy.plan(
                enabled: true,
                messages: providerHistory,
                model: configuration.selectedModel,
                hasImageGenTool: effectiveToolsEnabled && plugins.isCoreEnabled(.imageGeneration),
                prefersNativeUI: prefersNativeUI
            ).requirement
        }()
        let genUIPolicy = DesktopGenerativeUiRequestPolicy.nativeRunPolicy(
            messages: providerHistory,
            enabled: settings.intelligentUIEnabled && effectiveToolsEnabled,
            enableSemanticGeneration: settings.genUISemanticGenerationEnabled,
            enableToolDirectBinding: settings.genUIToolDirectBindingEnabled,
            hasCompetingPrimarySurface: generativeUiRequirement.required
                || generativeUiRepairAttempted || isSpecialistBotForPlanning
                || voiceCallID != nil || autoGreetContinuityId != nil,
            enableLiveWidgets: settings.genUILiveWidgetsEnabled
        )
        let resolvedIsVoiceDelegation = isVoiceDelegation || (resolvedUserMessage?.isHiddenFromTimeline == true && voiceCallID == nil)
        let immediateAckEnabled = effectiveToolsEnabled
            && !isSpecialistBotForPlanning
            && !generativeUiRepairAttempted
            && voiceCallID == nil
            && !resolvedIsVoiceDelegation
            && autoGreetContinuityId == nil
            && roundtripId == nil
            && statusProvider != nil
        let immediateAckDomains = immediateAckEnabled
            ? enabledCapabilityDomains(
                toolsEnabled: effectiveToolsEnabled,
                subagentsEnabled: effectiveSubagentsEnabled,
                schedulingAllowed: !generativeUiRepairAttempted,
                interactiveToolsAllowed: !disableTools
            )
            : []
        let allowsReplyTools = effectiveToolsEnabled && configuration.selectedModel?.supportsToolCall != false
            && !isSpecialistBotForPlanning && !isPluginWake
            && voiceCallID == nil && !resolvedIsVoiceDelegation && autoGreetContinuityId == nil
            && !generativeUiRepairAttempted && roundtripId == nil
        let replyTools = allowsReplyTools
            ? DesktopReplyTools(settings: settings, owner: conversationID, history: providerHistory) : nil
        let originalHistory = generativeUiRequirement.required && !generativeUiRepairAttempted ? providerHistory : nil
        do {
            providerHistory = try requestMessages(
                providerHistory,
                conversationID: conversationID,
                historyIsCurrentTopic: true,
                configuration: configuration,
                continuityContext: continuityContext,
                roundtripSystemPrompt: roundtripPrompt,
                transientUserPrompt: transientUserPrompt ?? "",
                generativeUiRetryPrompt: generativeUiRetryPrompt,
                toolsEnabled: effectiveToolsEnabled,
                subagentsEnabled: effectiveSubagentsEnabled,
                schedulingAllowed: !generativeUiRepairAttempted,
                interactiveToolsAllowed: !disableTools,
                genUIPolicy: genUIPolicy,
                hostImmediateAckEnabled: immediateAckEnabled
            )
        } catch {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            failGenerationSetup(replyID, in: index, discardReply: generativeUiRepairAttempted)
            persist(conversations[index])
            recordError("读取本地知识上下文失败。\(error.localizedDescription)", owner: conversationID)
            if let roundtripId, !generativeUiRepairAttempted {
                inFlightRoundtripReplyIds.remove(roundtripId)
                let reason = error.localizedDescription
                Task { await self.finalizeCrossDeviceRoundtrip(roundtripId: roundtripId, terminal: .failed, replyText: "", replyImages: [], failureReason: reason) }
            }
            return false
        }
        if !unsavedConversationIDs.contains(conversationID), !unsavedMetadataIDs.contains(conversationID) {
            if selectedID == conversationID { errorMessage = nil }
            conversationErrors[conversationID] = nil
        }
        let usesTools = effectiveToolsEnabled || effectiveSubagentsEnabled
        generatingTaskIDs.insert(token)
        stoppingTaskIDs.remove(token)
        if !activeTaskOrder.contains(token) { activeTaskOrder.append(token) }
        generatingConversationIDs.insert(conversationID)
        stoppingConversationIDs.remove(conversationID)
        if !generationOrder.contains(conversationID) { generationOrder.append(conversationID) }
        do {
            let relayHop = DesktopBotCollaborationCoordinator.extractRelayHop(from: resolvedUserMessage)
            // Count the former tool-free receipt turn at the provider boundary, excluding explicit handoffs and wakes.
            if roundtripId != nil, !generativeUiRepairAttempted { cloudSelf?.recordDeliveryActivity("execute_start") }
            if disableTools, transientUserPrompt != nil, autoGreetContinuityId == nil, !isPluginWake {
                cloudSelf?.deliveryCounts.report_start += 1
                cloudSelf?.recordDeliveryActivity("report_start")
            }
            let run = try provider.start(
                configuration: configuration,
                apiKey: apiKey,
                messages: providerHistory,
                responseID: replyID,
                context: toolRunContext(
                    conversationID: conversationID,
                    toolsEnabled: effectiveToolsEnabled,
                    subagentsEnabled: effectiveSubagentsEnabled,
                    disableTools: disableTools,
                    allowMacUI: !isPluginWake && !resolvedIsVoiceDelegation && voiceCallID == nil && transientUserPrompt == nil &&
                        autoGreetContinuityId == nil && resolvedUserMessage?.role == .user && resolvedUserMessage?.botRelay == nil,
                    genUIPolicy: genUIPolicy,
                    relayHop: relayHop,
                    taskTitle: resolvedUserMessage?.text.isEmpty == false ? resolvedUserMessage?.text : resolvedTitle,
                    replyTools: replyTools, roundtripId: roundtripId,
                    storylineAnchor: isPluginWake || autoGreetContinuityId != nil ? nil : resolvedUserMessage,
                    persistTurns: { [weak self] turns in
                        guard let self else { return false }
                        return await self.persistAgentTurns(turns, owner: conversationID, token: token)
                    },
                    hasPendingSteer: { [weak self] in
                        self?.liveSupplements(owner: conversationID, token: token).isEmpty != true
                    },
                    drainSteer: { [weak self] in
                        self?.drainQueuedInstructions(owner: conversationID, token: token) ?? []
                    },
                    consumeEmittedImmediateAck: { [weak self] in
                        guard let self, var active = self.activeTasks[token] else { return nil }
                        let ack = active.emittedImmediateAckText ?? active.personaStatus?.consumeImmediateAck()
                        active.emittedImmediateAckText = nil
                        _ = active.personaStatus?.consumeImmediateAck()
                        self.activeTasks[token] = active
                        return ack
                    },
                    loadAPIKey: deferCredentialLoad ? settings.makeLiveAPIKeyLoader(for: configuration.id) : nil
                )
            )
            var state = ActiveGeneration(
                token: token,
                conversationID: conversationID,
                title: resolvedTitle,
                userMessageID: isPluginWake ? nil : resolvedUserMessage?.id,
                initialAssistantID: replyID,
                trailingStatusRowID: replyID,
                voiceCallID: voiceCallID,
                run: run,
                assistantID: replyID,
                prefixIDs: prefixIDs,
                ownedMessageIDs: [replyID],
                usesTools: usesTools,
                acceptsComposerFollowups: resolvedUserMessage != nil && resolvedUserMessage?.botRelay == nil
                    && !isPluginWake && !resolvedIsVoiceDelegation && voiceCallID == nil
                    && autoGreetContinuityId == nil && roundtripId == nil && transientUserPrompt == nil
                    && !generativeUiRepairAttempted,
                pendingPreflightRollback: preflightDraftRollback,
                task: nil,
                lastCheckpoint: Date(),
                immediateAckEnabled: immediateAckEnabled,
                immediateAckDomains: immediateAckDomains,
                isPluginWake: isPluginWake,
                autoGreetContinuityId: autoGreetContinuityId,
                roundtripId: roundtripId,
                roundtripSourceDeviceName: roundtripSourceDeviceName,
                genUIPolicy: genUIPolicy,
                generativeUiRequirement: generativeUiRequirement,
                generativeUiRepairAttempted: generativeUiRepairAttempted,
                generativeUiRepairNoticeID: generativeUiRepairNoticeID,
                generativeUiConfiguration: configuration,
                generativeUiApiKey: apiKey,
                generativeUiOriginalHistory: originalHistory,
                roundtripRepairOriginalAssistantIDs: roundtripRepairOriginalAssistantIDs
            )
            run.submittedText = statusInput?.trimmingCharacters(in: .whitespacesAndNewlines)
            run.onModelWaitStateChanged = { [weak self] waitState in
                guard let self, self.activeTasks[token] != nil else { return }
                let phrase = DesktopHumanStatusPhrase.modelWaitingPhrase(for: waitState)
                if self.activeModelWaitPhrases[token] != phrase {
                    self.activeModelWaitPhrases[token] = phrase
                }
                if case .retrying = waitState {
                    self.activeModelWaitRetrying.insert(token)
                } else {
                    self.activeModelWaitRetrying.remove(token)
                }
            }
            state.replyTools = replyTools
            #if !AMBER_MAC_PREVIEW && canImport(Shared)
            if directComposerInput, run.requiresAgentJournal,
               !isPluginWake, !isSpecialistBotForPlanning, !resolvedIsVoiceDelegation, voiceCallID == nil,
               transientUserPrompt == nil, roundtripId == nil, autoGreetContinuityId == nil,
               !generativeUiRepairAttempted, let user = resolvedUserMessage, triggerUserMessageID == user.id,
               user.ordinaryChatKind == "user_direct", autonomy?.permits(.continuation) == true {
                run.prepareAutonomyContext = { [weak self] in
                    guard let self else { return nil }
                    // The initial engine checkpoint has no assistant turns yet.
                    // Wait for the originating user message's own durable write.
                    await self.persistence?.value
                    guard !Task.isCancelled, self.activeTasks[token]?.userMessageID == user.id,
                          self.pendingConversationWrites[conversationID] == nil,
                          !self.stoppingTaskIDs.contains(token), self.backgroundTokens[token] == nil,
                          let current = self.conversations.first(where: { $0.id == conversationID })?.messages
                            .first(where: { $0.id == user.id }), current.text == user.text,
                          let offer = self.autonomy?.continuation(owner: conversationID, user: current,
                                                                  model: configuration, apiKeyIsEmpty: apiKey.isEmpty)
                    else { return nil }
                    self.activeTasks[token]?.run.permitsAutonomyOutput = offer.permits
                    self.activeTasks[token]?.run.autonomyContinuationHasWebLinks = offer.hasWebLinks
                    self.activeTasks[token]?.run.autonomyContinuationIncludesLocalNote = offer.includesLocalNote
                    return offer.text
                }
            }
            #endif
            var immediateAckLaunch: (history: [DesktopMessage], latest: String)?
            if !isPluginWake && specialistBots.find(conversationID: conversationID) == nil && !generativeUiRepairAttempted {
                state.personaStatus = makePersonaStatus(configuration: configuration, apiKey: apiKey)
                if let latest = resolvedUserMessage, autoGreetContinuityId == nil {
                    let history = topic.filter { $0.id != latest.id && !otherOwnedIDs.contains($0.id) }
                    let latestInput = statusInput ?? latest.textForEditing
                    state.personaStatus?.refresh(soul: agentSoul, systemPrompt: settings.systemPrompt, history: history,
                                                latest: latestInput, isAddition: false)
                    if immediateAckEnabled {
                        immediateAckLaunch = (history, latestInput)
                    }
                }
            }
            state.task = Task { [weak self] in
                for await _ in run.signals {
                    guard let self else { return }
                    if let id = self.backgroundTokens[token] {
                        await self.consumeBackground(run.drain(), id: id, token: token)
                        continue
                    }
                    guard self.activeTasks[token] != nil else { return }
                    self.apply(run.drain(), for: conversationID, token: token)
                    // Coalesce token bursts into ~30 layout passes a second; drain() returns everything that arrived.
                    try? await Task.sleep(for: .milliseconds(self.transcriptIsUserScrolling ? 250
                        : DesktopThermalPowerPolicy.shared.coalescingMilliseconds))
                }
            }
            activeTasks[token] = state
            if let launch = immediateAckLaunch {
                state.personaStatus?.refreshImmediateAck(
                    soul: agentSoul,
                    systemPrompt: settings.systemPrompt,
                    history: launch.history,
                    latest: launch.latest,
                    enabledCapabilityDomains: immediateAckDomains,
                    isAddition: false
                ) { [weak self] ack in
                    self?.applyPublishedImmediateAck(ack, conversationID: conversationID, token: token, isAddition: false)
                }
            }
            syncConversationGenerationFlags(conversationID)
        } catch {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            clearTask(token: token, conversationID: conversationID)
            failGenerationSetup(replyID, in: index, discardReply: generativeUiRepairAttempted)
            persist(conversations[index])
            recordError("无法开始生成，请检查服务商设置后重试。", owner: conversationID)
            if let roundtripId, !generativeUiRepairAttempted {
                inFlightRoundtripReplyIds.remove(roundtripId)
                let reason = error.localizedDescription
                Task { await self.finalizeCrossDeviceRoundtrip(roundtripId: roundtripId, terminal: .failed, replyText: "", replyImages: [], failureReason: reason) }
            }
            return false
        }
        return true
    }

    private func failGenerationSetup(_ replyID: UUID, in index: Int, discardReply: Bool) {
        guard let replyIndex = conversations[index].messages.firstIndex(where: { $0.id == replyID }) else { return }
        if discardReply {
            conversations[index].messages.remove(at: replyIndex)
        } else {
            conversations[index].messages[replyIndex].state = .failed
        }
    }

    func apply(_ events: [DesktopProviderEvent], checkpoint: Bool = true) {
        let target = selectedID.flatMap({ generatingConversationIDs.contains($0) ? $0 : nil }) ?? generationConversationID
        guard let conversationID = target else { return }
        apply(events, for: conversationID, checkpoint: checkpoint)
    }

    static func mergingImmediateAckPrefix(_ ack: String, into text: String) -> String {
        let trimmedAck = ack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAck.isEmpty else { return text }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty { return trimmedAck }
        if trimmedText.hasPrefix(trimmedAck) { return text }
        return "\(trimmedAck)\n\n\(text)"
    }

    func applyPublishedImmediateAck(_ ack: String, conversationID: UUID, token: UUID, isAddition: Bool) {
        let trimmed = ack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var active = activeTasks[token],
              active.conversationID == conversationID,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        if isAddition {
            // Interjection ack updates only the single-line status (matching iOS) and is discarded
            // if the user withdrew all supplements for this run before the callback arrived.
            let hasActiveSupplement = !liveSupplements(owner: conversationID, token: token).isEmpty || instructionQueue.contains {
                $0.conversationID == conversationID && $0.runID == token && $0.canInjectLive && $0.status == .delivering
            }
            guard hasActiveSupplement else { return }
            active.personaStatus?.publishPhrase(trimmed)
            return
        }
        guard !active.hasMainVisibleBodyArrived, active.emittedImmediateAckText == nil else { return }
        active.emittedImmediateAckText = trimmed
        active.personaStatus?.clearPhraseOnly()
        activeTasks[token] = active
        guard let messageID = active.assistantID ?? active.ownedMessageIDs.last,
              let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let previous = conversations[index].messages[messageIndex]
        guard previous.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let priorRevision = transcriptRevision, priorChange = transcriptTailChange
        var reply = previous
        reply.text = trimmed
        conversations[index].messages[messageIndex] = reply
        if messageIndex == conversations[index].messages.count - 1 {
            noteTranscriptTailUpdate(from: previous, to: reply, priorRevision: priorRevision, priorChange: priorChange)
        }
    }

    func apply(_ events: [DesktopProviderEvent], for conversationID: UUID, token: UUID? = nil, checkpoint: Bool = true) {
        let resolvedToken = token ?? activeTasks(in: conversationID).last?.token
        guard let resolvedToken,
              var active = activeTasks[resolvedToken],
              active.conversationID == conversationID,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        var events = events
        if !active.run.permitsOutput(events) {
            active.run.cancel()
            // A late revocation also invalidates earlier persisted snapshots.
            // Replace only this run's projections, leaving user supplements intact.
            let owned = Set(active.ownedMessageIDs)
            for i in conversations[index].messages.indices {
                let row = conversations[index].messages[i]
                guard owned.contains(row.id), row.role != .user else { continue }
                conversations[index].messages[i] = DesktopMessage(id: row.id, role: row.role, text: "", state: .cancelled)
            }
            events = [.cancelled]
        }
        bubbleArrivals[.local(conversationID, active.initialAssistantID)]?.updated = .now
        var terminal: DesktopMessageState?
        var failureMessage: String?
        for event in events {
            switch event {
            case .snapshot(let text, let reasoning, let canonicalJSON, let unsupportedPartCount, let tools):
                guard let messageID = active.assistantID ?? active.ownedMessageIDs.last,
                      let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { continue }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    active.hasMainVisibleBodyArrived = true
                    active.personaStatus?.markMainBodyArrived()
                }
                let effectiveText = active.emittedImmediateAckText.map { Self.mergingImmediateAckPrefix($0, into: text) } ?? text
                active.personaStatus?.received(text: effectiveText, tools: tools)
                updateAvatarToolActivity(token: resolvedToken, tools: tools)
                let priorRevision = transcriptRevision, priorChange = transcriptTailChange
                let previous = conversations[index].messages[messageIndex]
                var reply = previous
                reply.text = effectiveText
                reply.reasoning = reasoning
                reply.canonicalJSON = canonicalJSON
                reply.unsupportedPartCount = unsupportedPartCount
                reply.tools = tools
                if let callID = active.voiceCallID {
                    reply.markCascadedSpokenReply(callID: callID)
                }
                updateToolHeadline(&active, from: reply)
                conversations[index].messages[messageIndex] = reply
                if messageIndex == conversations[index].messages.count - 1 {
                    noteTranscriptTailUpdate(from: previous, to: reply, priorRevision: priorRevision, priorChange: priorChange)
                }
            case .transcript(let turns):
                guard !turns.isEmpty else { continue }
                var effectiveTurns = turns.compactMap { turn -> DesktopMessage? in
                    guard turn.tools.contains(where: { tool in
                        tool.name == DesktopTaskWatchTool.name || (active.run.handoffCallIDs.contains(tool.id)
                            && active.userMessageID.flatMap(existingBackground) != nil)
                    }) else { return turn }
                    var visible = turn
                    visible.removeHandoffTools(known: active.run.handoffCallIDs)
                    return visible.isEmptyHandoffSlot ? nil : visible
                }
                guard !effectiveTurns.isEmpty else { continue }
                if let reply = effectiveTurns.last(where: { $0.role == .assistant }) {
                    if !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        active.hasMainVisibleBodyArrived = true
                        active.personaStatus?.markMainBodyArrived()
                    }
                    active.personaStatus?.received(text: reply.text, tools: reply.tools)
                    updateAvatarToolActivity(token: resolvedToken, tools: reply.tools)
                }
                if let ack = active.emittedImmediateAckText, !ack.isEmpty,
                   let firstIdx = effectiveTurns.firstIndex(where: { $0.role == .assistant }),
                   effectiveTurns[firstIdx].canonicalJSON?.contains("voice_message") != true {
                    effectiveTurns[firstIdx].text = Self.mergingImmediateAckPrefix(ack, into: effectiveTurns[firstIdx].text)
                }
                let priorRevision = transcriptRevision, priorChange = transcriptTailChange
                let previousTail = conversations[index].messages.last
                let onlyTail = effectiveTurns.count == 1 && active.ownedMessageIDs.count == 1
                    && active.ownedMessageIDs.first == previousTail?.id
                replaceTaskTurnsInPlace(effectiveTurns, for: &active, in: &conversations[index].messages)
                let progressReply = effectiveTurns.first { $0.id == active.initialAssistantID || $0.id == active.assistantID }
                updateToolHeadline(&active, from: progressReply)
                let nextTail = conversations[index].messages.last
                if onlyTail, let previousTail, let nextTail {
                    noteTranscriptTailUpdate(from: previousTail, to: nextTail, priorRevision: priorRevision, priorChange: priorChange)
                }
                noteConversationHistory(conversations[index], edited: previousTail?.state == .streaming && nextTail?.state != .streaming)
            case .complete:
                terminal = .complete
            case .cancelled:
                terminal = .cancelled
            case .failed(let message):
                terminal = .failed
                failureMessage = message
                recordError(message, owner: conversationID)
            }
        }
        activeTasks[resolvedToken] = active
        if let rawTerminal = terminal {
            // If deferred Keychain preflight failed (e.g. missing API key) before any model output
            // arrived, roll back the uncommitted send and restore the user's draft so missing credentials
            // behave identically to synchronous validation without blocking MainActor on Keychain I/O.
            if rawTerminal == .failed,
               active.run.hasPreflightCredentialFailure,
               !active.hasMainVisibleBodyArrived,
               let rollback = active.pendingPreflightRollback {
                let rollbackIDs = Set(active.ownedMessageIDs + [rollback.userMessageID])
                let lastRollbackIndex = conversations[index].messages.lastIndex { rollbackIDs.contains($0.id) }
                let nothingAppendedAfter = lastRollbackIndex == conversations[index].messages.count - 1
                if nothingAppendedAfter {
                    conversations[index].messages.removeAll { rollbackIDs.contains($0.id) }
                    if let savedDraft = rollback.draft {
                        if conversationID == selectedID {
                            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                draft = savedDraft.text
                            } else if !savedDraft.text.isEmpty {
                                draft = savedDraft.text + "\n\n" + draft
                            }
                            if pendingAttachments.isEmpty && !savedDraft.documents.isEmpty {
                                pendingAttachments = savedDraft.documents
                                attachmentDraftAnchors[conversationID] = savedDraft.anchors
                            }
                            if pendingReplyDrafts[conversationID] == nil {
                                pendingReplyDrafts[conversationID] = rollback.replyTo
                            }
                        } else {
                            let existing = drafts[conversationID] ?? ""
                            drafts[conversationID] = existing.isEmpty ? savedDraft.text : (savedDraft.text + "\n\n" + existing)
                            if (attachments[conversationID] ?? []).isEmpty && !savedDraft.documents.isEmpty {
                                attachments[conversationID] = savedDraft.documents
                                attachmentDraftAnchors[conversationID] = savedDraft.anchors
                            }
                            if pendingReplyDrafts[conversationID] == nil {
                                pendingReplyDrafts[conversationID] = rollback.replyTo
                            }
                        }
                    }
                    persist(conversations[index])
                    clearTask(token: resolvedToken, conversationID: conversationID)
                    return
                }
            }
            var resolvedTerminal = rawTerminal
            // The engine's last error snapshot still contains input rejected by the
            // pre-request checkpoint. Leave that input in the queue, not in sent history.
            if rawTerminal != .complete, !active.failedInputCheckpoint.isEmpty {
                conversations[index].messages.removeAll { active.failedInputCheckpoint.contains($0.id) }
                active.ownedMessageIDs.removeAll { active.failedInputCheckpoint.contains($0) }
            }
            let ownedSet = Set(active.ownedMessageIDs)
            if active.assistantID == nil, resolvedTerminal != .complete {
                let reply = DesktopMessage(role: .assistant, text: "", state: resolvedTerminal)
                if let lastOwnedIndex = conversations[index].messages.lastIndex(where: { ownedSet.contains($0.id) }) {
                    conversations[index].messages.insert(reply, at: lastOwnedIndex + 1)
                } else if let userID = active.userMessageID,
                          let userIndex = conversations[index].messages.firstIndex(where: { $0.id == userID }) {
                    conversations[index].messages.insert(reply, at: userIndex + 1)
                } else {
                    conversations[index].messages.append(reply)
                }
                announceInsertion(reply, in: conversationID)
                bubbleArrivals[.local(conversationID, reply.rowIdentity)]?.inheritShown(
                    [.header],
                    from: bubbleArrivals[.local(conversationID, active.effectiveTrailingStatusRowID)]
                )
                active.ownedMessageIDs.append(reply.id)
                active.assistantID = reply.id
            }
            if let messageID = active.assistantID,
               let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) {
                conversations[index].messages[messageIndex].state = resolvedTerminal
                bubbleArrivals[.local(conversationID, conversations[index].messages[messageIndex].rowIdentity)]?.updated = .now
            }
            for ownedID in active.ownedMessageIDs where ownedID != active.assistantID {
                if let msgIdx = conversations[index].messages.firstIndex(where: { $0.id == ownedID }),
                   conversations[index].messages[msgIdx].state == .streaming {
                    conversations[index].messages[msgIdx].state = resolvedTerminal == .complete ? .complete : resolvedTerminal
                }
            }
            if active.run.silentWatchHandoff {
                Self.finishHandoffRows(active, in: &conversations[index].messages)
            }
            let turnMessages = conversations[index].messages.filter {
                $0.id == active.assistantID || ownedSet.contains($0.id)
            }
            let turnAssistants = turnMessages.filter { $0.role == .assistant }
            let completedToken = active.token
            let canonicalIDs = Set(conversations[index].messages.map(\.id))
            for queueIndex in instructionQueue.indices where instructionQueue[queueIndex].conversationID == conversationID
                && instructionQueue[queueIndex].runID == completedToken && !canonicalIDs.contains(instructionQueue[queueIndex].id) {
                instructionQueue[queueIndex].status = .pending
            }
            let pendingSupplement = instructionQueue.contains {
                $0.conversationID == conversationID && $0.kind == .supplement
                    && $0.runID == completedToken && $0.status == .pending
            }

            var repairFailed = false
            if active.generativeUiRepairAttempted {
                let unresolvedTools = DesktopGenerativeUiRequestPolicy.hasUnresolvedToolCall(in: turnAssistants)
                let repairIssue = (resolvedTerminal == .complete && !unresolvedTools)
                    ? DesktopGenerativeUiRequestPolicy.widgetIssue(
                        in: turnAssistants,
                        requirement: active.generativeUiRequirement
                    )
                    : "repair-round-not-completed"
                repairFailed = repairIssue != nil
                resolveGenerativeUiRepairNotice(active.generativeUiRepairNoticeID, in: index, succeeded: !repairFailed)
                if repairFailed, resolvedTerminal == .complete {
                    resolvedTerminal = .failed
                    if let messageID = active.assistantID,
                       let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) {
                        conversations[index].messages[messageIndex].state = .failed
                    }
                }
            } else if resolvedTerminal == .complete,
                      !isTerminating,
                      !stoppingTaskIDs.contains(completedToken),
                      !pendingSupplement,
                      active.run.permitsAutonomyOutput == nil,
                      active.generativeUiRequirement.required,
                      !DesktopGenerativeUiRequestPolicy.hasUnresolvedToolCall(in: turnAssistants),
                      let issue = DesktopGenerativeUiRequestPolicy.widgetIssue(
                          in: turnAssistants,
                          requirement: active.generativeUiRequirement
                      ),
                      let repairConfig = active.generativeUiConfiguration,
                      let repairApiKey = active.generativeUiApiKey,
                      let originalHistory = active.generativeUiOriginalHistory {
                let retryPrompt = DesktopGenerativeUiRequestPolicy.retryPrompt(
                    requirement: active.generativeUiRequirement,
                    previousIssue: issue
                )
                if !retryPrompt.isEmpty {
                    let repairNotice = DesktopGenerativeUiRequestPolicy.makeRepairNoticeMessage()
                    let previousID = turnMessages.last?.id ?? active.userMessageID
                    let noticeIndex = conversations[index].messages.firstIndex { $0.id == previousID }.map { $0 + 1 }
                        ?? conversations[index].messages.endIndex
                    conversations[index].messages.insert(repairNotice, at: noticeIndex)
                    let started = startGeneration(
                        conversationID: conversationID,
                        configuration: repairConfig,
                        apiKey: repairApiKey,
                        triggerUserMessageID: active.userMessageID,
                        taskTitle: active.title,
                        disableTools: true,
                        roundtripId: active.roundtripId,
                        roundtripSourceDeviceName: active.roundtripSourceDeviceName,
                        generativeUiRequirementOverride: active.generativeUiRequirement,
                        generativeUiRepairAttempted: true,
                        generativeUiRepairNoticeID: repairNotice.id,
                        generativeUiRetryPrompt: retryPrompt,
                        generativeUiRepairHistory: originalHistory + turnMessages,
                        roundtripRepairOriginalAssistantIDs: active.roundtripId == nil ? [] : Set(turnAssistants.map(\.id))
                    )
                    if started {
                        clearTask(token: completedToken, conversationID: conversationID)
                        return
                    }
                    resolveGenerativeUiRepairNotice(repairNotice.id, in: index, succeeded: false)
                    repairFailed = true
                    resolvedTerminal = .failed
                    failureMessage = DesktopGenerativeUiRequestPolicy.repairFailedText
                }
            }

            let terminal = resolvedTerminal

            // Publish at most one surface across all assistant messages owned by this turn.
            var canPublish = active.genUIPolicy.semanticGeneration && settings.intelligentUIEnabled
                && !conversations[index].messages.contains { message in
                    ownedSet.contains(message.id) && (message.tools.contains { $0.genUiSurfaceJSON != nil }
                        || message.parts.contains { $0.genUiSurfaceJSON != nil || $0.tool?.genUiSurfaceJSON != nil })
                }
            for msgIdx in conversations[index].messages.indices {
                let msg = conversations[index].messages[msgIdx]
                guard msg.role == .assistant,
                      msg.id == active.assistantID || ownedSet.contains(msg.id) else { continue }
                let finalized = DesktopGenUIWave2Runtime.finalizeAssistantGenUIFences(
                    in: msg,
                    succeeded: terminal == .complete,
                    enabled: canPublish,
                    allowLiveFence: active.genUIPolicy.liveWidgets && settings.genUILiveWidgetsEnabled
                )
                if finalized.parts.contains(where: { $0.genUiSurfaceJSON != nil }) { canPublish = false }
                if finalized != msg {
                    conversations[index].messages[msgIdx] = finalized
                }
            }

            active.replyTools?.finish(in: &conversations[index], owned: ownedSet, completed: terminal == .complete)
            if let task = active.roundtripId {
                for position in conversations[index].messages.indices {
                    let message = conversations[index].messages[position]
                    if message.role == .assistant, message.id == active.assistantID || ownedSet.contains(message.id)
                        || active.roundtripRepairOriginalAssistantIDs.contains(message.id) {
                        conversations[index].messages[position].markExecutionOutput(task: task, conversation: conversationID)
                    }
                }
            }
            if active.run.autonomyContinuationIncludesLocalNote {
                for position in conversations[index].messages.indices {
                    let message = conversations[index].messages[position]
                    if message.role == .assistant, message.id == active.assistantID || ownedSet.contains(message.id) {
                        conversations[index].messages[position].markLocalOnlyAutonomyReply()
                    }
                }
            }
            conversations[index].updatedAt = Date()
            persist(conversations[index])
            if !active.isPluginWake, active.roundtripId == nil, let cloudSelf, cloudSelf.cloudChatSyncEnabled {
                // An accepted supplement survives a failed or cancelled assistant turn.
                // Never upload an assistant reply that continued a local-only work note.
                let skipAssistantSync = active.run.autonomyContinuationIncludesLocalNote
                let completed = conversations[index].messages.filter {
                    ($0.id == active.assistantID || ownedSet.contains($0.id)) &&
                        ($0.role == .user || (!skipAssistantSync && $0.role == .assistant && resolvedTerminal == .complete))
                }
                cloudSelf.chatSync.enqueue(completed, owner: conversationID, store: cloudSelf)
            }
            let writer = persistence
            let finalAssistant = conversations[index].messages.last {
                $0.role == .assistant && ($0.id == active.assistantID || ownedSet.contains($0.id))
            }
            if settings.automaticSpeech, selectedID == conversationID, resolvedTerminal == .complete,
               !active.isPluginWake, active.autoGreetContinuityId == nil, active.roundtripId == nil,
               active.voiceCallID == nil, active.onVoiceReplyFinished == nil, active.replyTools?.replayedVoice != true {
                let replies = conversations[index].assistantsForSpeech(assistantID: active.assistantID, owned: ownedSet)
                speech.announce(replies, route: DesktopVoiceAudioPipeline.detectCoreAudioOutputRoute())
            }
            active.onVoiceReplyFinished?(finalAssistant)
            let continueSupplements = resolvedTerminal == .complete && pendingSupplement && !stoppingTaskIDs.contains(completedToken)
            if !continueSupplements, pendingSupplement {
                let anchorID = conversations[index].messages.last(where: {
                    $0.id == active.assistantID || ownedSet.contains($0.id)
                })?.id ?? conversations[index].messages.last?.id
                for idx in instructionQueue.indices where instructionQueue[idx].conversationID == conversationID
                    && instructionQueue[idx].kind == .supplement
                    && instructionQueue[idx].runID == completedToken
                    && instructionQueue[idx].status == .pending
                    && instructionQueue[idx].stalledAfterMessageID == nil {
                    instructionQueue[idx].stalledAfterMessageID = anchorID
                }
            }
            let notify = !active.isPluginWake && !active.usesTools && (terminal == .complete || terminal == .failed)
            clearTask(token: completedToken, conversationID: conversationID)
            if let roundtripId = active.roundtripId {
                let original = active.generativeUiRepairAttempted
                    ? conversations[index].messages.filter { active.roundtripRepairOriginalAssistantIDs.contains($0.id) }
                    : turnAssistants
                let returnedAssistants = if active.generativeUiRepairAttempted, !repairFailed {
                    original + turnAssistants
                } else {
                    original
                }
                let replyTexts = returnedAssistants
                    .map { stripAssistantBubbleSplitMarkers(text: $0.text).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let extractedImages = returnedAssistants.flatMap(\.images).filter { image in
                    !CrossDeviceScreenRelay.isCapture(id: "", mimeType: "image/jpeg", filename: image.name ?? image.title, textPreview: nil)
                }
                let returnsOriginalAfterRepairFailure = repairFailed && terminal == .failed
                    && (!replyTexts.isEmpty || !extractedImages.isEmpty)
                let replyText = (replyTexts + (returnsOriginalAfterRepairFailure ? [DesktopGenerativeUiRequestPolicy.repairFailedText] : []))
                    .joined(separator: "\n\n")
                let reason = failureMessage
                Task { @MainActor [weak self] in
                    await writer?.value
                    await self?.finalizeCrossDeviceRoundtrip(
                        roundtripId: roundtripId,
                        terminal: returnsOriginalAfterRepairFailure ? .complete : terminal,
                        replyText: replyText,
                        replyImages: extractedImages,
                        failureReason: reason
                    )
                }
            }
            if let greetId = active.autoGreetContinuityId {
                let producedText = finalAssistant?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                Task {
                    await writer?.value
                    inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
                    if (terminal == .complete && producedText && !unsavedConversationIDs.contains(conversationID))
                        || terminal == .cancelled {
                        DesktopContinuityContextRecord.markAutoGreeted(
                            continuityId: greetId,
                            for: conversationID,
                            defaults: cloudSelf?.defaults ?? .standard
                        )
                    }
                }
            }
            handleBotTurnFinished(
                conversationID: conversationID,
                token: completedToken,
                terminal: terminal,
                assistantMessageID: finalAssistant?.id,
                replyText: finalAssistant?.text
            )
            if notify {
                Task {
                    await writer?.value
                    guard !unsavedConversationIDs.contains(conversationID),
                          conversations.contains(where: { $0.id == conversationID }) else { return }
                    _ = await notifications.notify(
                        runID: completedToken,
                        conversationID: conversationID,
                        outcome: terminal == .complete ? .completed : .failed
                    )
                }
            }
            // stopAll can synchronously deliver the cancellation that frees a slot.
            guard !isTerminating else { return }
            if conversationID == resolvedMainConversationID, terminal == .complete || terminal == .failed {
                plugins.dispatchHook("after_turn", turn: .init(turnId: completedToken.uuidString,
                    toolCallCount: turnAssistants.reduce(0) { $0 + $1.tools.count }, hadError: terminal == .failed),
                    automatic: active.isPluginWake || active.autoGreetContinuityId != nil)
            }
            if continueSupplements {
                readySupplementRuns[conversationID, default: []].append(completedToken)
                let transitionID = Self.transitionStatusRowID(for: conversationID)
                if conversationID == selectedID, bubbleArrivals[.local(conversationID, transitionID)] == nil {
                    bubbleArrivals.insert(.local(conversationID, transitionID))
                }
            }
            let suppressAutoDequeue = resolvedTerminal == .cancelled && active.suppressAutoDequeueOnCancel
            let hasQueuedWork = !suppressAutoDequeue && (!readySupplementRuns.isEmpty || instructionQueue.contains {
                $0.kind == .newTask && $0.status == .pending
            })
            if hasQueuedWork {
                let followupToken = UUID()
                let task = Task { [weak self] in
                    await writer?.value
                    guard let self, self.queuedRequestTasks[conversationID]?.token == followupToken else { return }
                    self.queuedRequestTasks[conversationID] = nil
                    guard !Task.isCancelled else { return }
                    if self.unsavedConversationIDs.contains(conversationID) {
                        self.readySupplementRuns[conversationID] = nil
                    }
                    self.startNextQueuedNewTasks(preferredOwner: conversationID)
                    _ = self.dispatchNextPendingRoundtripIfIdle(for: conversationID)
                }
                queuedRequestTasks[conversationID] = (followupToken, task)
            }
            if selectedID == conversationID { reloadFiles() }
            if terminal == .complete && !generatingConversationIDs.contains(conversationID) {
                scheduleAutomaticCompaction(owner: conversationID)
            }
            if !hasQueuedWork {
                let pendingBackgroundIDs = agentTasks.records
                    .filter {
                        $0.background?.origin == conversationID
                            && $0.background?.paused != true
                            && ($0.background?.noticeID != nil || $0.background?.pendingStageNotices?.isEmpty == false)
                    }
                    .map(\.id)
                if !pendingBackgroundIDs.isEmpty {
                    Task { @MainActor [weak self] in
                        await writer?.value
                        guard let self, !self.isTerminating else { return }
                        for bgID in pendingBackgroundIDs {
                            await self.deliverBackgroundResult(bgID)
                        }
                    }
                }
                if !dispatchNextPendingRoundtripIfIdle(for: conversationID) {
                    dispatchPendingHandoffAutoGreetIfIdle(for: conversationID)
                }
            }
        } else if checkpoint, Date().timeIntervalSince(active.lastCheckpoint) >= 2.5 {
            active.lastCheckpoint = Date()
            activeTasks[resolvedToken] = active
            persist(conversations[index], streamingCheckpoint: true)
        }
    }

    private func resolveGenerativeUiRepairNotice(_ noticeID: UUID?, in index: Int, succeeded: Bool) {
        guard let noticeIndex = conversations[index].messages.firstIndex(where: {
            DesktopGenerativeUiRequestPolicy.isGeneratedRepairNotice($0, expectedID: noticeID)
        }) else { return }
        if succeeded {
            conversations[index].messages.remove(at: noticeIndex)
        } else {
            let text = DesktopGenerativeUiRequestPolicy.repairFailedText
            conversations[index].messages[noticeIndex].text = text
            conversations[index].messages[noticeIndex].parts = [.text(text)]
        }
    }

    private func updateToolHeadline(_ active: inout ActiveGeneration, from reply: DesktopMessage?) {
        let headline = reply.flatMap { message -> String? in
            guard let tool = message.tools.last(where: { $0.status == .running || $0.status == .pending }) ?? message.tools.last else { return nil }
            return DesktopHumanStatusPhrase.livePhrase(for: tool, hidesDetails: true)
        }
        guard headline != active.toolHeadline else { return }
        active.toolHeadline = headline
        activeToolHeadlines[active.token] = headline
    }

    private func replaceTaskTurnsInPlace(
        _ turns: [DesktopMessage],
        for active: inout ActiveGeneration,
        in messages: inout [DesktopMessage]
    ) {
        let ownedSet = Set(active.ownedMessageIDs)
        func mergePreservedInteractionMetadata(_ incoming: inout [DesktopMessage], from previous: ArraySlice<DesktopMessage>) {
            var previousByID: [UUID: DesktopMessage] = [:]
            for item in previous { previousByID[item.id] = item }
            if let first = previous.first(where: { $0.role == .assistant && ownedSet.contains($0.id) }), !first.variantIDs.isEmpty,
               let reply = incoming.firstIndex(where: { $0.role == .assistant }), incoming[reply].variantIDs.isEmpty {
                incoming[reply].variantIDs = first.variantIDs.map { $0 == first.id ? incoming[reply].id : $0 }
            }
            for idx in incoming.indices {
                if let prior = previousByID[incoming[idx].id] {
                    if incoming[idx].originRef == nil { incoming[idx].originRef = prior.originRef }
                    if incoming[idx].replyTo == nil { incoming[idx].replyTo = prior.replyTo }
                    if incoming[idx].botRelay == nil { incoming[idx].botRelay = prior.botRelay }
                    if !prior.reactions.isEmpty {
                        for (actor, reaction) in prior.reactions {
                            if let current = incoming[idx].reactions[actor] {
                                if reaction.seq > current.seq || (reaction.seq == current.seq && reaction.updatedAtMs > current.updatedAtMs) {
                                    incoming[idx].reactions[actor] = reaction
                                }
                            } else {
                                incoming[idx].reactions[actor] = reaction
                            }
                        }
                    }
                }
            }
        }

        var incoming = turns
        let previousAssistantID = active.assistantID
        let previousTrailingID = active.effectiveTrailingStatusRowID
        if selectedID == active.conversationID {
            for turn in turns {
                if !ownedSet.contains(turn.id) {
                    announceInsertion(turn, in: active.conversationID, localSend: turn.role == .user)
                } else if turn.role == .assistant {
                    bubbleArrivals[.local(active.conversationID, turn.rowIdentity)]?.updated = .now
                }
            }
            if previousAssistantID == nil, let lastTurn = turns.last, lastTurn.role == .assistant {
                if let detachedTicket = bubbleArrivals[.local(active.conversationID, active.detachedStatusRowID)] {
                    bubbleArrivals[.local(active.conversationID, lastTurn.rowIdentity)]?.inheritShown(
                        [.header, .status],
                        from: detachedTicket
                    )
                }
                if lastTurn.rowIdentity != previousTrailingID,
                   let previousTicket = bubbleArrivals[.local(active.conversationID, previousTrailingID)] {
                    bubbleArrivals[.local(active.conversationID, lastTurn.rowIdentity)]?.inheritShown(
                        [.header, .status],
                        from: previousTicket
                    )
                }
            }
        }
        if let callID = active.voiceCallID {
            for index in incoming.indices {
                incoming[index].markCascadedSpokenReply(callID: callID)
            }
        }
        func updateActiveTrailingIdentity(_ active: inout ActiveGeneration, incoming: [DesktopMessage]) {
            active.ownedMessageIDs = incoming.map(\.id)
            if let last = incoming.last, last.role == .assistant {
                active.assistantID = last.id
                active.trailingStatusRowID = last.id
            } else {
                active.assistantID = nil
                if active.conversationID == selectedID,
                   bubbleArrivals[.local(active.conversationID, active.detachedStatusRowID)] == nil {
                    bubbleArrivals.insert(.local(active.conversationID, active.detachedStatusRowID))
                }
                // Reuse initialAssistantID when no assistant turn has claimed it yet so the live
                // trailing status row shares the exact identity the incoming assistant will take.
                let initialOccupied = incoming.contains { $0.id == active.initialAssistantID }
                if initialOccupied && active.effectiveTrailingStatusRowID == active.initialAssistantID {
                    active.trailingStatusRowID = UUID()
                } else if !initialOccupied {
                    active.trailingStatusRowID = active.initialAssistantID
                }
            }
        }
        if let firstOwned = messages.firstIndex(where: { ownedSet.contains($0.id) }),
           let lastOwned = messages.lastIndex(where: { ownedSet.contains($0.id) }),
           firstOwned <= lastOwned {
            let previous = messages[firstOwned...lastOwned]
            mergePreservedInteractionMetadata(&incoming, from: previous)
            let unowned = previous.filter { !ownedSet.contains($0.id) }
            messages.replaceSubrange(firstOwned...lastOwned, with: incoming + unowned)
            updateActiveTrailingIdentity(&active, incoming: incoming)
            return
        }
        let prefix = Array(messages.prefix(active.prefixIDs.count))
        guard prefix.map(\.id) == active.prefixIDs else { return }
        let previous = messages.dropFirst(prefix.count)
        mergePreservedInteractionMetadata(&incoming, from: previous)
        let unowned = previous.filter { !ownedSet.contains($0.id) }
        messages = prefix + incoming + unowned
        updateActiveTrailingIdentity(&active, incoming: incoming)
    }

    func persistAgentTurns(_ turns: [DesktopMessage], owner: UUID, token: UUID) async -> Bool {
        func saveBackground(_ id: UUID) async -> Bool {
            guard let run = backgroundGenerations[id], run.permitsOutput([.transcript(turns)]) else { return false }
            return await agentTasks.checkpointBackground(id, turns: turns)
        }
        if let id = backgroundTokens[token] { return await saveBackground(id) }
        guard !isStorageReadOnlyLegacyFallback else { return false }
        guard let active = activeTasks[token], active.conversationID == owner,
              let current = conversations.first(where: { $0.id == owner }) else { return false }
        let ownedSet = Set(active.ownedMessageIDs)
        let hasOwnedSlot = current.messages.contains { ownedSet.contains($0.id) }
        let hasPrefixMatch = current.messages.prefix(active.prefixIDs.count).map(\.id) == active.prefixIDs
        guard hasOwnedSlot || hasPrefixMatch else { return false }
        apply([.transcript(turns)], for: owner, token: token, checkpoint: false)
        guard activeTasks[token] != nil, let value = conversations.first(where: { $0.id == owner }) else { return false }
        persist(value)
        let writer = persistence
        await writer?.value
        if let id = backgroundTokens[token] { return await saveBackground(id) }
        guard active.run.permitsOutput([]) else {
            apply([.cancelled], for: owner, token: token)
            return false
        }
        if unsavedConversationIDs.contains(owner), turns.last?.role == .user {
            let tail = Set(turns.reversed().prefix { $0.role == .user }.map(\.id))
            activeTasks[token]?.failedInputCheckpoint = Set(instructionQueue.filter {
                $0.conversationID == owner && $0.runID == token && $0.kind == .supplement && tail.contains($0.id)
            }.map(\.id))
        } else {
            activeTasks[token]?.failedInputCheckpoint = []
        }
        return activeTasks[token] != nil
            && conversations.contains(where: { $0.id == owner })
            && !unsavedConversationIDs.contains(owner)
    }

    /// Stops a single active task by its run token without affecting other tasks in the same conversation.
    func stopTask(_ token: UUID) {
        guard let active = activeTasks[token], !stoppingTaskIDs.contains(token) else { return }
        stoppingTaskIDs.insert(token)
        active.personaStatus?.clear()
        if supplementTargets[active.conversationID] == token {
            supplementTargets[active.conversationID] = nil
        }
        syncConversationGenerationFlags(active.conversationID)
        active.run.cancel()
        apply(active.run.drain(), for: active.conversationID, token: token)
    }

    /// Stops either a specific task (`id` is a task token or message ID owned by a task) or a conversation.
    func stop(_ id: UUID? = nil) {
        if let id {
            if activeTasks[id] != nil {
                stopTask(id)
                return
            }
            if let matchedTask = activeTask(forMessageID: id) {
                stopTask(matchedTask.token)
                return
            }
        }
        if id == nil, let supplementRunID = selectedSupplementRunID {
            stopTask(supplementRunID)
            return
        }
        let target: UUID?
        if let id {
            target = id
        } else if let selectedID,
                  generatingConversationIDs.contains(selectedID)
                    || mutatingBranchConversationIDs.contains(selectedID)
                    || queuedRequestTasks[selectedID] != nil {
            target = selectedID
        } else {
            target = generationConversationID ?? mutatingBranchConversationIDs.first ?? queuedRequestTasks.keys.first
        }
        guard let owner = target else { return }
        readySupplementRuns[owner] = nil
        queuedRequestTasks[owner]?.task.cancel()
        queuedRequestTasks[owner] = nil
        if mutatingBranchConversationIDs.contains(owner) { branchGenerationCancelled.insert(owner) }
        let tasks = activeTasks(in: owner)
        for task in tasks {
            activeTasks[task.token]?.suppressAutoDequeueOnCancel = true
        }
        for task in tasks where !stoppingTaskIDs.contains(task.token) {
            stopTask(task.token)
        }
        // Conversation-level stop cancels any follow-up auto-dequeue scheduled synchronously by `.cancelled`.
        readySupplementRuns[owner] = nil
        queuedRequestTasks[owner]?.task.cancel()
        queuedRequestTasks[owner] = nil
    }

    func stopAll() {
        readySupplementRuns.removeAll()
        botDispatchQueues.removeAll()
        for owner in Array(queuedRequestTasks.keys) {
            queuedRequestTasks[owner]?.task.cancel()
            queuedRequestTasks[owner] = nil
        }
        for owner in mutatingBranchConversationIDs { branchGenerationCancelled.insert(owner) }
        for token in activeTaskOrder { stopTask(token) }
    }

    func beginTermination() {
        isTerminating = true
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        autonomy?.interrupt()
        #endif
        voiceCall.endCall()
    }

    func resumeAfterCancelledTermination(resumeQueue: Bool = true) {
        scheduler?.resumeAfterCancelledTermination()
        isTerminating = false
        if resumeQueue { startNextQueuedNewTasks() }
    }

    private func updateAvatarToolActivity(token: UUID, tools: [DesktopToolCall]) {
        let activeNames = tools.filter { $0.status == .running || $0.status == .pending }.map(\.name)
        let activity = DesktopAvatarSlot.toolActivity(activeNames)
        if avatarToolActivities[token] != activity { avatarToolActivities[token] = activity }
    }

    func clearTask(token: UUID, conversationID: UUID? = nil) {
        let owner = conversationID ?? activeTasks[token]?.conversationID
        activeTasks[token]?.personaStatus?.clear()
        activeTasks[token]?.replyTools?.discard()
        activeTasks[token] = nil
        if avatarToolActivities[token] != nil { avatarToolActivities[token] = nil }
        if activeToolHeadlines[token] != nil { activeToolHeadlines[token] = nil }
        if activeModelWaitPhrases[token] != nil { activeModelWaitPhrases[token] = nil }
        activeModelWaitRetrying.remove(token)
        generatingTaskIDs.remove(token)
        stoppingTaskIDs.remove(token)
        activeTaskOrder.removeAll { $0 == token }
        if let owner {
            syncConversationGenerationFlags(owner)
        }
    }

    func clearGeneration(for conversationID: UUID? = nil) {
        guard let owner = conversationID ?? generationConversationID else { return }
        let tokens = activeTasks(in: owner).map(\.token)
        for token in tokens {
            botCompletionCallbacks[token] = nil
            activeTasks[token]?.personaStatus?.clear()
            activeTasks[token]?.task?.cancel()
            activeTasks[token]?.replyTools?.discard()
            activeTasks[token] = nil
            if avatarToolActivities[token] != nil { avatarToolActivities[token] = nil }
            if activeToolHeadlines[token] != nil { activeToolHeadlines[token] = nil }
            if activeModelWaitPhrases[token] != nil { activeModelWaitPhrases[token] = nil }
            activeModelWaitRetrying.remove(token)
            generatingTaskIDs.remove(token)
            stoppingTaskIDs.remove(token)
            activeTaskOrder.removeAll { $0 == token }
        }
        syncConversationGenerationFlags(owner)
    }

    // MARK: - Voice Call Integration

    /// Appends a visible user text/file message sent during an active voice call without
    /// starting an independent text-composer generation (the active voice transport owns the reply).
    @discardableResult
    func appendVisibleVoiceCallTextMessage(
        _ rawText: String,
        document: DesktopImportedDocument? = nil,
        in id: UUID
    ) -> UUID? {
        guard !isStorageReadOnlyLegacyFallback,
              !isLoading, !mutatingBranchConversationIDs.contains(id), !isManagingBackup,
              loadedConversationIDs.contains(id),
              let index = conversations.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || document != nil else { return nil }
        let attachments = document.map { [DesktopMessageAttachment($0)] } ?? []
        let displayText = trimmed.isEmpty ? (document.map { "请朗读《\($0.name)》" } ?? "") : trimmed
        guard var message = try? provider.userMessage(id: UUID(), text: displayText, attachments: attachments) else {
            return nil
        }
        message.state = .complete
        let convString = id.uuidString.lowercased()
        message.originRef = DesktopMessageOriginRef(
            conversationId: convString,
            originLedgerId: "local:\(convString)",
            eventId: message.id.uuidString.lowercased()
        )
        conversations[index].messages.append(message)
        if conversations[index].messages.count == 1 {
            conversations[index].title = String(displayText.prefix(60))
            persistMetadata(conversations[index])
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        if let cloudSelf { cloudSelf.chatSync.enqueue([message], owner: id, store: cloudSelf) }
        return message.id
    }

    /// Submits a spoken user utterance into the active conversation and starts generation,
    /// returning the run token and initial assistant message ID for live delta streaming.
    func sendVoiceCallMessage(
        _ rawText: String,
        in id: UUID,
        delegationItemId: String? = nil,
        voiceCallID: String? = nil,
        visibleMessageID: UUID? = nil
    ) -> (conversationID: UUID, runToken: UUID, assistantID: UUID)? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard !isLoading, !mutatingBranchConversationIDs.contains(id), !isManagingBackup,
              loadedConversationIDs.contains(id), let index = conversations.firstIndex(where: { $0.id == id }) else {
            errorMessage = "通话所在的会话暂时不可用。"
            return nil
        }
        if hasBackgroundWriter(id) {
            errorMessage = "后台任务正在这条会话中运行，请等它结束后再发起语音消息。"
            return nil
        }
        do {
            // Realtime delegates work to the main agent. Only cascaded dialogue uses the voice slot.
            let request = try requestConfiguration(delegationItemId == nil ? .voice : nil,
                                                   conversationID: id, submission: [], chatText: text)

            let triggerID: UUID
            if let visibleMessageID,
               conversations[index].messages.contains(where: { $0.id == visibleMessageID }) {
                triggerID = visibleMessageID
            } else {
                var message = try provider.userMessage(id: UUID(), text: text, attachments: [])
                let convString = id.uuidString.lowercased()
                message.originRef = DesktopMessageOriginRef(
                    conversationId: convString,
                    originLedgerId: "local:\(convString)",
                    eventId: message.id.uuidString.lowercased()
                )
                if let delegationItemId {
                    try message.markVoiceDelegation(itemId: delegationItemId)
                } else if let voiceCallID {
                    message.markVoiceCallTranscript(callID: voiceCallID)
                }
                conversations[index].messages.append(message)
                if delegationItemId == nil && conversations[index].messages.count == 1 {
                    conversations[index].title = String(text.prefix(60))
                    persistMetadata(conversations[index])
                }
                triggerID = message.id
            }

            let previousTokens = Set(activeTaskOrder)
            let taskTitle = Self.shortTaskTitle(from: text)
            startGeneration(
                conversationID: id,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: triggerID,
                taskTitle: taskTitle,
                statusInput: text,
                voiceCallID: delegationItemId == nil && visibleMessageID == nil ? voiceCallID : nil,
                isVoiceDelegation: delegationItemId != nil
            )

            guard let newToken = activeTaskOrder.last(where: { !previousTokens.contains($0) }),
                  let active = activeTasks[newToken] else {
                return nil
            }
            return (id, newToken, active.initialAssistantID)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Appends a completed real-time voice turn (user or assistant) into conversation history,
    /// tagged with `callID` when part of a voice call so it stays in LLM context and rolls into the call card.
    @discardableResult
    func appendRealtimeVoiceTranscriptMessage(
        role: DesktopMessageRole,
        text: String,
        callID: String? = nil,
        isFinal: Bool = true,
        in conversationID: UUID
    ) -> UUID? {
        guard !isStorageReadOnlyLegacyFallback else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        var message = DesktopMessage(role: role, text: trimmed, state: .complete, createdAt: Date())
        let convString = conversationID.uuidString.lowercased()
        message.originRef = DesktopMessageOriginRef(
            conversationId: convString,
            originLedgerId: "local:\(convString)",
            eventId: message.id.uuidString.lowercased()
        )
        if let callID {
            message.markVoiceCallTranscript(callID: callID)
        }
        if !isFinal { message.markProvisionalVoiceTranscript() }
        conversations[index].messages.append(message)
        if conversations[index].messages.count == 1, role == .user {
            conversations[index].title = String(trimmed.prefix(60))
            persistMetadata(conversations[index])
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        if isFinal, let cloudSelf { cloudSelf.chatSync.enqueue([message], owner: conversationID, store: cloudSelf) }
        return message.id
    }

    /// Updates a previously flushed real-time voice transcript bubble in-place while preserving call metadata.
    func updateRealtimeVoiceTranscriptMessage(id messageID: UUID, text: String, isFinal: Bool = true, in conversationID: UUID) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let convIndex = conversations.firstIndex(where: { $0.id == conversationID }),
              let msgIndex = conversations[convIndex].messages.lastIndex(where: { $0.id == messageID }) else {
            return
        }
        var message = conversations[convIndex].messages[msgIndex]
        guard message.text.trimmingCharacters(in: .whitespacesAndNewlines) != trimmed ||
              (isFinal && message.isProvisionalVoiceTranscript) else { return }
        message.updateTextPreservingVoiceCallMetadata(trimmed)
        if !isFinal { message.markProvisionalVoiceTranscript() }
        conversations[convIndex].messages[msgIndex] = message
        if msgIndex == 0 && conversations[convIndex].messages[msgIndex].role == .user {
            conversations[convIndex].title = String(trimmed.prefix(60))
            persistMetadata(conversations[convIndex])
        }
        conversations[convIndex].updatedAt = Date()
        persist(conversations[convIndex])
        if isFinal, let cloudSelf { cloudSelf.chatSync.enqueue([message], owner: conversationID, store: cloudSelf) }
    }

    /// Appends or updates the single call-end summary card for `callID` in the conversation timeline.
    func appendVoiceCallSummaryMarker(
        callID: String = UUID().uuidString.lowercased(),
        durationSeconds: Int,
        turnCount: Int,
        in conversationID: UUID
    ) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let entries = DesktopVoiceCallCardModel.transcriptEntries(
            forCallID: callID,
            in: conversations[index].messages
        )
        let resolvedTurns = DesktopVoiceCallCardModel.resolvedTurnCount(
            entries: entries,
            reportedTurnCount: turnCount
        )
        guard resolvedTurns > 0 || !entries.isEmpty else { return }

        let input = entries.map {
            VoiceCallTranscriptEntry(id: $0.id.uuidString, isUser: $0.role == .user, text: $0.text, timestampLabel: nil)
        }
        let summarize = voiceSummarizer()
        var minutes = VoiceCallMinutes.initial(input, available: summarize != nil)
        let previous = conversations[index].messages.last(where: { $0.voiceCallSummary?.callID == callID })?.voiceCallSummary
        var attempt: VoiceMinutesAttempt?
        if minutes.digestStatus == .generating {
            attempt = VoiceMinutesAttempt(callID)
            if let attempt { minutes = (previous?.digest ?? minutes).generating(attempt.id) }
            else { minutes = previous?.digest ?? .init(digestStatus: .failed) }
        }
        let summary = DesktopVoiceCallSummary(
            callID: callID,
            durationSeconds: max(0, durationSeconds),
            turnCount: resolvedTurns,
            previewLines: DesktopVoiceCallCardModel.previewLines(from: entries),
            minutes: minutes
        )
        if let existingIndex = conversations[index].messages.lastIndex(where: { $0.voiceCallSummary?.callID == callID }) {
            var updated = conversations[index].messages.remove(at: existingIndex)
            updated.applyVoiceCallSummary(summary)
            conversations[index].messages.append(updated)
        } else {
            let message = DesktopMessage.voiceCallSummaryMessage(summary: summary)
            conversations[index].messages.append(message)
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        if previous == nil && !entries.isEmpty {
            let writer = persistence
            Task { [weak self] in
                await writer?.value
                guard let self, !unsavedConversationIDs.contains(conversationID),
                      conversations.first(where: { $0.id == conversationID })?.messages.contains(where: {
                          $0.voiceCallSummary?.callID == callID
                      }) == true else { return }
                plugins.dispatchHook("voice_call.ended", metadata: .ended(
                    callId: callID, durationSec: summary.durationSeconds, turnCount: summary.turnCount))
            }
        }
        if let attempt, let summarize {
            generateMinutes(attempt, duration: summary.durationSeconds, entries: input, owner: conversationID, summarize: summarize)
        }
    }

    private func voiceSummarizer() -> (@MainActor (String) async -> String?)? {
        guard var request = try? requestConfiguration(.recap),
              let index = request.0.models.firstIndex(where: { $0.id == request.0.selectedModel?.id }) else { return nil }
        request.0.models[index].maxOutputTokens = 1600
        request.0.models[index].temperature = 0.2
        request.0.models[index].reasoning = .off
        request.0.models[index].customBody = nil
        return { [provider] prompt in
            let run = try? provider.start(configuration: request.0, apiKey: request.1,
                                          messages: [DesktopMessage(role: .user, text: prompt)], responseID: UUID())
            return await run?.finalText()
        }
    }

    func retryVoiceMinutes(_ callID: String, in owner: UUID) {
        guard !isStorageReadOnlyLegacyFallback,
              let i = conversations.firstIndex(where: { $0.id == owner }),
              let j = conversations[i].messages.lastIndex(where: { $0.voiceCallSummary?.callID == callID }),
              var summary = conversations[i].messages[j].voiceCallSummary,
              summary.digest.digestStatus != .generating else { return }
        let input = DesktopVoiceCallCardModel.transcriptEntries(forCallID: callID, in: conversations[i].messages).map {
            VoiceCallTranscriptEntry(id: $0.id.uuidString, isUser: $0.role == .user, text: $0.text, timestampLabel: nil)
        }
        let summarize = voiceSummarizer()
        guard !input.isEmpty else { return }
        guard let summarize else {
            summary.minutes = summary.digest.recovered
            conversations[i].messages[j].applyVoiceCallSummary(summary)
            persist(conversations[i])
            return
        }
        guard let attempt = VoiceMinutesAttempt(callID) else { return }
        summary.minutes = summary.digest.generating(attempt.id)
        conversations[i].messages[j].applyVoiceCallSummary(summary)
        persist(conversations[i])
        generateMinutes(attempt, duration: summary.durationSeconds, entries: input, owner: owner, summarize: summarize)
    }

    private func generateMinutes(_ attempt: VoiceMinutesAttempt, duration: Int, entries: [VoiceCallTranscriptEntry],
                                 owner: UUID, summarize: @escaping @MainActor (String) async -> String?) {
        let save = persistence
        Task { @MainActor in
            var result: VoiceCallMinutes?
            defer {
                finishVoiceMinutes(attempt, owner: owner, result: result)
                attempt.finish()
            }
            await save?.value
            guard !Task.isCancelled, !isStorageReadOnlyLegacyFallback, !unsavedConversationIDs.contains(owner) else { return }
            result = await VoiceCallPostCallExtractor.summarizeWithAuxModel(
                entries: entries, durationSeconds: duration, auxSummarizer: summarize)?.minutes
        }
    }

    private func finishVoiceMinutes(_ attempt: VoiceMinutesAttempt, owner: UUID, result: VoiceCallMinutes?) {
        guard let i = conversations.firstIndex(where: { $0.id == owner }),
              let j = conversations[i].messages.lastIndex(where: { $0.voiceCallSummary?.callID == attempt.callID }),
              var current = conversations[i].messages[j].voiceCallSummary,
              current.digest.generationOwner == attempt.id else { return }
        current.minutes = Task.isCancelled || isStorageReadOnlyLegacyFallback ? current.digest.recovered
            : result ?? current.digest.recovered
        conversations[i].messages[j].applyVoiceCallSummary(current)
        if !isStorageReadOnlyLegacyFallback { persist(conversations[i]) }
    }

    /// §4: Persists or updates a `crossDeviceCard` message in the target (or currently selected) local conversation
    /// so it survives app restart and is directly readable by the local Mac Agent.
    @discardableResult
    func appendOrUpdateCrossDeviceCard(_ card: CrossDeviceCard, conversationIdHex: String? = nil) -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        let targetID: UUID? = {
            if let hex = conversationIdHex?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hex.isEmpty,
               let parsed = UUID(uuidString: hex) {
                return parsed
            }
            return selectedID
        }()
        guard let targetID,
              let index = conversations.firstIndex(where: { $0.id == targetID }) else {
            return false
        }
        if let existingIndex = conversations[index].messages.lastIndex(where: { $0.crossDeviceCard?.cardId == card.cardId }) {
            var updated = conversations[index].messages[existingIndex]
            if card.status == .running, let existing = updated.crossDeviceCard, existing.status != .running { return true }
            updated.applyCrossDeviceCard(card)
            conversations[index].messages[existingIndex] = updated
        } else {
            let inserted = DesktopMessage.crossDeviceCardMessage(card: card)
            announceInsertion(inserted, in: conversations[index].id)
            conversations[index].messages.append(inserted)
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        return true
    }

    func persistCrossDeviceCard(_ card: CrossDeviceCard, conversationIdHex: String?) async -> Bool {
        await waitUntilLoaded()
        let fallback = selectedID
        let pendingApproval = card.kind == .approval && card.status == .pending
        var target = conversationIdHex == nil ? fallback : conversationIdHex.flatMap(UUID.init(uuidString:))
        if let id = target, !conversations.contains(where: { $0.id == id }) {
            do {
                if let loaded = try await storage.load(id) {
                    if !conversations.contains(where: { $0.id == id }) { insertLoadedConversation(loaded) }
                } else {
                    target = nil
                }
            } catch { return false }
        }
        // Only a missing foreign approval target may fall back. A failed write must stay with its owner.
        if pendingApproval {
            do {
                if let existing = try await loadApprovalCardOwner(card.cardId) {
                    await persistence?.value
                    return !unsavedConversationIDs.contains(existing)
                }
            } catch { return false }
            target = target ?? fallback
        }
        guard let targetID = target else { return false }
        guard appendOrUpdateCrossDeviceCard(card, conversationIdHex: targetID.uuidString) else { return false }
        await persistence?.value
        let saved = !unsavedConversationIDs.contains(targetID)
        if saved, card.kind == .approval {
            if card.status == .pending {
                CrossDeviceInboxCardHistory.recordApprovalCardOwner(
                    card.cardId,
                    conversationId: targetID.uuidString.lowercased(),
                    expiresAt: card.payload.expiresAt,
                    defaults: settings.defaults
                )
            } else {
                CrossDeviceInboxCardHistory.removeApprovalCardOwner(card.cardId, defaults: settings.defaults)
            }
        }
        return saved
    }

    /// F-lite: Persists or updates a `crossDeviceCard(kind="screen")` carrying video payload (`videoRef`, `durationMs`, `posterRef`).
    @discardableResult
    func appendOrUpdateScreenVideoCard(
        _ card: CrossDeviceCard,
        video: DesktopScreenCardVideoPayload,
        conversationIdHex: String? = nil
    ) -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        let targetID: UUID? = {
            if let hex = conversationIdHex?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hex.isEmpty, let parsed = UUID(uuidString: hex) {
                return parsed
            }
            return selectedID
        }()
        guard let targetID,
              let index = conversations.firstIndex(where: { $0.id == targetID }) else {
            return false
        }
        if let existingIndex = conversations[index].messages.lastIndex(where: { $0.crossDeviceCard?.cardId == card.cardId }) {
            var updated = conversations[index].messages[existingIndex]
            updated.applyCrossDeviceScreenVideoCard(card, video: video)
            conversations[index].messages[existingIndex] = updated
        } else {
            let inserted = DesktopMessage.crossDeviceScreenVideoMessage(card: card, video: video)
            announceInsertion(inserted, in: conversations[index].id)
            conversations[index].messages.append(inserted)
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        return true
    }

    func persistScreenVideoCard(
        _ card: CrossDeviceCard,
        video: DesktopScreenCardVideoPayload,
        conversationIdHex: String?
    ) async -> Bool {
        let targetID = conversationIdHex == nil ? selectedID : conversationIdHex.flatMap(UUID.init(uuidString:))
        guard let targetID else { return false }
        if !conversations.contains(where: { $0.id == targetID }) {
            guard let loaded = try? await storage.load(targetID) else { return false }
            if !conversations.contains(where: { $0.id == targetID }) { insertLoadedConversation(loaded) }
        }
        guard appendOrUpdateScreenVideoCard(card, video: video, conversationIdHex: targetID.uuidString) else { return false }
        await persistence?.value
        return !unsavedConversationIDs.contains(targetID)
    }

    /// §4: Persists or updates a `crossDeviceCard(kind="orchestration")` in-place by `cardId`.
    @discardableResult
    func appendOrUpdateOrchestrationCard(_ card: DesktopOrchestrationCard, conversationIdHex: String? = nil) -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        let targetID: UUID? = {
            if let hex = conversationIdHex?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hex.isEmpty, let parsed = UUID(uuidString: hex) {
                return parsed
            }
            return selectedID
        }()
        guard let targetID,
              let index = conversations.firstIndex(where: { $0.id == targetID }) else {
            return false
        }
        if let existingIndex = conversations[index].messages.lastIndex(where: { $0.orchestrationCard?.cardId == card.cardId }) {
            var updated = conversations[index].messages[existingIndex]
            updated.applyOrchestrationCard(card)
            conversations[index].messages[existingIndex] = updated
        } else {
            let inserted = DesktopMessage.orchestrationCardMessage(card: card)
            announceInsertion(inserted, in: conversations[index].id)
            conversations[index].messages.append(inserted)
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        return true
    }

    func persistOrchestrationCard(_ card: DesktopOrchestrationCard, conversationIdHex: String?) async -> Bool {
        let targetID = conversationIdHex == nil ? selectedID : conversationIdHex.flatMap(UUID.init(uuidString:))
        guard let targetID else { return false }
        if !conversations.contains(where: { $0.id == targetID }) {
            guard let loaded = try? await storage.load(targetID) else { return false }
            if !conversations.contains(where: { $0.id == targetID }) { insertLoadedConversation(loaded) }
        }
        guard appendOrUpdateOrchestrationCard(card, conversationIdHex: targetID.uuidString) else { return false }
        await persistence?.value
        return !unsavedConversationIDs.contains(targetID)
    }

    func handoffSourcePointer(for conversationID: UUID?) -> DesktopHandoffSourcePointer? {
        guard let conversationID else { return nil }
        return DesktopHandoffSourcePointer.pointer(for: conversationID, defaults: cloudSelf?.defaults ?? .standard)
    }

    // MARK: - Plan A Phase 1: Structured Continuity Packet, Auto Passive Checkpoint & Context Injection

    func continuityContext(for conversationID: UUID?) -> DesktopContinuityContextRecord? {
        guard let conversationID else { return nil }
        return DesktopContinuityContextRecord.record(for: conversationID, defaults: cloudSelf?.defaults ?? .standard)
    }

    func activeContinuityContext(for conversationID: UUID) -> DesktopContinuityContextRecord? {
        continuityContext(for: conversationID)
    }

    static func autoGreetLockKey(conversationID: UUID, continuityId: String) -> String {
        "\(conversationID.uuidString.lowercased()):\(continuityId)"
    }

    static func handoffAutoGreetPrompt(sourceDeviceName: String) -> String {
        let safeName = sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = safeName.isEmpty ? "另一台设备" : safeName
        return "[internal:handoff_open] 用户刚把这段对话从 \(deviceName) 接力到这里。请结合 <cross-device-continuity> 中的背景，用你平时的人设和语气简短自然地接一句话（2–4 句）：说明你已经知道刚才聊到哪里，并给出清晰的下一步建议或待确认项。不要出现「已接收接力」「已载入上下文」等系统提示语。"
    }

    /// Triggers one tool-free, persona-aligned opening reply in the target conversation after accepting a handoff.
    /// Does not persist any synthetic user message; strictly idempotent per `(conversationID, continuityId)`.
    @discardableResult
    func triggerHandoffAutoGreet(
        conversationID: UUID,
        continuityId: String,
        sourceDeviceName: String
    ) -> Bool {
        let defaults = cloudSelf?.defaults ?? .standard
        guard let record = DesktopContinuityContextRecord.record(for: conversationID, defaults: defaults),
              record.continuityId == continuityId,
              !record.autoGreeted else {
            return false
        }
        let lockKey = Self.autoGreetLockKey(conversationID: conversationID, continuityId: continuityId)
        guard !inFlightAutoGreetKeys.contains(lockKey) else { return false }
        guard conversations.contains(where: { $0.id == conversationID }) else { return false }

        if generatingConversationIDs.contains(conversationID) || hasBackgroundWriter(conversationID) {
            pendingAutoGreetByConversation[conversationID] = (continuityId, sourceDeviceName)
            return false
        }
        guard let request = try? requestConfiguration() else {
            return false
        }
        inFlightAutoGreetKeys.insert(lockKey)
        startGeneration(
            conversationID: conversationID,
            configuration: request.0,
            apiKey: request.1,
            taskTitle: "接续自 \(sourceDeviceName)",
            transientUserPrompt: Self.handoffAutoGreetPrompt(sourceDeviceName: sourceDeviceName),
            disableTools: true,
            autoGreetContinuityId: continuityId
        )
        return true
    }

    func deliverPluginWake(_ plugin: DesktopInstalledPlugin, _ wake: DesktopPluginWake) async throws {
        let name = plugin.manifest.name
        if let spec = wake.subagent {
            guard plugins.isCoreEnabled(.collaborations) else { throw DesktopRuntimeError.message("多模型协作已停用。") }
            let scope = try plugins.subagentScope(plugin: plugin, spec: spec)
            try await collaborations.runPluginSubagent(spec, wake: wake, scope: scope)
        } else if wake.mode == "agent" {
            await waitUntilLoaded()
            guard let main = resolvedMainConversationID else { throw DesktopRuntimeError.message("没有可用的主对话") }
            await loadConversation(main)?.value
            guard !isManagingBackup, !hasBackgroundWriter(main), !mutatingBranchConversationIDs.contains(main),
                  canStartNewTaskImmediately(in: main) else { throw DesktopRuntimeError.message("主对话正忙") }
            let request = try requestConfiguration(conversationID: main, submission: [])
            guard startGeneration(conversationID: main, configuration: request.0, apiKey: request.1,
                                  taskTitle: name, transientUserPrompt: wake.prompt, disableTools: true, isPluginWake: true)
            else { throw DesktopRuntimeError.message("主对话未能启动") }
        } else {
            let text = wake.summary.isEmpty ? name : wake.summary
            try agentNotes.add(title: name, body: text, authorName: name, isMainPersona: false, sourceKind: .heartbeat)
            if wake.mode == "notify", !(await notifications.notifyPlugin(name: name, summary: text)) {
                plugins.observability.recordEvent(kind: .plugin, target: plugin.id, outcome: "notification_unavailable")
            }
        }
    }

    func dispatchPendingHandoffAutoGreetIfIdle(for conversationID: UUID) {
        guard !generatingConversationIDs.contains(conversationID), !hasBackgroundWriter(conversationID),
              let pending = pendingAutoGreetByConversation.removeValue(forKey: conversationID) else { return }
        triggerHandoffAutoGreet(
            conversationID: conversationID,
            continuityId: pending.continuityId,
            sourceDeviceName: pending.sourceDeviceName
        )
    }

    func activeTaskStatusForContinuity(conversationID: UUID) -> (status: String, label: String?) {
        if let approvalTask = agentTasks.records.first(where: { $0.conversationID == conversationID && $0.approval != nil }) {
            let label = approvalTask.approval?.name ?? approvalTask.title
            return ("waiting_approval", HandoffStore.sanitizeSingleLine(label, maxChars: 120))
        }
        if let running = activeTasks(in: conversationID).last {
            return ("running", HandoffStore.sanitizeSingleLine(running.title, maxChars: 120))
        }
        if generatingConversationIDs.contains(conversationID) {
            return ("running", nil)
        }
        return ("idle", nil)
    }

    func buildContinuityPacket(
        for conversation: DesktopConversation,
        mode: String = "explicit_handoff",
        pendingTask: String? = nil,
        uploadedArtifacts: [HandoffArtifactRef] = []
    ) -> HandoffContinuityPacket {
        let dialogueMessages = insights.currentTopic(conversation.messages, owner: conversation.id).ordinaryChat
        let recentSummaryLines = dialogueMessages.suffix(4).compactMap { msg -> String? in
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let prefix = msg.role == .user ? "用户" : "助手"
            return "\(prefix)：\(String(trimmed.prefix(140)))"
        }
        let whatJustHappened: String = {
            if let pending = pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
                let tail = recentSummaryLines.suffix(2).joined(separator: "；")
                return tail.isEmpty ? pending : "\(tail)；待继续：\(pending)"
            }
            if !recentSummaryLines.isEmpty {
                return recentSummaryLines.joined(separator: "\n")
            }
            return conversation.title
        }()

        // Recent tool execution summaries (up to 6)
        var toolSummaries: [HandoffToolSummary] = []
        for msg in dialogueMessages.suffix(12) {
            for tool in msg.tools {
                let status: String = switch tool.status {
                case .running: "running"
                case .pending: "pending"
                case .complete: "completed"
                case .denied: "denied"
                }
                let rawSummary = tool.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? tool.input
                    : tool.output
                toolSummaries.append(HandoffToolSummary(
                    toolName: tool.name,
                    status: status,
                    summary: HandoffStore.sanitizeSingleLine(rawSummary, maxChars: 200),
                    timestampMs: 0
                ))
            }
        }
        if toolSummaries.count > HandoffStore.maxToolSummaries {
            toolSummaries = Array(toolSummaries.suffix(HandoffStore.maxToolSummaries))
        }

        // Artifact references: uploaded relay attachments + artifact shelf pins + cross-device file cards (up to 6)
        var artifactRefs: [HandoffArtifactRef] = uploadedArtifacts
        var seenArtifactIds = Set(artifactRefs.map(\.id))
        for pin in artifactShelf.pins(for: conversation.id).prefix(HandoffStore.maxArtifactRefs) {
            let pinId = "pin:\(pin.id.uuidString.lowercased())"
            guard seenArtifactIds.insert(pinId).inserted else { continue }
            artifactRefs.append(HandoffArtifactRef(
                id: pinId,
                kind: pin.kind == .code ? "code" : "snippet",
                title: pin.codeLanguage.map { "\($0) 片段" } ?? "固定产物",
                relayId: nil,
                mimeType: pin.kind == .code ? "text/plain" : "text/markdown",
                previewText: String(pin.text.prefix(180))
            ))
        }
        for msg in insights.currentTopic(conversation.messages, owner: conversation.id).suffix(10) {
            guard let card = msg.crossDeviceCard, card.kind == .file || card.kind == .screen else { continue }
            let cid = card.cardId
            guard seenArtifactIds.insert(cid).inserted else { continue }
            artifactRefs.append(HandoffArtifactRef(
                id: cid,
                kind: card.kind == .screen ? "image" : "file",
                title: card.payload.name ?? card.title,
                relayId: card.payload.relayId,
                mimeType: card.payload.mimeType,
                previewText: card.payload.summary
            ))
        }
        if artifactRefs.count > HandoffStore.maxArtifactRefs {
            artifactRefs = Array(artifactRefs.prefix(HandoffStore.maxArtifactRefs))
        }

        // Hit working memories (up to 6)
        let recallQuery = [
            conversation.title,
            dialogueMessages.last(where: { $0.role == .user })?.text ?? "",
            pendingTask ?? "",
        ].joined(separator: " ")
        let workingMemories: [String] = knowledge
            .recall(query: recallQuery, limit: HandoffStore.maxWorkingMemories, agentId: memoryAgentId(conversation.id))
            .map { rec in
                let heading = (rec.topicTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let body = rec.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if heading.isEmpty { return String(body.prefix(180)) }
                if body.isEmpty { return heading }
                return "\(heading)：\(String(body.prefix(140)))"
            }

        // Open loops: pending task + top open personal todos (up to 5)
        var openLoops: [String] = []
        if let pending = pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
            openLoops.append(pending)
        }
        for todo in personalTodos.list() where !todo.completed {
            let trimmed = todo.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !openLoops.contains(trimmed) else { continue }
            openLoops.append(trimmed)
            if openLoops.count >= HandoffStore.maxOpenLoops { break }
        }

        let taskState = activeTaskStatusForContinuity(conversationID: conversation.id)
        let rawPacket = HandoffContinuityPacket(
            mode: mode,
            topicTitle: conversation.title,
            whatJustHappened: whatJustHappened,
            toolSummaries: toolSummaries,
            artifactRefs: artifactRefs,
            workingMemories: workingMemories,
            openLoops: openLoops,
            memoryRev: cloudSelf?.currentMemoryRevForContinuity,
            soulRev: cloudSelf?.currentSoulRevForContinuity,
            activeTaskStatus: taskState.status,
            activeTaskLabel: taskState.label
        )
        return HandoffStore.sanitizeContinuity(rawPacket, defaultMode: mode)
    }

    func buildPassiveCheckpointRequest(for conversation: DesktopConversation) -> DeviceSessionCheckpointPutRequest? {
        let dialogueMessages = insights.currentTopic(conversation.messages, owner: conversation.id).ordinaryChat
        let recentMessages: [HandoffRecentMessage] = dialogueMessages.suffix(DeviceCheckpointStore.maxRecentMessages).compactMap { msg in
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return HandoffRecentMessage(
                role: msg.role == .user ? "user" : "assistant",
                text: HandoffStore.sanitizeText(trimmed, maxChars: HandoffStore.maxMessageTextChars)
            )
        }
        guard !recentMessages.isEmpty else { return nil }
        let continuity = buildContinuityPacket(for: conversation, mode: "passive_checkpoint")
        let summary = continuity.whatJustHappened.isEmpty ? (recentMessages.last?.text ?? conversation.title) : continuity.whatJustHappened
        return DeviceSessionCheckpointPutRequest(
            conversationId: conversation.id.uuidString.lowercased(),
            title: conversation.title,
            summary: String(summary.prefix(HandoffStore.maxSummaryChars)),
            recentMessages: recentMessages,
            continuity: continuity
        )
    }

    func schedulePassiveCheckpoint(for conversationID: UUID, debounceSeconds: TimeInterval = 2.0) {
        guard let store = cloudSelf, store.activeCloudClient != nil,
              let conversation = conversations.first(where: { $0.id == conversationID }),
              let request = buildPassiveCheckpointRequest(for: conversation) else { return }
        store.schedulePassiveSessionCheckpoint(request, debounceSeconds: debounceSeconds)
    }

    private func approvalCardOwner(_ cardId: String) -> UUID? {
        conversations.first { conversation in
            conversation.messages.contains { $0.crossDeviceCard?.cardId == cardId }
        }?.id
    }

    private func loadApprovalCardOwner(_ cardId: String) async throws -> UUID? {
        if let loadedOwner = approvalCardOwner(cardId) { return loadedOwner }
        guard let persistedHex = CrossDeviceInboxCardHistory.approvalCardOwner(cardId, defaults: settings.defaults),
              let persistedID = UUID(uuidString: persistedHex) else {
            return nil
        }
        if !conversations.contains(where: { $0.id == persistedID }) {
            guard let loaded = try await storage.load(persistedID) else {
                CrossDeviceInboxCardHistory.removeApprovalCardOwner(cardId, defaults: settings.defaults)
                return nil
            }
            if !conversations.contains(where: { $0.id == persistedID }) {
                insertLoadedConversation(loaded)
            }
        }
        if let actual = approvalCardOwner(cardId) { return actual }
        CrossDeviceInboxCardHistory.removeApprovalCardOwner(cardId, defaults: settings.defaults)
        return nil
    }

    func persistCrossDeviceCardStatus(cardId: String, status: CrossDeviceCard.Status, conversationID: UUID? = nil) async {
        await waitUntilLoaded()
        guard !isStorageReadOnlyLegacyFallback else { return }
        let isApproval = cardId.hasPrefix("approval:")
        let owner: UUID?
        if let conversationID {
            owner = conversationID
        } else if isApproval {
            owner = try? await loadApprovalCardOwner(cardId)
        } else {
            owner = selectedID
        }
        guard let owner else { return }
        if !conversations.contains(where: { $0.id == owner }) {
            guard let loaded = try? await storage.load(owner) else { return }
            if !conversations.contains(where: { $0.id == owner }) { insertLoadedConversation(loaded) }
        }
        updateCrossDeviceCardStatus(cardId: cardId, status: status, conversationID: owner)
        await persistence?.value
        if isApproval, status != .pending, !unsavedConversationIDs.contains(owner) {
            CrossDeviceInboxCardHistory.removeApprovalCardOwner(cardId, defaults: settings.defaults)
        }
    }

    func updateCrossDeviceCardStatus(cardId: String, status: CrossDeviceCard.Status, conversationID: UUID? = nil) {
        guard !isStorageReadOnlyLegacyFallback else { return }
        let owner = conversationID ?? (cardId.hasPrefix("approval:") ? approvalCardOwner(cardId) : selectedID)
        guard let selectedID = owner,
              let index = conversations.firstIndex(where: { $0.id == selectedID }),
              let msgIndex = conversations[index].messages.lastIndex(where: { $0.crossDeviceCard?.cardId == cardId }),
              var card = conversations[index].messages[msgIndex].crossDeviceCard else {
            return
        }
        guard card.status != status else { return }
        card.status = status
        conversations[index].messages[msgIndex].applyCrossDeviceCard(card)
        conversations[index].updatedAt = Date()
        persist(conversations[index])
    }

    private func resolveHandoffTargetConversationID(switchToChatSurface: Bool) async -> UUID? {
        await waitUntilLoaded()
        if resolvedMainConversationID == nil { createConversation() }
        guard let id = resolvedMainConversationID else { return nil }
        await loadConversation(id)?.value
        guard resolvedMainConversationID == id, conversations.contains(where: { $0.id == id }) else { return nil }
        if switchToChatSurface {
            select(id)
            cloudDialoguePresented = false
        }
        return id
    }

    /// §1: Unified single entry — continues an incoming explicit handoff inside the current conversation.
    /// Never creates a new conversation or bulk-copies source messages; writes a compact one-line source marker,
    /// persists `DesktopContinuityContextRecord` + `DesktopHandoffSourcePointer`, deletes cloud handoff on success,
    /// and triggers one tool-free persona auto-greet.
    @discardableResult
    func continueFromHandoffInCurrentConversation(
        _ handoff: DesktopUnifiedHandoffItem,
        autoGreet: Bool = true,
        switchToChatSurface: Bool = false
    ) async -> UUID? {
        guard !isStorageReadOnlyLegacyFallback else { return nil }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard handoff.permitsIntake, !handoff.isReturnResult, handoff.expiresAtMs > nowMs else { return nil }
        guard inFlightHandoffAcceptIds.insert(handoff.id).inserted else { return nil }
        defer { inFlightHandoffAcceptIds.remove(handoff.id) }

        let defaults = cloudSelf?.defaults ?? .standard
        let deviceID = cloudSelf?.connection?.deviceId
        let continuityId = DesktopContinuityContextRecord.handoffContinuityID(handoff.id)
        let markerCardId = "handoff:continued:\(handoff.id)"
        if let owner = conversations.first(where: { conversation in
            conversation.messages.contains { $0.crossDeviceCard?.cardId == markerCardId }
        }), CrossDeviceInboxCardHistory.hasAcceptedHandoff(handoff.id, defaults: defaults, deviceId: deviceID)
            || DesktopContinuityContextRecord.record(for: owner.id, defaults: defaults)?.continuityId == continuityId {
            _ = await cloudSelf?.dismissUnifiedIncomingHandoff(id: handoff.id)
            return owner.id
        }

        guard let targetID = await resolveHandoffTargetConversationID(switchToChatSurface: switchToChatSurface) else {
            return nil
        }

        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTopic = (handoff.continuity?.topicTitle ?? handoff.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cardTitle = rawTopic.isEmpty ? "来自 \(sourceName)" : rawTopic

        // §1.1 step 2: Download attachments to local media storage; single attachment failure never blocks text handoff.
        var localAttachments: [DesktopContinuityLocalAttachment] = []
        var cardAttachments: [CrossDeviceCardAttachment] = []
        var failedAttachmentCount = 0
        for msg in handoff.resolvedMessages.suffix(CrossDeviceHandoffBuilder.maxMessageCount) {
            for reference in msg.attachments ?? [] {
                var savedPath: String? = nil
                var sizeBytes: Int64? = nil
                if let client = cloudSelf?.activeCloudClient,
                   let item = try? await client.getRelayItem(id: reference.relayId) {
                    let data = item.dataBase64.flatMap { Data(base64Encoded: $0) } ?? item.text.map { Data($0.utf8) }
                    if let data, !data.isEmpty {
                        sizeBytes = Int64(data.count)
                        let path = DesktopCloudSelfStore.persistCrossDeviceMedia(
                            data: data,
                            mimeType: item.mimeType,
                            preferredName: reference.name
                        )
                        if !path.isEmpty {
                            savedPath = path
                            localAttachments.append(DesktopContinuityLocalAttachment(
                                name: reference.name,
                                mimeType: item.mimeType,
                                localPath: path
                            ))
                        }
                    }
                }
                if savedPath == nil {
                    failedAttachmentCount += 1
                }
                cardAttachments.append(CrossDeviceCardAttachment(
                    name: reference.name,
                    mimeType: reference.mimeType,
                    sizeBytes: sizeBytes,
                    relayId: reference.relayId,
                    localPath: savedPath
                ))
            }
        }
        guard handoff.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return nil }
        guard let currentIndex = conversations.firstIndex(where: { $0.id == targetID }) else { return nil }

        var summaryText = (handoff.continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? handoff.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if failedAttachmentCount > 0 {
            let note = "（有 \(failedAttachmentCount) 个附件未能下载，文本接力已保留）"
            summaryText = summaryText.isEmpty ? note : "\(summaryText)\n\(note)"
        }

        let markerCard = CrossDeviceCard(
            kind: .handoff,
            cardId: markerCardId,
            sourceDeviceId: handoff.sourceDeviceId,
            sourceDeviceName: sourceName,
            title: cardTitle,
            status: .done,
            createdAt: handoff.createdAtMs,
            payload: CrossDeviceCardPayload(
                summary: summaryText.isEmpty ? nil : summaryText,
                attachments: cardAttachments.isEmpty ? nil : cardAttachments,
                handoffId: handoff.id,
                direction: "in",
                messageCount: handoff.resolvedMessages.count,
                pendingTask: handoff.pendingTask
            )
        )
        let markerMessageID: UUID
        if let existingMarkerIndex = conversations[currentIndex].messages.lastIndex(where: { $0.crossDeviceCard?.cardId == markerCardId }) {
            var updated = conversations[currentIndex].messages[existingMarkerIndex]
            updated.applyCrossDeviceCard(markerCard)
            conversations[currentIndex].messages[existingMarkerIndex] = updated
            markerMessageID = updated.id
        } else {
            let markerMessage = DesktopMessage.crossDeviceCardMessage(card: markerCard)
            announceInsertion(markerMessage, in: conversations[currentIndex].id)
            conversations[currentIndex].messages.append(markerMessage)
            markerMessageID = markerMessage.id
        }
        conversations[currentIndex].updatedAt = Date()
        persist(conversations[currentIndex])
        await persistence?.value
        guard !unsavedConversationIDs.contains(targetID) else { return nil }

        // Bind origin pointer for one-click `return_result` back to the originating device & conversation.
        let acceptedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if !handoff.sourceDeviceId.isEmpty {
            let sourceConvId = handoff.sourceConversationId ?? handoff.conversationId ?? ""
            DesktopHandoffSourcePointer.save(
                DesktopHandoffSourcePointer(
                    sourceDeviceId: handoff.sourceDeviceId,
                    sourceDeviceName: sourceName,
                    sourceConversationId: sourceConvId,
                    handoffId: handoff.id,
                    acceptedAtMs: acceptedAtMs,
                    importedThroughMessageId: markerMessageID
                ),
                for: targetID,
                defaults: defaults
            )
        }

        // Persist active continuity record (replaces any prior handoff in this conversation).
        let continuityRecord = DesktopContinuityContextRecord(
            continuityId: continuityId,
            sourceDeviceId: handoff.sourceDeviceId,
            sourceDeviceName: sourceName,
            sourcePlatform: handoff.sourcePlatform,
            mode: handoff.continuity?.mode ?? "explicit_handoff",
            title: rawTopic.isEmpty ? handoff.title : rawTopic,
            summary: summaryText,
            pendingTask: handoff.pendingTask,
            continuity: handoff.continuity,
            recentMessages: handoff.resolvedMessages.suffix(10).map { HandoffRecentMessage(role: $0.role, text: $0.text) },
            localAttachments: localAttachments,
            acceptedAtMs: acceptedAtMs,
            autoGreeted: false
        )
        DesktopContinuityContextRecord.save(continuityRecord, for: targetID, defaults: defaults)

        CrossDeviceInboxCardHistory.recordAcceptedHandoff(
            handoff.id, expiresAtMs: handoff.expiresAtMs, defaults: defaults, deviceId: deviceID
        )
        updateCrossDeviceCardStatus(cardId: "handoff:in:\(handoff.id)", status: .done, conversationID: targetID)

        if autoGreet {
            triggerHandoffAutoGreet(
                conversationID: targetID,
                continuityId: continuityId,
                sourceDeviceName: sourceName
            )
        }
        if cloudSelf?.connection?.deviceId == deviceID {
            _ = await cloudSelf?.dismissUnifiedIncomingHandoff(id: handoff.id)
        }
        return targetID
    }

    /// §1: Resumes a peer device's passive active-session checkpoint inside the current conversation.
    @discardableResult
    func continueFromCheckpointInCurrentConversation(
        _ checkpoint: DeviceSessionCheckpoint,
        autoGreet: Bool = true,
        switchToChatSurface: Bool = true
    ) async -> UUID? {
        guard !isStorageReadOnlyLegacyFallback else { return nil }
        guard checkpoint.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return nil }
        guard let store = cloudSelf,
              !store.dismissedCheckpointKeys.contains(DesktopCloudSelfStore.checkpointDismissKey(for: checkpoint)) else { return nil }
        let key = DesktopCloudSelfStore.checkpointDismissKey(for: checkpoint)
        guard store.acceptingCheckpointKeys.insert(key).inserted else { return nil }
        defer { store.acceptingCheckpointKeys.remove(key) }

        guard let targetID = await resolveHandoffTargetConversationID(switchToChatSurface: switchToChatSurface),
              let currentIndex = conversations.firstIndex(where: { $0.id == targetID }) else {
            return nil
        }

        let checkpointConvId = checkpoint.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let continuityId = DesktopContinuityContextRecord.checkpointContinuityID(
            deviceId: checkpoint.deviceId,
            conversationId: checkpointConvId,
            updatedAtMs: checkpoint.updatedAtMs
        )
        if DesktopContinuityContextRecord.record(for: targetID, defaults: store.defaults)?.continuityId == continuityId {
            store.dismissPeerSessionCheckpoint(checkpoint)
            return targetID
        }

        let sourceName = checkpoint.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : checkpoint.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTopic = (checkpoint.continuity?.topicTitle ?? checkpoint.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cardTitle = rawTopic.isEmpty ? "来自 \(sourceName)" : rawTopic
        let summaryText = (checkpoint.continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? checkpoint.summary.trimmingCharacters(in: .whitespacesAndNewlines)

        let markerCardId = "checkpoint:continued:\(checkpoint.deviceId):\(checkpoint.updatedAtMs)"
        let markerCard = CrossDeviceCard(
            kind: .handoff,
            cardId: markerCardId,
            sourceDeviceId: checkpoint.deviceId,
            sourceDeviceName: sourceName,
            title: cardTitle,
            status: .done,
            createdAt: checkpoint.updatedAtMs,
            payload: CrossDeviceCardPayload(
                summary: summaryText.isEmpty ? nil : summaryText,
                handoffId: continuityId,
                direction: "in",
                messageCount: checkpoint.recentMessages.count,
                pendingTask: checkpoint.continuity?.openLoops.first
            )
        )
        let markerMessageID: UUID
        if let existingIdx = conversations[currentIndex].messages.lastIndex(where: { $0.crossDeviceCard?.cardId == markerCardId }) {
            var updated = conversations[currentIndex].messages[existingIdx]
            updated.applyCrossDeviceCard(markerCard)
            conversations[currentIndex].messages[existingIdx] = updated
            markerMessageID = updated.id
        } else {
            let markerMessage = DesktopMessage.crossDeviceCardMessage(card: markerCard)
            announceInsertion(markerMessage, in: conversations[currentIndex].id)
            conversations[currentIndex].messages.append(markerMessage)
            markerMessageID = markerMessage.id
        }
        conversations[currentIndex].updatedAt = Date()
        persist(conversations[currentIndex])
        await persistence?.value
        guard !unsavedConversationIDs.contains(targetID) else { return nil }

        let acceptedAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if !checkpoint.deviceId.isEmpty && !checkpointConvId.isEmpty {
            DesktopHandoffSourcePointer.save(
                DesktopHandoffSourcePointer(
                    sourceDeviceId: checkpoint.deviceId,
                    sourceDeviceName: sourceName,
                    sourceConversationId: checkpointConvId,
                    handoffId: continuityId,
                    acceptedAtMs: acceptedAtMs,
                    importedThroughMessageId: markerMessageID
                ),
                for: targetID,
                defaults: store.defaults
            )
        }

        let continuityRecord = DesktopContinuityContextRecord(
            continuityId: continuityId,
            sourceDeviceId: checkpoint.deviceId,
            sourceDeviceName: sourceName,
            sourcePlatform: checkpoint.platform,
            mode: checkpoint.continuity?.mode ?? "passive_checkpoint",
            title: rawTopic.isEmpty ? checkpoint.title : rawTopic,
            summary: summaryText,
            pendingTask: checkpoint.continuity?.openLoops.first,
            continuity: checkpoint.continuity,
            recentMessages: checkpoint.recentMessages,
            localAttachments: [],
            acceptedAtMs: acceptedAtMs,
            autoGreeted: false
        )
        DesktopContinuityContextRecord.save(continuityRecord, for: targetID, defaults: store.defaults)
        store.dismissPeerSessionCheckpoint(checkpoint)

        if autoGreet {
            triggerHandoffAutoGreet(
                conversationID: targetID,
                continuityId: continuityId,
                sourceDeviceName: sourceName
            )
        }
        return targetID
    }

    /// §5.2: Persists a remote human-readable result directly as an attributed normal assistant message
    /// (e.g. `Amber · Mac` / `Amber · 云端`) in the originating conversation without wrapping in a result card.
    @discardableResult
    func persistRemoteAssistantReply(
        resultID delivery: DesktopRemoteDelivery,
        sourceLabel: String,
        text: String,
        images: [DesktopMessageImage] = [],
        conversationIdHex: String?
    ) async -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        if case let .committed(row, key, voiceKey, succeeded) = delivery {
            guard let target = conversationIdHex.flatMap(UUID.init(uuidString:)) else { return false }
            if !conversations.contains(where: { $0.id == target }) {
                do {
                    if let loaded = try await storage.load(target), !conversations.contains(where: { $0.id == target }) {
                        insertLoadedConversation(loaded)
                    }
                } catch { return false }
            }
            return await projectDelivery(row, key: key, voiceKey: voiceKey, succeeded: succeeded,
                                         sourceLabel: sourceLabel, text: text, images: images, target: target)
        }
        let targetID = conversationIdHex == nil ? selectedID : conversationIdHex.flatMap(UUID.init(uuidString:))
        guard let targetID else { return false }
        if !conversations.contains(where: { $0.id == targetID }) {
            guard let loaded = try? await storage.load(targetID) else { return false }
            if !conversations.contains(where: { $0.id == targetID }) { insertLoadedConversation(loaded) }
        }
        let resultID = delivery.messageID
        let receiptID = delivery.receiptID
        func matches(_ message: DesktopMessage) -> Bool {
            guard let key = message.remoteResultID else { return false }
            return key == resultID || key == receiptID
        }
        // After relaunch the original, partially delivered reply can be older than the hot window.
        if hasOlderMessages(for: targetID), receiptID != nil || cloudSelf?.isRetryingDelegation(resultID: resultID) == true,
           conversations.first(where: { $0.id == targetID })?.messages.contains(where: matches) == false {
            guard let older = try? await unloadedHistoryPrefix(for: targetID) else { return false }
            if let prior = older.first(where: matches),
               !(await ensureMessageLoaded(prior.id, in: targetID)) { return false }
        }
        guard let index = conversations.firstIndex(where: { $0.id == targetID }) else { return false }
        if let position = conversations[index].messages.firstIndex(where: matches) {
            var existing = conversations[index].messages[position]
            if receiptID != nil { cloudSelf?.deliveryCounts.duplicate_suppressed += 1 }
            if case .delegation = delivery, existing.text != text || existing.images != images {
                let updated = DesktopMessage.remoteAssistantReply(id: existing.id, resultID: resultID,
                    sourceLabel: sourceLabel, text: text, images: images)
                existing.text = updated.text
                existing.images = updated.images
                existing.parts = updated.parts
                existing.canonicalJSON = updated.canonicalJSON
                existing.estimatedTokens = nil
                conversations[index].messages[position] = existing
                persist(conversations[index])
            }
            await persistence?.value
            guard let current = conversations.first(where: { $0.id == targetID }) else { return false }
            if unsavedConversationIDs.contains(targetID) {
                persist(current)
                await persistence?.value
            }
            return !unsavedConversationIDs.contains(targetID)
        }
        let message = DesktopMessage.remoteAssistantReply(
            resultID: resultID,
            sourceLabel: sourceLabel,
            text: text,
            images: images
        )
        announceInsertion(message, in: targetID)
        conversations[index].messages.append(message)
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        await persistence?.value
        guard !unsavedConversationIDs.contains(targetID) else { return false }
        if let receiptID {
            cloudSelf?.deliveryCounts.final_visible_insert += 1
            // Only a new durable raw message can enter the active call. A replay never queues a spoken turn.
            let succeeded: Bool
            switch delivery {
            case .rawCall(_, let success), .rawReturn(_, let success): succeeded = success
            default: succeeded = true
            }
            _ = voiceCall.receiveDeviceReply(.init(key: receiptID, conversationId: targetID.uuidString,
                                                   source: sourceLabel, succeeded: succeeded, body: text))
        }
        return true
    }

    /// Returns `true` when `conversationID` currently has an active local/background generation.
    func isConversationBusyForReturnResult(_ conversationID: UUID) -> Bool {
        isConversationGenerating(conversationID) || hasBackgroundWriter(conversationID)
    }

    func isConversationBusyForReturnResult(conversationIdHex: String) -> Bool {
        let trimmed = conversationIdHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else { return false }
        return isConversationBusyForReturnResult(uuid)
    }

    func scheduleReturnResultFlushIfIdle(for conversationID: UUID) {
        guard !isConversationBusyForReturnResult(conversationID) else { return }
        flushPendingDelegatedMiniRunResultsIfIdle(for: conversationID)
        let hex = conversationID.uuidString.lowercased()
        guard let cloudSelf, cloudSelf.hasPendingReturnResultHandoffs(for: hex) else { return }
        Task { @MainActor [weak self, weak cloudSelf] in
            guard let self, let cloudSelf else { return }
            guard !self.isConversationBusyForReturnResult(conversationID) else { return }
            await cloudSelf.flushPendingReturnResultHandoffs(for: hex)
        }
    }

    /// §5.2 & §5.3: Handles an incoming `kind == "return_result"` handoff by downloading referenced attachments
    /// and writing the result directly into the original `targetConversationId` as an attributed normal assistant message.
    /// Never triggers LLM generation, auto-greet, or tool execution (§4.1 rule 3).
    @discardableResult
    func applyReturnResultHandoff(_ handoff: DesktopUnifiedHandoffItem) async -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        guard handoff.isReturnResult, let cloudSelf, let localDeviceId = cloudSelf.connection?.deviceId,
              handoff.targetDeviceId == localDeviceId,
              let targetHex = handoff.targetConversationId, let targetUUID = UUID(uuidString: targetHex) else { return false }
        guard cloudSelf.permitsDelivery(handoff), cloudSelf.matchesReturnExpectation(handoff) else { return false }
        var handoff = handoff
        var delivery = DesktopRemoteDelivery.rawReturn(handoff.roundtripKey, succeeded: handoff.phase != "failed" && handoff.phase != "cancelled")
        if let ledger = cloudSelf.collabStorage {
            let key = handoff.roundtripKey
            let expected = PendingDeviceReply.load(cloudSelf.defaults)[key]
            do {
                var row = try await cloudSelf.resolveDelivery(task: key, type: handoff.roundtripId == nil ? "handoff_id" : "roundtrip_id",
                    source: handoff.sourceDeviceId, conversation: targetHex, event: "handoff_created:\(handoff.id)",
                    negotiated: expected?.negotiatedDelivery, hint: handoff.delivery)
                if row.deliveryMode != "raw" {
                    guard await cloudSelf.settleSpecialDelivery(row) else { return false }
                    cloudSelf.settleReturnExpectation(handoff)
                    return true
                }
                if let payload = row.result {
                    let sealed = try JSONDecoder().decode(DesktopUnifiedHandoffItem.self, from: JSONEncoder().encode(payload))
                    guard sealed.isReturnResult, sealed.roundtripKey == key, sealed.sourceDeviceId == row.executor,
                          sealed.targetDeviceId == localDeviceId, sealed.targetConversationId?.lowercased() == targetHex.lowercased(),
                          cloudSelf.permitsDelivery(sealed) else { return false }
                    handoff = sealed
                    handoff.delivery = row
                }
                guard !handoff.returnBody.isEmpty || handoff.resolvedMessages.contains(where: { $0.attachments?.isEmpty == false })
                    || row.deliveryMode == "silent" else { return false }
                try await ledger.bind(.init(aliasType: "handoff_id", aliasValue: handoff.id, taskId: row.taskId,
                    originDeviceId: localDeviceId, targetConversationId: targetHex, anchorMessageId: row.origin.anchorMessageId))
                row.phase = handoff.phase ?? row.phase ?? "completed"
                row.missingAttachment = nil
                if !row.isLocal {
                    _ = try await ledger.receive(row, device: localDeviceId, source: handoff.sourceDeviceId, conversation: targetHex)
                }
                let suffix = row.resultVersion == 1 ? "" : ":v\(row.resultVersion)"
                let messageKey = delivery.messageID + suffix
                delivery = .committed(row, key: messageKey, receipt: messageKey, succeeded: row.phase != "failed" && row.phase != "cancelled")
            } catch let unsupported as DesktopUnsupportedDelivery {
                cloudSelf.retainUnsupported(unsupported.data)
                return false
            } catch { return false }
        } else if handoff.delivery != nil { return false }
        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Ensure original conversation exists before downloading attachments; if deleted for a roundtrip return, safely discard & ACK (§4.2).
        let conversationExists: Bool
        do {
            if conversations.contains(where: { $0.id == targetUUID }) {
                conversationExists = true
            } else if let loaded = try await storage.load(targetUUID) {
                if !conversations.contains(where: { $0.id == targetUUID }) { insertLoadedConversation(loaded) }
                conversationExists = true
            } else {
                conversationExists = false
            }
        } catch {
            return false
        }
        if !conversationExists {
            guard handoff.roundtripId != nil, cloudSelf.connection?.deviceId == localDeviceId else { return false }
            if case .committed(let row, _, _, _) = delivery, let ledger = cloudSelf.collabStorage {
                let result = try? await ledger.receive(row, device: localDeviceId, source: handoff.sourceDeviceId, conversation: targetHex)
                guard result?.status == "orphaned" || result?.status == "acked" else { return false }
            }
            cloudSelf.settleReturnExpectation(handoff)
            return true
        }

        if let existing = conversations.first(where: { $0.id == targetUUID }),
           let message = existing.messages.first(where: { $0.remoteResultID == delivery.messageID }) {
            guard await persistRemoteAssistantReply(
                resultID: delivery, sourceLabel: sourceName, text: message.text,
                images: message.images, conversationIdHex: targetHex
            ) else { return false }
            cloudSelf.settleReturnExpectation(handoff)
            return true
        }

        var images: [DesktopMessageImage] = []
        var fileLines: [String] = []
        let receipt: DesktopCollabDelivery?
        if case .committed(let row, _, _, _) = delivery { receipt = row } else { receipt = nil }
        for msg in handoff.resolvedMessages {
            for reference in msg.attachments ?? [] {
                var savedPath: String? = nil
                var resolvedMime = reference.mimeType
                if let item = await cloudSelf.downloadDeliveryAttachment(reference.relayId, row: receipt),
                   item.id == reference.relayId, item.sourceDeviceId == handoff.sourceDeviceId,
                   item.targetDeviceId == nil || item.targetDeviceId == localDeviceId {
                    resolvedMime = item.mimeType
                    let data = item.dataBase64.flatMap { Data(base64Encoded: $0) } ?? item.text.map { Data($0.utf8) }
                    if let data, !data.isEmpty {
                        let path = DesktopCloudSelfStore.persistCrossDeviceMedia(
                            data: data,
                            mimeType: item.mimeType,
                            preferredName: reference.name
                        )
                        if !path.isEmpty { savedPath = path }
                    }
                }
                guard let savedPath else {
                    if case .committed = delivery { return false }
                    if handoff.roundtripId != nil {
                        fileLines.append("📎 \(reference.name)")
                        continue
                    }
                    return false
                }
                if resolvedMime.lowercased().hasPrefix("image/") {
                    images.append(DesktopMessageImage(url: savedPath, name: reference.name, title: reference.name))
                } else {
                    fileLines.append(DesktopCloudSelfStore.crossDeviceFileReference(name: reference.name, path: savedPath))
                }
            }
        }

        if case .committed(var row, let key, let voice, let ok) = delivery, !images.isEmpty || !fileLines.isEmpty {
            row.missingAttachment = false
            delivery = .committed(row, key: key, receipt: voice, succeeded: ok)
        }
        var body = handoff.returnBody
        if !fileLines.isEmpty {
            let filesSection = fileLines.joined(separator: "\n")
            body = body.isEmpty ? filesSection : "\(body)\n\n\(filesSection)"
        }
        if body.isEmpty {
            guard !images.isEmpty else { return false }
            body = "来自 \(sourceName) 的截图"
        }

        guard await persistRemoteAssistantReply(
            resultID: delivery,
            sourceLabel: sourceName,
            text: body,
            images: images,
            conversationIdHex: targetHex
        ) else { return false }
        cloudSelf.settleReturnExpectation(handoff)
        return true
    }

    // MARK: - Unified Cross-Device Chat Roundtrip (2026-12-06 Spec §3–§4)

    static func crossDeviceRoundtripSystemPrompt(sourceDeviceName: String) -> String {
        let trimmed = sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = trimmed.isEmpty ? "另一台设备" : trimmed
        return "[internal:cross_device_roundtrip] 本条用户消息由用户从「\(safeName)」跨端发来。请正常思考、按需使用本机工具并给出最终答复；你的最终回复会由系统自动带回「\(safeName)」的原对话，本轮无需也不应手动发回。"
    }

    static func chunkRoundtripReplyText(_ text: String, maxChunkChars: Int = 4_000) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(1, maxChunkChars)
        if trimmed.count <= limit { return [trimmed] }
        var chunks: [String] = []
        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex {
            let next = trimmed.index(cursor, offsetBy: limit, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
            chunks.append(String(trimmed[cursor..<next]))
            cursor = next
        }
        return chunks
    }

    /// Provides concise recent history (up to 6 turns) ONLY when `send_to_device` is called with `includeContext: true`.
    func recentCrossDeviceContextMessages(for conversationIdHex: String?, limit: Int = 6) async -> [CrossDeviceHandoffMessage] {
        let conv: DesktopConversation?
        if let hex = conversationIdHex, let id = UUID(uuidString: hex) {
            if let loaded = conversations.first(where: { $0.id == id }) {
                conv = loaded
            } else {
                conv = try? await storage.load(id)
            }
        } else {
            conv = selectedConversation
        }
        guard let conv else { return [] }
        await insights.waitUntilLoaded(conv.id)
        return insights.currentTopic(conv.messages, owner: conv.id).ordinaryChat
            .suffix(max(1, limit))
            .compactMap { msg in
                let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return CrossDeviceHandoffMessage(
                    role: msg.role == .user ? "user" : "assistant",
                    text: String(IOSCredentialRedactor.redactCredentials(trimmed).prefix(1_000))
                )
            }
    }

    /// §4.2 B-side unified roundtrip ingestion:
    /// 1) Idempotency check by `roundtripKey`;
    /// 2) Best-effort attachment download;
    /// 3) Atomic persistence of incoming `.user` message (`remoteIncomingUserMessage`) + `DesktopPendingRoundtripReply(pending_reply)`;
    /// 4) Persist-Before-Ack (`DELETE /v2/handoff/{id}`);
    /// 5) Dispatch or queue a normal reply turn (keeping local tools, hard-stripping `send_to_device`).
    @discardableResult
    func ingestCrossDeviceRoundtripMessage(
        _ handoff: DesktopUnifiedHandoffItem,
        switchToChatSurface: Bool = false
    ) async -> UUID? {
        guard !isStorageReadOnlyLegacyFallback else { return nil }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard handoff.permitsIntake, handoff.isUnifiedRoundtrip, handoff.expiresAtMs > nowMs else { return nil }
        let sourceDeviceId = handoff.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceConversationId = (handoff.sourceConversationId ?? handoff.conversationId)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sourceDeviceId.isEmpty, !sourceConversationId.isEmpty else { return nil }

        let roundtripId = handoff.roundtripKey
        let lockKey = "roundtrip:\(roundtripId)"
        guard inFlightHandoffAcceptIds.insert(lockKey).inserted else { return nil }
        defer { inFlightHandoffAcceptIds.remove(lockKey) }

        guard let cloudSelf, let client = cloudSelf.activeCloudClient,
              let deviceID = cloudSelf.connection?.deviceId,
              handoff.targetDeviceId == deviceID else { return nil }
        let defaults = cloudSelf.defaults
        let incomingDedupID = "roundtrip:in:\(roundtripId)"

        // Step 1: Idempotency check across persisted roundtrip store & local transcript.
        let existing = DesktopPendingRoundtripReply.record(for: roundtripId, defaults: defaults, nowMs: nowMs)
        if let existing {
            guard existing.pairingDeviceId == deviceID, existing.sourceDeviceId == sourceDeviceId,
                  existing.sourceConversationId == sourceConversationId else { return nil }
        } else if let ledger = cloudSelf.collabStorage {
            do {
                if let binding = try await ledger.alias(type: "roundtrip_id", value: roundtripId) {
                    guard binding.originDeviceId == sourceDeviceId, binding.taskId == roundtripId,
                          binding.anchorMessageId != nil, cloudSelf.activeCloudClient === client else { return nil }
                    _ = await cloudSelf.dismissUnifiedIncomingHandoff(id: handoff.id)
                    return UUID(uuidString: binding.targetConversationId)
                }
            } catch { return nil }
        }
        if let existing, existing.state != .persisting {
            _ = await cloudSelf.dismissUnifiedIncomingHandoff(id: handoff.id)
            switch existing.state {
            case .pendingReply:
                dispatchCrossDeviceRoundtripReply(roundtripId: roundtripId)
            case .pendingReturn:
                Task { @MainActor [weak self] in
                    await self?.deliverPendingRoundtripReturn(roundtripId: roundtripId)
                }
            case .persisting, .replying, .returned, .failed:
                break
            }
            return UUID(uuidString: existing.conversationId)
        }
        let existingOwner = conversations.first(where: { conv in
            conv.messages.contains { $0.remoteResultID == incomingDedupID }
        })

        if existing == nil, let existingOwner, cloudSelf.collabStorage != nil {
            _ = await cloudSelf.dismissUnifiedIncomingHandoff(id: handoff.id)
            return existingOwner.id
        }
        let targetID: UUID
        if let existing {
            guard let owner = UUID(uuidString: existing.conversationId) else { return nil }
            if !conversations.contains(where: { $0.id == owner }) {
                guard let loaded = try? await storage.load(owner) else { return nil }
                if !conversations.contains(where: { $0.id == owner }) { insertLoadedConversation(loaded) }
            }
            targetID = owner
        } else if let existingOwner {
            targetID = existingOwner.id
        } else {
            guard let owner = await resolveHandoffTargetConversationID(switchToChatSurface: switchToChatSurface) else { return nil }
            targetID = owner
        }
        let existingMessage = conversations.first(where: { $0.id == targetID })?
            .messages.first(where: { $0.remoteResultID == incomingDedupID })

        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Step 2: Best-effort attachment download (single attachment failure never blocks text).
        let incomingAttachments: [CrossDeviceHandoffAttachment] = {
            if let lastUser = handoff.resolvedMessages.last(where: { $0.role.lowercased() == "user" }),
               let atts = lastUser.attachments, !atts.isEmpty {
                return atts
            }
            return handoff.resolvedMessages.flatMap { $0.attachments ?? [] }
        }()
        var images: [DesktopMessageImage] = []
        var fileLines: [String] = []
        var localAttachments: [DesktopContinuityLocalAttachment] = []
        for reference in existingMessage == nil ? Array(incomingAttachments.prefix(4)) : [] {
            var resolvedMime = reference.mimeType
            var downloadedData: Data? = nil
            var savedPath: String? = nil
            if let item = try? await client.getRelayItem(id: reference.relayId) {
                resolvedMime = item.mimeType
                let data = item.dataBase64.flatMap { Data(base64Encoded: $0) } ?? item.text.map { Data($0.utf8) }
                if let data, !data.isEmpty {
                    downloadedData = data
                    let path = DesktopCloudSelfStore.persistCrossDeviceMedia(
                        data: data,
                        mimeType: item.mimeType,
                        preferredName: reference.name
                    )
                    if !path.isEmpty {
                        savedPath = path
                        localAttachments.append(DesktopContinuityLocalAttachment(
                            name: reference.name,
                            mimeType: item.mimeType,
                            localPath: path
                        ))
                    }
                }
            }
            if resolvedMime.lowercased().hasPrefix("image/"), let data = downloadedData, data.count <= 8 * 1_024 * 1_024 {
                let dataURL = "data:\(resolvedMime);base64,\(data.base64EncodedString())"
                images.append(DesktopMessageImage(url: dataURL, name: reference.name, title: reference.name))
            } else if let savedPath {
                fileLines.append(DesktopCloudSelfStore.crossDeviceFileReference(name: reference.name, path: savedPath))
            } else {
                fileLines.append("📎 \(reference.name)")
            }
        }

        let postDownloadNowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard handoff.expiresAtMs > postDownloadNowMs,
              cloudSelf.activeCloudClient === client,
              let currentIndex = conversations.firstIndex(where: { $0.id == targetID }) else {
            return nil
        }

        var messageText = handoff.incomingRoundtripMessageText
        if !fileLines.isEmpty {
            let filesBlock = fileLines.joined(separator: "\n")
            messageText = messageText.isEmpty ? filesBlock : "\(messageText)\n\n\(filesBlock)"
        }
        if messageText.isEmpty {
            messageText = images.isEmpty ? "来自 \(sourceName) 的消息" : "（附带图片）"
        }

        // Step 3: Atomic local persistence (no heavy handoff card unless includeContext carried continuity).
        let continuity = handoff.continuity
        var replyContinuity = existing?.continuity
        if replyContinuity == nil && (continuity != nil || handoff.resolvedMessages.count > 1) {
            let continuityId = DesktopContinuityContextRecord.handoffContinuityID(roundtripId)
            let summaryText = (continuity?.whatJustHappened ?? handoff.summary).trimmingCharacters(in: .whitespacesAndNewlines)
            let markerCardId = "roundtrip:ctx:\(roundtripId)"
            if existingMessage == nil,
               !conversations[currentIndex].messages.contains(where: { $0.crossDeviceCard?.cardId == markerCardId }) {
                let rawTopic = (continuity?.topicTitle ?? handoff.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let markerCard = CrossDeviceCard(
                    kind: .handoff,
                    cardId: markerCardId,
                    sourceDeviceId: sourceDeviceId,
                    sourceDeviceName: sourceName,
                    title: rawTopic.isEmpty ? "来自 \(sourceName)" : rawTopic,
                    status: .done,
                    createdAt: handoff.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        summary: summaryText.isEmpty ? nil : summaryText,
                        handoffId: handoff.id,
                        direction: "in",
                        messageCount: handoff.resolvedMessages.count,
                        pendingTask: handoff.pendingTask
                    )
                )
                let inserted = DesktopMessage.crossDeviceCardMessage(card: markerCard)
                announceInsertion(inserted, in: conversations[currentIndex].id)
                conversations[currentIndex].messages.append(inserted)
            }
            let record = DesktopContinuityContextRecord(
                continuityId: continuityId,
                sourceDeviceId: sourceDeviceId,
                sourceDeviceName: sourceName,
                sourcePlatform: handoff.sourcePlatform,
                mode: continuity?.mode ?? "explicit_handoff",
                title: continuity?.topicTitle ?? handoff.title,
                summary: summaryText.isEmpty ? handoff.summary : summaryText,
                pendingTask: handoff.pendingTask,
                continuity: continuity,
                recentMessages: handoff.resolvedMessages.dropLast().suffix(6).map { HandoffRecentMessage(role: $0.role, text: $0.text) },
                localAttachments: localAttachments,
                acceptedAtMs: postDownloadNowMs,
                autoGreeted: true
            )
            DesktopContinuityContextRecord.save(record, for: targetID, defaults: defaults)
            replyContinuity = record
        }

        var incomingUserMessage = existingMessage ?? DesktopMessage.remoteIncomingUserMessage(
            roundtripId: roundtripId,
            sourceLabel: sourceName,
            text: messageText,
            images: images
        )
        let convHex = targetID.uuidString.lowercased()
        if existingMessage == nil, let anchor = existing.flatMap({ UUID(uuidString: $0.anchorMessageId) }) {
            incomingUserMessage.id = anchor
        }
        incomingUserMessage.originRef = DesktopMessageOriginRef(
            conversationId: convHex,
            originLedgerId: "local:\(convHex)",
            eventId: incomingUserMessage.id.uuidString.lowercased()
        )
        if existingMessage == nil {
            announceInsertion(incomingUserMessage, in: conversations[currentIndex].id)
            conversations[currentIndex].messages.append(incomingUserMessage)
        }
        if conversations[currentIndex].messages.count == 1 {
            conversations[currentIndex].title = String(messageText.prefix(60))
            persistMetadata(conversations[currentIndex])
        }
        conversations[currentIndex].updatedAt = Date()
        let pendingRecord = DesktopPendingRoundtripReply(
            roundtripId: roundtripId,
            handoffId: handoff.id,
            conversationId: convHex,
            anchorMessageId: incomingUserMessage.id.uuidString.lowercased(),
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: sourceName,
            sourceConversationId: sourceConversationId,
            endpointRole: "cloud",
            pairingDeviceId: deviceID,
            state: .persisting,
            replyText: nil,
            replyAttachmentPaths: [],
            returnAttempts: 0,
            createdAtMs: postDownloadNowMs,
            expiresAtMs: handoff.expiresAtMs,
            updatedAtMs: postDownloadNowMs,
            isFailureNotice: false,
            continuity: replyContinuity,
            delivery: handoff.delivery
        )
        if existing == nil {
            DesktopPendingRoundtripReply.save(pendingRecord, defaults: defaults, nowMs: postDownloadNowMs)
        }
        persist(conversations[currentIndex])
        await persistence?.value
        guard !unsavedConversationIDs.contains(targetID), cloudSelf.activeCloudClient === client else { return nil }
        if let ledger = cloudSelf.collabStorage {
            do { try await ledger.bindExecution(pendingRecord) } catch { return nil }
        }
        guard conversations.contains(where: { $0.id == targetID }),
              DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, mutate: {
                  $0.anchorMessageId = incomingUserMessage.id.uuidString.lowercased()
                  $0.state = .pendingReply
                  $0.continuity = replyContinuity
              }) != nil else { return nil }

        // Step 4: Persist-Before-Ack — delete cloud handoff ONLY after both message and pending record are durably stored.
        guard cloudSelf.activeCloudClient === client else { return nil }
        _ = await cloudSelf.dismissUnifiedIncomingHandoff(id: handoff.id)

        // Step 5: Trigger normal reply generation (or queue behind busy turn without dropping).
        dispatchCrossDeviceRoundtripReply(roundtripId: roundtripId)
        return targetID
    }

    /// Starts (or queues) normal B-side reply generation for a persisted `pending_reply` roundtrip record.
    @discardableResult
    func dispatchCrossDeviceRoundtripReply(roundtripId: String) -> Bool {
        guard !isStorageReadOnlyLegacyFallback else { return false }
        let defaults = cloudSelf?.defaults ?? .standard
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard let record = DesktopPendingRoundtripReply.record(for: roundtripId, defaults: defaults, nowMs: nowMs),
              record.state == .pendingReply,
              record.pairingDeviceId == cloudSelf?.connection?.deviceId else {
            return false
        }
        guard record.expiresAtMs > nowMs else {
            _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: nowMs) {
                $0.state = .failed
            }
            return false
        }
        guard !inFlightRoundtripReplyIds.contains(roundtripId) else { return false }
        guard let convID = UUID(uuidString: record.conversationId) else {
            Task { @MainActor [weak self] in
                await self?.finalizeCrossDeviceRoundtrip(
                    roundtripId: roundtripId,
                    terminal: .failed,
                    replyText: "",
                    replyImages: [],
                    failureReason: "会话状态异常"
                )
            }
            return false
        }
        guard conversations.contains(where: { $0.id == convID }) else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let loaded = try? await self.storage.load(convID) {
                    if !self.conversations.contains(where: { $0.id == convID }) {
                        self.insertLoadedConversation(loaded)
                    }
                    _ = self.dispatchCrossDeviceRoundtripReply(roundtripId: roundtripId)
                } else {
                    await self.finalizeCrossDeviceRoundtrip(
                        roundtripId: roundtripId,
                        terminal: .failed,
                        replyText: "",
                        replyImages: [],
                        failureReason: "原会话已不存在"
                    )
                }
            }
            return false
        }

        if generatingConversationIDs.contains(convID) || hasBackgroundWriter(convID) {
            var queue = pendingRoundtripQueueByConversation[convID] ?? []
            if !queue.contains(roundtripId) {
                queue.append(roundtripId)
                pendingRoundtripQueueByConversation[convID] = queue
            }
            return false
        }

        do {
            guard let anchor = UUID(uuidString: record.anchorMessageId),
                  conversations.first(where: { $0.id == convID })?.messages.contains(where: { $0.id == anchor }) == true else {
                Task { @MainActor [weak self] in
                    await self?.finalizeCrossDeviceRoundtrip(
                        roundtripId: roundtripId, terminal: .failed, replyText: "",
                        replyImages: [], failureReason: "找不到收到的消息"
                    )
                }
                return false
            }
            let request = try requestConfiguration(conversationID: convID)
            cloudSelf?.macCloudBridge?.start(.roundtrip(roundtripId), origin: record.sourceConversationId)
            inFlightRoundtripReplyIds.insert(roundtripId)
            _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: nowMs) {
                $0.state = .replying
            }
            startGeneration(
                conversationID: convID,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: anchor,
                taskTitle: "回复 \(record.sourceDeviceName)",
                disableTools: false,
                roundtripId: roundtripId,
                roundtripSourceDeviceName: record.sourceDeviceName
            )
            return true
        } catch {
            let reason = error.localizedDescription
            Task { @MainActor [weak self] in
                await self?.finalizeCrossDeviceRoundtrip(
                    roundtripId: roundtripId,
                    terminal: .failed,
                    replyText: "",
                    replyImages: [],
                    failureReason: reason
                )
            }
            return false
        }
    }

    @discardableResult
    func dispatchNextPendingRoundtripIfIdle(for conversationID: UUID) -> Bool {
        guard !generatingConversationIDs.contains(conversationID),
              !hasBackgroundWriter(conversationID) else { return false }
        while var queue = pendingRoundtripQueueByConversation[conversationID], !queue.isEmpty {
            let nextId = queue.removeFirst()
            pendingRoundtripQueueByConversation[conversationID] = queue.isEmpty ? nil : queue
            if dispatchCrossDeviceRoundtripReply(roundtripId: nextId) {
                return true
            }
        }
        return false
    }

    /// Resumes any persisted `pending_reply` or `pending_return` roundtrips on app launch / reconnect / foreground.
    func resumePendingCrossDeviceRoundtrips() async {
        let defaults = cloudSelf?.defaults ?? .standard
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        for pending in DesktopPendingRoundtripReply.pendingReplies(defaults: defaults, nowMs: nowMs) {
            _ = dispatchCrossDeviceRoundtripReply(roundtripId: pending.roundtripId)
        }
        for interrupted in DesktopPendingRoundtripReply.loadAll(from: defaults, nowMs: nowMs).values
        where interrupted.state == .replying && interrupted.expiresAtMs > nowMs
            && interrupted.pairingDeviceId == cloudSelf?.connection?.deviceId
            && !inFlightRoundtripReplyIds.contains(interrupted.roundtripId) {
            await finalizeCrossDeviceRoundtrip(
                roundtripId: interrupted.roundtripId, terminal: .failed, replyText: "",
                replyImages: [], failureReason: "应用关闭时回复中断"
            )
        }
        for pending in DesktopPendingRoundtripReply.pendingReturns(defaults: defaults, nowMs: nowMs) {
            await deliverPendingRoundtripReturn(roundtripId: pending.roundtripId)
        }
    }

    func finalizeCrossDeviceRoundtrip(
        roundtripId: String,
        terminal: DesktopMessageState,
        replyText: String,
        replyImages: [DesktopMessageImage],
        failureReason: String?
    ) async {
        inFlightRoundtripReplyIds.remove(roundtripId)
        let defaults = cloudSelf?.defaults ?? .standard
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard let current = DesktopPendingRoundtripReply.record(for: roundtripId, defaults: defaults, nowMs: nowMs),
              current.state == .replying || current.state == .pendingReply else {
            return
        }

        let localDeviceName = DesktopCloudSelfStore.deviceName
        let trimmedReply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)

        let finalBody: String
        var attachmentPaths: [String] = []
        let isFailureNotice: Bool

        if terminal == .cancelled {
            finalBody = "已在 \(localDeviceName) 取消这次回复。"
            isFailureNotice = true
        } else if terminal == .complete, (!trimmedReply.isEmpty || !replyImages.isEmpty) {
            finalBody = trimmedReply
            isFailureNotice = false
            for image in replyImages.prefix(4) {
                if let file = CrossDeviceHandoffFile(dataURL: image.url, name: image.displayTitle) {
                    let saved = DesktopCloudSelfStore.persistCrossDeviceMedia(
                        data: file.data,
                        mimeType: file.mimeType,
                        preferredName: file.name
                    )
                    if !saved.isEmpty { attachmentPaths.append(saved) }
                } else if FileManager.default.fileExists(atPath: image.url) {
                    attachmentPaths.append(image.url)
                }
            }
        } else {
            let shortReason: String = {
                guard let raw = failureReason?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "" }
                let clean = IOSCredentialRedactor.redactCredentials(raw)
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
                return clean.count > 60 ? String(clean.prefix(59)) + "…" : clean
            }()
            finalBody = shortReason.isEmpty
                ? "\(localDeviceName) 暂时没能完成回复，你可以稍后再试。"
                : "\(localDeviceName) 暂时没能完成回复（\(shortReason)），你可以稍后再试。"
            isFailureNotice = true
        }

        let phase = terminal == .cancelled ? "cancelled" : isFailureNotice ? "failed" : "completed"
        _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: nowMs) {
            $0.state = .pendingReturn
            $0.replyText = finalBody
            $0.replyAttachmentPaths = attachmentPaths
            $0.isFailureNotice = isFailureNotice
            $0.terminalPhase = phase
        }

        cloudSelf?.macCloudBridge?.finish(.roundtrip(roundtripId), phase: phase)
        await deliverPendingRoundtripReturn(roundtripId: roundtripId)
    }

    func deliverPendingRoundtripReturn(roundtripId: String) async {
        guard inFlightRoundtripReturnIds.insert(roundtripId).inserted else { return }
        defer { inFlightRoundtripReturnIds.remove(roundtripId) }

        let defaults = cloudSelf?.defaults ?? .standard
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard let record = DesktopPendingRoundtripReply.record(for: roundtripId, defaults: defaults, nowMs: nowMs),
              record.state == .pendingReturn else {
            return
        }
        guard record.expiresAtMs > nowMs else {
            _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: nowMs) {
                $0.state = .failed
            }
            return
        }
        guard let store = cloudSelf, let client = store.activeCloudClient,
              store.connection?.deviceId == record.pairingDeviceId else { return }

        let replyText = record.replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let maxAttempts = 1 + roundtripReturnRetryDelaysSeconds.count

        for attempt in 0..<maxAttempts {
            guard !Task.isCancelled, store.activeCloudClient === client else { return }
            let attemptNowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            guard record.expiresAtMs > attemptNowMs else {
                _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: attemptNowMs) {
                    $0.state = .failed
                }
                return
            }

            var uploadedAttachments: [CrossDeviceHandoffAttachment] = []
            do {
                for path in record.replyAttachmentPaths.prefix(4) {
                    guard !Task.isCancelled, store.activeCloudClient === client else { return }
                    let url = URL(fileURLWithPath: path)
                    guard let data = try? Data(contentsOf: url), !data.isEmpty,
                          Int64(data.count + CrossDeviceRoundtripAttachment.relayText.utf8.count) <= RelayStore.maxItemBytes else { continue }
                    let filename = url.lastPathComponent
                    let ext = url.pathExtension.lowercased()
                    let mimeType: String = switch ext {
                    case "png": "image/png"
                    case "jpg", "jpeg": "image/jpeg"
                    case "webp": "image/webp"
                    case "pdf": "application/pdf"
                    case "txt", "md": "text/plain"
                    default: "application/octet-stream"
                    }
                    let kind = mimeType.hasPrefix("image/") ? "image" : "file"
                    if let meta = try? await client.createRelayItem(
                        RelayItemCreateRequest(
                            kind: kind,
                            targetDeviceId: record.sourceDeviceId,
                            mimeType: mimeType,
                            filename: filename,
                            text: CrossDeviceRoundtripAttachment.relayText,
                            dataBase64: data.base64EncodedString(),
                            ttlSeconds: RelayStore.defaultTTLSeconds
                        ), taskId: roundtripId
                    ) {
                        uploadedAttachments.append(CrossDeviceHandoffAttachment(
                            relayId: meta.id,
                            mimeType: mimeType,
                            name: filename
                        ))
                    }
                }
            }

            let chunks = Self.chunkRoundtripReplyText(replyText, maxChunkChars: 4_000)
            var handoffMessages: [CrossDeviceHandoffMessage]
            if chunks.isEmpty {
                handoffMessages = [CrossDeviceHandoffMessage(
                    role: "assistant",
                    text: "",
                    attachments: uploadedAttachments.isEmpty ? nil : uploadedAttachments
                )]
            } else {
                handoffMessages = chunks.enumerated().map { idx, chunk in
                    let isLast = idx == chunks.count - 1
                    return CrossDeviceHandoffMessage(
                        role: "assistant",
                        text: chunk,
                        attachments: (isLast && !uploadedAttachments.isEmpty) ? uploadedAttachments : nil
                    )
                }
            }

            var returnReq = DesktopPhase2HandoffCreateRequest(
                kind: .returnResult,
                roundtripId: record.roundtripId,
                autoReturn: false,
                host: "local",
                targetDeviceId: record.sourceDeviceId,
                targetConversationId: record.sourceConversationId,
                sourceDeviceName: DesktopCloudSelfStore.deviceName,
                sourceConversationId: record.conversationId,
                title: "来自 \(DesktopCloudSelfStore.deviceName) 的回复",
                summary: String(replyText.prefix(800)),
                messages: handoffMessages,
                pendingTask: nil,
                continuity: nil
            )

            returnReq.phase = record.terminalPhase ?? (record.isFailureNotice ? "failed" : "completed")
            _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: attemptNowMs) {
                $0.returnAttempts += 1
            }

            guard !Task.isCancelled, store.activeCloudClient === client else { return }
            var delivery = record.delivery
            delivery?.messageKind = "raw_result"
            delivery?.eventId = "result:\(record.roundtripId)"
            if await store.createPhase2ConversationHandoff(returnReq, delivery: delivery, silentNotice: true) != nil {
                let doneMs = Int64(Date().timeIntervalSince1970 * 1_000)
                _ = DesktopPendingRoundtripReply.update(roundtripId: roundtripId, defaults: defaults, nowMs: doneMs) {
                    $0.state = record.isFailureNotice ? .failed : .returned
                }
                return
            }

            if attempt < roundtripReturnRetryDelaysSeconds.count {
                let delay = roundtripReturnRetryDelaysSeconds[attempt]
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled else { return }
            }
        }
    }
}
