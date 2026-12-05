import AppKit
import Foundation
import Observation
@preconcurrency import GatewayCore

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
              !stoppingTaskIDs.contains(runID) else {
            return nil
        }
        return runID
    }

    var selectedSupplementTask: ActiveGeneration? {
        selectedSupplementRunID.flatMap { activeTasks[$0] }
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
        if let selectedID, hasBackgroundWriter(selectedID) {
            errorMessage = "后台任务正在这条会话中运行，请等它结束后再发送。"; return
        }
        // Only when the user explicitly selects a running task does Send act as a supplement to that task.
        if let supplementTask = selectedSupplementTask {
            queueInstruction(for: supplementTask.token)
            return
        }
        guard !isLoading, !isSelectedConversationMutatingBranch,
              !isManagingBackup, !selectedConversationUnavailable else { return }
        guard !isReadingAttachments else { errorMessage = "附件正在读取，请稍候再发送。"; return }
        let rawDraft = draft
        let text = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentAttachments = pendingAttachments
        let currentAnchors = selectedID.flatMap { attachmentDraftAnchors[$0] } ?? [:]
        guard !text.isEmpty || !currentAttachments.isEmpty else { return }
        do {
            let request = try requestConfiguration()
            if selectedID == nil { createConversation() }
            guard let id = selectedID, let index = conversations.firstIndex(where: { $0.id == id }) else { return }
            let continuation = (currentAttachments.isEmpty && !generatingConversationIDs.contains(id))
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
                        replyTo: pendingReplyDrafts[id],
                        status: .pending
                    )
                )
                pendingReplyDrafts[id] = nil
                draft = ""
                pendingAttachments = []
                drafts[id] = nil
                attachments[id] = nil
                attachmentDraftAnchors[id] = nil
                return
            }
            let pendingReply = pendingReplyDrafts[id]
            var message = try provider.userMessage(id: UUID(), text: submission.text, attachments: submission.attachments)
            let convString = id.uuidString.lowercased()
            message.originRef = DesktopMessageOriginRef(
                conversationId: convString,
                originLedgerId: "local:\(convString)",
                eventId: message.id.uuidString.lowercased()
            )
            message.replyTo = pendingReply
            conversations[index].messages.append(message)
            pendingReplyDrafts[id] = nil
            if let continuation {
                intelligentUIHost.recordReceipt(continuation, userMessageID: message.id)
            }
            if conversations[index].messages.count == 1 {
                conversations[index].title = String((text.isEmpty ? currentAttachments.first?.name ?? "附件对话" : text).prefix(60))
                persistMetadata(conversations[index])
            }
            draft = ""
            pendingAttachments = []
            drafts[id] = nil
            attachments[id] = nil
            attachmentDraftAnchors[id] = nil
            startGeneration(
                conversationID: id,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: message.id,
                taskTitle: taskTitle,
                statusInput: rawDraft
            )
        } catch { errorMessage = error.localizedDescription }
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
              !stoppingTaskIDs.contains(targetRunID) else { return false }
        guard pendingAttachments.isEmpty, !isReadingAttachments else {
            recordError("生成中仅支持排队文本。请保留附件，停止当前生成后再发送。", owner: owner)
            return false
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        instructionQueue.append(
            DesktopQueuedInstruction(
                id: UUID(),
                conversationID: owner,
                runID: active.token,
                kind: .supplement,
                targetTitle: active.title,
                text: text,
                replyTo: pendingReplyDrafts[owner],
                status: .pending
            )
        )
        pendingReplyDrafts[owner] = nil
        draft = ""
        drafts[owner] = nil
        if let conversation = conversations.first(where: { $0.id == owner }) {
            active.personaStatus?.refresh(soul: agentSoul, systemPrompt: settings.systemPrompt, history: conversation.messages,
                                         latest: text, isAddition: true)
        }
        supplementTargets[owner] = nil
        return true
    }

    func withdrawQueuedInstruction(_ id: UUID) {
        guard let item = instructionQueue.first(where: { $0.id == id }), item.status == .pending,
              summaries.contains(where: { $0.id == item.conversationID }) else { return }
        let existing = item.conversationID == selectedID ? draft : drafts[item.conversationID] ?? ""
        if let reply = item.replyTo {
            if let current = pendingReplyDrafts[item.conversationID], current.originRef != reply.originRef {
                recordError("请先发送或取消当前草稿的引用。", owner: item.conversationID)
                return
            }
            pendingReplyDrafts[item.conversationID] = reply
        }
        let restored = [existing, item.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if item.conversationID == selectedID { draft = restored }
        drafts[item.conversationID] = restored
        let latestSupplement = instructionQueue.last { $0.kind == .supplement && $0.runID == item.runID }
        instructionQueue.removeAll { $0.id == id }
        if latestSupplement?.id == id { activeTasks[item.runID]?.personaStatus?.clear() }
    }

    func sendQueuedInstructions() {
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
        guard let active = activeTasks[token], active.conversationID == owner,
              active.usesTools, !stoppingTaskIDs.contains(token) else { return [] }
        let pending = instructionQueue.filter {
            $0.conversationID == owner && $0.kind == .supplement && $0.runID == token && $0.status == .pending
        }.prefix { $0.replyTo == nil }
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

        if let runID {
            let pendingSupplements = instructionQueue.filter {
                $0.conversationID == owner && $0.kind == .supplement && $0.runID == runID && $0.status == .pending
            }
            if !pendingSupplements.isEmpty {
                do {
                    let request = try requestConfiguration(conversationID: owner)
                    let messages = try pendingSupplements.map(queuedMessage)
                    let ids = Set(pendingSupplements.map(\.id))
                    for queueIndex in instructionQueue.indices where ids.contains(instructionQueue[queueIndex].id) {
                        instructionQueue[queueIndex].status = .delivering
                    }
                    conversations[index].messages.append(contentsOf: messages)
                    startGeneration(
                        conversationID: owner,
                        configuration: request.0,
                        apiKey: request.1,
                        triggerUserMessageID: messages.last?.id
                    )
                } catch {
                    recordError("排队指令尚未发送，已保留在队列中。\(error.localizedDescription)", owner: owner)
                }
                return
            }
        }

        // If there is a pending newTask in this conversation, start one per available concurrency slot.
        if instructionQueue.contains(where: { $0.conversationID == owner && $0.kind == .newTask && $0.status == .pending }) {
            startNextQueuedNewTasks(preferredOwner: owner)
            return
        }

        // Fallback: manual send of any remaining pending supplement items when the conversation is idle.
        guard !generatingConversationIDs.contains(owner) else { return }
        let pending = instructionQueue.filter {
            $0.conversationID == owner && $0.status == .pending && (runID == nil || $0.runID == runID)
        }
        guard !pending.isEmpty else { return }
        do {
            let request = try requestConfiguration(conversationID: owner)
            let messages = try pending.map(queuedMessage)
            let ids = Set(pending.map(\.id))
            for queueIndex in instructionQueue.indices where ids.contains(instructionQueue[queueIndex].id) {
                instructionQueue[queueIndex].status = .delivering
            }
            conversations[index].messages.append(contentsOf: messages)
            startGeneration(
                conversationID: owner,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: messages.last?.id
            )
        } catch { recordError("排队指令尚未发送，已保留在队列中。\(error.localizedDescription)", owner: owner) }
    }

    func startNextQueuedNewTasks(preferredOwner: UUID? = nil) {
        guard !isLoading, !isManagingBackup else { return }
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
                let request = try requestConfiguration(conversationID: owner)
                let userMessage = try queuedMessage(item)
                instructionQueue[queueIndex].status = .delivering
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
                    taskTitle: item.targetTitle
                )
            } catch {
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

    func startGeneration(
        conversationID: UUID,
        configuration: DesktopProviderConfiguration,
        apiKey: String,
        preparedResponseID: UUID? = nil,
        triggerUserMessageID: UUID? = nil,
        taskTitle: String? = nil,
        statusInput: String? = nil,
        voiceCallID: String? = nil,
        transientUserPrompt: String? = nil,
        disableTools: Bool = false,
        autoGreetContinuityId: String? = nil
    ) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            return
        }
        let otherOwnedIDs = Set(activeTasks(in: conversationID).flatMap(\.ownedMessageIDs))
        var messages = conversations[index].messages
        let replyID: UUID
        if let preparedResponseID {
            guard let reply = messages.last, reply.id == preparedResponseID, reply.role == .assistant else {
                if let greetId = autoGreetContinuityId {
                    inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
                }
                return
            }
            replyID = preparedResponseID
            messages.removeLast()
        } else {
            var reply = DesktopMessage(role: .assistant, text: "", state: .streaming)
            if let voiceCallID { reply.markCascadedSpokenReply(callID: voiceCallID) }
            replyID = reply.id
            conversations[index].messages.append(reply)
            conversations[index].updatedAt = Date()
            persist(conversations[index])
        }
        let resolvedUserMessage = triggerUserMessageID.flatMap { targetID in
            messages.first(where: { $0.id == targetID })
        } ?? messages.last(where: { $0.role == .user })
        let resolvedTitle = taskTitle ?? Self.shortTaskTitle(from: resolvedUserMessage?.text ?? "")
        let prefixIDs = messages.map(\.id)
        // Exclude uncommitted in-flight assistant/tool messages owned by other concurrent tasks in this conversation
        // so this task's request history never contains an empty streaming assistant message or dangling tool call.
        var providerHistory = messages.filter { !otherOwnedIDs.contains($0.id) }
        if let transientUserPrompt, !transientUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            providerHistory.append(DesktopMessage(role: .user, text: transientUserPrompt))
        }
        let hasCompaction = insights.checkpoint(for: conversations[index]) != nil
        let continuityContext = activeContinuityContext(for: conversationID).map {
            DesktopContinuityPromptBuilder.renderContextBlock(record: $0, compact: hasCompaction)
        } ?? ""
        do {
            providerHistory = try requestMessages(
                providerHistory,
                conversationID: conversationID,
                configuration: configuration,
                continuityContext: continuityContext
            )
        } catch {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            if let replyIndex = conversations[index].messages.firstIndex(where: { $0.id == replyID }) {
                conversations[index].messages[replyIndex].state = .failed
            }
            persist(conversations[index])
            recordError("读取本地知识上下文失败。\(error.localizedDescription)", owner: conversationID)
            return
        }
        if !unsavedConversationIDs.contains(conversationID), !unsavedMetadataIDs.contains(conversationID) {
            if selectedID == conversationID { errorMessage = nil }
            conversationErrors[conversationID] = nil
        }
        let token = UUID()
        let effectiveToolsEnabled = !disableTools && agentTasks.toolsEnabled
        let effectiveSubagentsEnabled = !disableTools && agentTasks.subagentsEnabled
        let usesTools = effectiveToolsEnabled || effectiveSubagentsEnabled
        generatingTaskIDs.insert(token)
        stoppingTaskIDs.remove(token)
        if !activeTaskOrder.contains(token) { activeTaskOrder.append(token) }
        generatingConversationIDs.insert(conversationID)
        stoppingConversationIDs.remove(conversationID)
        if !generationOrder.contains(conversationID) { generationOrder.append(conversationID) }
        do {
            let isSpecialistBotSession = specialistBots.find(conversationID: conversationID) != nil
            let executeVoiceCall = (disableTools || isSpecialistBotSession) ? nil : voiceCallExecutor(for: conversationID)
            let executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)?
            let resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))?
            if !disableTools && cloudSelf != nil {
                let ownerHex = conversationID.uuidString.lowercased()
                executeRelayTool = { [weak self] toolName, argsJSON, egressAuthorization in
                    guard let store = self?.cloudSelf else {
                        return #"{"ok":false,"error":"cloud_not_paired"}"#
                    }
                    return await store.executeRelayAgentTool(
                        name: toolName,
                        argumentsJSON: argsJSON,
                        conversationId: ownerHex,
                        egressAuthorization: egressAuthorization
                    )
                }
                resolveEgressTarget = { [weak self] toolName, argsJSON in
                    guard let store = self?.cloudSelf else { return (nil, nil, nil, nil) }
                    let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [String: Any] ?? [:]
                    if toolName == CrossDeviceToolNames.delegateTo {
                        return (store.connection?.gatewayId, store.connection?.name, nil, store.connection?.deviceId)
                    }
                    if toolName == CrossDeviceToolNames.deviceCall {
                        let id = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return (id, store.pairedDevicesCapabilities.first { $0.deviceId == id }?.deviceName ?? id, nil, store.connection?.deviceId)
                    }
                    let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if rawKind == DesktopHandoffKind.returnResult.rawValue {
                        if let pointer = DesktopHandoffSourcePointer.pointer(for: conversationID, defaults: store.defaults) {
                            let sourceId = pointer.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let resolvedId = sourceId.isEmpty ? nil : sourceId
                            let sourceConv = pointer.sourceConversationId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let sourceName = pointer.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let resolvedName = sourceName.isEmpty
                                ? resolvedId.flatMap { id in store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName }
                                : sourceName
                            return sourceConv.isEmpty ? (nil, nil, nil, nil) : (resolvedId, resolvedName, sourceConv, store.connection?.deviceId)
                        }
                        return (nil, nil, nil, nil)
                    }
                    let explicit = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    var resolvedId = (explicit?.isEmpty == false) ? explicit : nil
                    if resolvedId == nil {
                        let otherOnline = store.pairedDevicesCapabilities.filter { $0.live && $0.deviceId != store.connection?.deviceId }
                        if otherOnline.count == 1 { resolvedId = otherOnline[0].deviceId }
                    }
                    let displayName = resolvedId.flatMap { id in
                        store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
                    }
                    return (resolvedId, displayName ?? resolvedId, nil, store.connection?.deviceId)
                }
            } else {
                executeRelayTool = nil
                resolveEgressTarget = nil
            }
            let relayHop = DesktopBotCollaborationCoordinator.extractRelayHop(from: resolvedUserMessage)
            let run = try provider.start(
                configuration: configuration,
                apiKey: apiKey,
                messages: providerHistory,
                responseID: replyID,
                context: DesktopRunContext(
                    conversationID: conversationID,
                    toolsEnabled: effectiveToolsEnabled,
                    subagentsEnabled: effectiveSubagentsEnabled,
                    toolRounds: settings.agentToolRoundLimit,
                    runMinutes: settings.agentRunMinutes,
                    isSpecialistBot: isSpecialistBotSession,
                    relayHop: relayHop,
                    taskTitle: resolvedUserMessage?.text.isEmpty == false ? resolvedUserMessage?.text : resolvedTitle,
                    persistTurns: { [weak self] turns in
                        guard let self else { return false }
                        return await self.persistAgentTurns(turns, owner: conversationID, token: token)
                    },
                    drainSteer: { [weak self] in
                        self?.drainQueuedInstructions(owner: conversationID, token: token) ?? []
                    },
                    historySnapshot: { [weak self] in
                        guard let self, let conversation = self.conversations.first(where: { $0.id == conversationID }) else {
                            return ([], [])
                        }
                        let covered = self.insights.checkpoint(for: conversation)?.coveredMessageIDs ?? []
                        return (conversation.messages, Set(covered))
                    },
                    executeBotTool: { [weak self] toolName, argsJSON, senderConvID, hop in
                        guard let self else {
                            return #"{"ok":false,"error":"workspace_released"}"#
                        }
                        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
                        return await self.botCollaboration.executeTool(
                            name: toolName,
                            arguments: args,
                            senderConversationID: senderConvID,
                            currentHop: hop,
                            isSubagent: false
                        )
                    },
                    applyLocalReaction: { [weak self] targetConvID, targetMessageID, emoji in
                        guard let self else {
                            return DesktopLocalMessageReactionResult(applied: false, error: "workspace_released")
                        }
                        return self.applyLocalAgentReaction(
                            conversationID: targetConvID,
                            targetMessageID: targetMessageID,
                            emoji: emoji
                        )
                    },
                    executeTodoTool: { [weak self] toolName, argsJSON, ownerConvID in
                        guard let self else {
                            return #"{"ok":false,"error":"workspace_released"}"#
                        }
                        return self.executeTodoTool(name: toolName, argumentsJSON: argsJSON, conversationID: ownerConvID)
                    },
                    executeNoteTool: { [weak self] argsJSON, ownerConvID in
                        guard let self else {
                            return #"{"ok":false,"error":"workspace_released"}"#
                        }
                        return self.executeNoteTool(argumentsJSON: argsJSON, conversationID: ownerConvID)
                    },
                    executeVoiceCall: executeVoiceCall,
                    executeRelayTool: executeRelayTool,
                    resolveEgressTarget: resolveEgressTarget,
                    currentPairedDeviceIDs: { [weak self] in
                        guard let store = self?.cloudSelf, let selfID = store.connection?.deviceId else { return [] }
                        return Set(store.pairedDevicesCapabilities.map(\.deviceId)).subtracting([selfID])
                    },
                    onlineDevicesForToolSpecs: cloudSelf?.pairedDevicesCapabilities ?? []
                )
            )
            var state = ActiveGeneration(
                token: token,
                conversationID: conversationID,
                title: resolvedTitle,
                userMessageID: resolvedUserMessage?.id,
                initialAssistantID: replyID,
                voiceCallID: voiceCallID,
                run: run,
                assistantID: replyID,
                prefixIDs: prefixIDs,
                ownedMessageIDs: [replyID],
                usesTools: usesTools,
                task: nil,
                lastCheckpoint: Date(),
                autoGreetContinuityId: autoGreetContinuityId
            )
            if !isSpecialistBotSession {
                state.personaStatus = makePersonaStatus(configuration: configuration, apiKey: apiKey)
                if let latest = resolvedUserMessage, autoGreetContinuityId == nil {
                    let history = messages.filter { $0.id != latest.id && !otherOwnedIDs.contains($0.id) }
                    state.personaStatus?.refresh(soul: agentSoul, systemPrompt: settings.systemPrompt, history: history,
                                                latest: statusInput ?? latest.textForEditing, isAddition: false)
                }
            }
            state.task = Task { [weak self] in
                for await _ in run.signals {
                    guard let self, self.activeTasks[token] != nil else { return }
                    self.apply(run.drain(), for: conversationID, token: token)
                    // Coalesce token bursts into ~30 layout passes a second; drain() returns everything that arrived.
                    try? await Task.sleep(for: .milliseconds(self.transcriptIsUserScrolling ? 250 : 33))
                }
            }
            activeTasks[token] = state
            syncConversationGenerationFlags(conversationID)
        } catch {
            if let greetId = autoGreetContinuityId {
                inFlightAutoGreetKeys.remove(Self.autoGreetLockKey(conversationID: conversationID, continuityId: greetId))
            }
            clearTask(token: token, conversationID: conversationID)
            if let replyIndex = conversations[index].messages.firstIndex(where: { $0.id == replyID }) {
                conversations[index].messages[replyIndex].state = .failed
            }
            persist(conversations[index])
            recordError("无法开始生成，请检查服务商设置后重试。", owner: conversationID)
        }
    }

    func apply(_ events: [DesktopProviderEvent], checkpoint: Bool = true) {
        let target = selectedID.flatMap({ generatingConversationIDs.contains($0) ? $0 : nil }) ?? generationConversationID
        guard let conversationID = target else { return }
        apply(events, for: conversationID, checkpoint: checkpoint)
    }

    func apply(_ events: [DesktopProviderEvent], for conversationID: UUID, token: UUID? = nil, checkpoint: Bool = true) {
        let resolvedToken = token ?? activeTasks(in: conversationID).last?.token
        guard let resolvedToken,
              var active = activeTasks[resolvedToken],
              active.conversationID == conversationID,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        var terminal: DesktopMessageState?
        for event in events {
            switch event {
            case .snapshot(let text, let reasoning, let canonicalJSON, let unsupportedPartCount, let tools):
                guard let messageID = active.assistantID ?? active.ownedMessageIDs.last,
                      let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { continue }
                active.personaStatus?.received(text: text, tools: tools)
                if conversations[index].messages[messageIndex].text != text {
                    conversations[index].messages[messageIndex].text = text
                }
                if conversations[index].messages[messageIndex].reasoning != reasoning {
                    conversations[index].messages[messageIndex].reasoning = reasoning
                }
                conversations[index].messages[messageIndex].canonicalJSON = canonicalJSON
                conversations[index].messages[messageIndex].unsupportedPartCount = unsupportedPartCount
                if conversations[index].messages[messageIndex].tools != tools {
                    conversations[index].messages[messageIndex].tools = tools
                }
                if let callID = active.voiceCallID {
                    conversations[index].messages[messageIndex].markCascadedSpokenReply(callID: callID)
                }
            case .transcript(let turns):
                guard !turns.isEmpty else { continue }
                if let reply = turns.last(where: { $0.role == .assistant }) {
                    active.personaStatus?.received(text: reply.text, tools: reply.tools)
                }
                replaceTaskTurnsInPlace(turns, for: &active, in: &conversations[index].messages)
            case .complete:
                terminal = .complete
            case .cancelled:
                terminal = .cancelled
            case .failed(let message):
                terminal = .failed
                recordError(message, owner: conversationID)
            }
        }
        activeTasks[resolvedToken] = active
        if let terminal {
            let ownedSet = Set(active.ownedMessageIDs)
            if active.assistantID == nil, terminal != .complete {
                let reply = DesktopMessage(role: .assistant, text: "", state: terminal)
                if let lastOwnedIndex = conversations[index].messages.lastIndex(where: { ownedSet.contains($0.id) }) {
                    conversations[index].messages.insert(reply, at: lastOwnedIndex + 1)
                } else if let userID = active.userMessageID,
                          let userIndex = conversations[index].messages.firstIndex(where: { $0.id == userID }) {
                    conversations[index].messages.insert(reply, at: userIndex + 1)
                } else {
                    conversations[index].messages.append(reply)
                }
                active.ownedMessageIDs.append(reply.id)
                active.assistantID = reply.id
            }
            if let messageID = active.assistantID,
               let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) {
                conversations[index].messages[messageIndex].state = terminal
            }
            for ownedID in active.ownedMessageIDs where ownedID != active.assistantID {
                if let msgIdx = conversations[index].messages.firstIndex(where: { $0.id == ownedID }),
                   conversations[index].messages[msgIdx].state == .streaming {
                    conversations[index].messages[msgIdx].state = terminal == .complete ? .complete : terminal
                }
            }
            conversations[index].updatedAt = Date()
            persist(conversations[index])
            let writer = persistence
            let completedToken = active.token
            let finalAssistant = conversations[index].messages.last {
                $0.role == .assistant && ($0.id == active.assistantID || ownedSet.contains($0.id))
            }
            active.onVoiceReplyFinished?(finalAssistant)
            let notify = !active.usesTools && (terminal == .complete || terminal == .failed)
            let canonicalIDs = Set(conversations[index].messages.map(\.id))
            for queueIndex in instructionQueue.indices where instructionQueue[queueIndex].conversationID == conversationID
                && instructionQueue[queueIndex].runID == completedToken && !canonicalIDs.contains(instructionQueue[queueIndex].id) {
                instructionQueue[queueIndex].status = .pending
            }
            clearTask(token: completedToken, conversationID: conversationID)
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
            let hasPendingSupplement = terminal == .complete && instructionQueue.contains(where: {
                $0.conversationID == conversationID && $0.kind == .supplement && $0.runID == completedToken && $0.status == .pending
            })
            let hasPendingNewTask = instructionQueue.contains(where: {
                $0.kind == .newTask && $0.status == .pending
            })
            if hasPendingSupplement || hasPendingNewTask {
                let followupToken = UUID()
                let task = Task { [weak self] in
                    await writer?.value
                    guard let self, self.queuedRequestTasks[conversationID]?.token == followupToken else { return }
                    self.queuedRequestTasks[conversationID] = nil
                    guard !Task.isCancelled else { return }
                    if hasPendingSupplement {
                        self.startQueuedRequest(owner: conversationID, runID: completedToken)
                    }
                    if hasPendingNewTask {
                        self.startNextQueuedNewTasks(preferredOwner: conversationID)
                    }
                }
                queuedRequestTasks[conversationID] = (followupToken, task)
            }
            if selectedID == conversationID { reloadFiles() }
            if terminal == .complete && !generatingConversationIDs.contains(conversationID) {
                scheduleAutomaticCompaction(owner: conversationID)
            }
            if !hasPendingSupplement, !hasPendingNewTask {
                dispatchPendingHandoffAutoGreetIfIdle(for: conversationID)
            }
        } else if checkpoint, Date().timeIntervalSince(active.lastCheckpoint) >= 1 {
            active.lastCheckpoint = Date()
            activeTasks[resolvedToken] = active
            persist(conversations[index])
        }
    }

    private func replaceTaskTurnsInPlace(
        _ turns: [DesktopMessage],
        for active: inout ActiveGeneration,
        in messages: inout [DesktopMessage]
    ) {
        func mergePreservedInteractionMetadata(_ incoming: inout [DesktopMessage], from previous: ArraySlice<DesktopMessage>) {
            var previousByID: [UUID: DesktopMessage] = [:]
            for item in previous { previousByID[item.id] = item }
            if let first = previous.first(where: { $0.role == .assistant }), !first.variantIDs.isEmpty,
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
        if let callID = active.voiceCallID {
            for index in incoming.indices {
                incoming[index].markCascadedSpokenReply(callID: callID)
            }
        }
        let ownedSet = Set(active.ownedMessageIDs)
        if let firstOwned = messages.firstIndex(where: { ownedSet.contains($0.id) }),
           let lastOwned = messages.lastIndex(where: { ownedSet.contains($0.id) }),
           firstOwned <= lastOwned {
            let previous = messages[firstOwned...lastOwned]
            mergePreservedInteractionMetadata(&incoming, from: previous)
            let cards = previous.filter { !ownedSet.contains($0.id) && $0.isCrossDeviceCard }
            messages.replaceSubrange(firstOwned...lastOwned, with: incoming + cards)
            active.ownedMessageIDs = incoming.map(\.id)
            active.assistantID = incoming.last?.role == .assistant ? incoming.last?.id : nil
            return
        }
        let prefix = Array(messages.prefix(active.prefixIDs.count))
        guard prefix.map(\.id) == active.prefixIDs else { return }
        let previous = messages.dropFirst(prefix.count)
        mergePreservedInteractionMetadata(&incoming, from: previous)
        let cards = previous.filter { !ownedSet.contains($0.id) && $0.isCrossDeviceCard }
        messages = prefix + incoming + cards
        active.ownedMessageIDs = incoming.map(\.id)
        active.assistantID = incoming.last?.role == .assistant ? incoming.last?.id : nil
    }

    func persistAgentTurns(_ turns: [DesktopMessage], owner: UUID, token: UUID) async -> Bool {
        guard let active = activeTasks[token], active.conversationID == owner,
              let current = conversations.first(where: { $0.id == owner }) else { return false }
        let ownedSet = Set(active.ownedMessageIDs)
        let hasOwnedSlot = current.messages.contains { ownedSet.contains($0.id) }
        let hasPrefixMatch = current.messages.prefix(active.prefixIDs.count).map(\.id) == active.prefixIDs
        guard hasOwnedSlot || hasPrefixMatch else { return false }
        apply([.transcript(turns)], for: owner, token: token, checkpoint: false)
        guard let value = conversations.first(where: { $0.id == owner }) else { return false }
        persist(value)
        let writer = persistence
        await writer?.value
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
        queuedRequestTasks[owner]?.task.cancel()
        queuedRequestTasks[owner] = nil
        if mutatingBranchConversationIDs.contains(owner) { branchGenerationCancelled.insert(owner) }
        let tasks = activeTasks(in: owner)
        for task in tasks where !stoppingTaskIDs.contains(task.token) {
            stopTask(task.token)
        }
    }

    func stopAll() {
        botDispatchQueues.removeAll()
        for owner in Array(queuedRequestTasks.keys) {
            queuedRequestTasks[owner]?.task.cancel()
            queuedRequestTasks[owner] = nil
        }
        for owner in mutatingBranchConversationIDs { branchGenerationCancelled.insert(owner) }
        for token in activeTaskOrder { stopTask(token) }
    }

    func clearTask(token: UUID, conversationID: UUID? = nil) {
        let owner = conversationID ?? activeTasks[token]?.conversationID
        activeTasks[token]?.personaStatus?.clear()
        activeTasks[token] = nil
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
            activeTasks[token] = nil
            generatingTaskIDs.remove(token)
            stoppingTaskIDs.remove(token)
            activeTaskOrder.removeAll { $0 == token }
        }
        syncConversationGenerationFlags(owner)
    }

    // MARK: - Voice Call Integration

    /// Submits a spoken user utterance into the active conversation and starts generation,
    /// returning the run token and initial assistant message ID for live delta streaming.
    func sendVoiceCallMessage(
        _ rawText: String,
        in id: UUID,
        delegationItemId: String? = nil,
        voiceCallID: String? = nil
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
            let request = try requestConfiguration(conversationID: id)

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

            let previousTokens = Set(activeTaskOrder)
            let taskTitle = Self.shortTaskTitle(from: text)
            startGeneration(
                conversationID: id,
                configuration: request.0,
                apiKey: request.1,
                triggerUserMessageID: message.id,
                taskTitle: taskTitle,
                statusInput: text,
                voiceCallID: delegationItemId == nil ? voiceCallID : nil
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
        in conversationID: UUID
    ) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        var message = DesktopMessage(role: role, text: trimmed, state: .complete)
        let convString = conversationID.uuidString.lowercased()
        message.originRef = DesktopMessageOriginRef(
            conversationId: convString,
            originLedgerId: "local:\(convString)",
            eventId: message.id.uuidString.lowercased()
        )
        if let callID {
            message.markVoiceCallTranscript(callID: callID)
        }
        conversations[index].messages.append(message)
        if conversations[index].messages.count == 1, role == .user {
            conversations[index].title = String(trimmed.prefix(60))
            persistMetadata(conversations[index])
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        return message.id
    }

    /// Updates a previously flushed real-time voice transcript bubble in-place while preserving call metadata.
    func updateRealtimeVoiceTranscriptMessage(id messageID: UUID, text: String, in conversationID: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let convIndex = conversations.firstIndex(where: { $0.id == conversationID }),
              let msgIndex = conversations[convIndex].messages.lastIndex(where: { $0.id == messageID }) else {
            return
        }
        guard conversations[convIndex].messages[msgIndex].text.trimmingCharacters(in: .whitespacesAndNewlines) != trimmed else {
            return
        }
        conversations[convIndex].messages[msgIndex].updateTextPreservingVoiceCallMetadata(trimmed)
        if msgIndex == 0 && conversations[convIndex].messages[msgIndex].role == .user {
            conversations[convIndex].title = String(trimmed.prefix(60))
            persistMetadata(conversations[convIndex])
        }
        conversations[convIndex].updatedAt = Date()
        persist(conversations[convIndex])
    }

    /// Appends or updates the single call-end summary card for `callID` in the conversation timeline.
    func appendVoiceCallSummaryMarker(
        callID: String = UUID().uuidString.lowercased(),
        durationSeconds: Int,
        turnCount: Int,
        in conversationID: UUID
    ) {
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

        let summary = DesktopVoiceCallSummary(
            callID: callID,
            durationSeconds: max(0, durationSeconds),
            turnCount: resolvedTurns,
            previewLines: DesktopVoiceCallCardModel.previewLines(from: entries)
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
    }

    /// §4: Persists or updates a `crossDeviceCard` message in the target (or currently selected) local conversation
    /// so it survives app restart and is directly readable by the local Mac Agent.
    @discardableResult
    func appendOrUpdateCrossDeviceCard(_ card: CrossDeviceCard, conversationIdHex: String? = nil) -> Bool {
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
            conversations[index].messages.append(DesktopMessage.crossDeviceCardMessage(card: card))
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        return true
    }

    func persistCrossDeviceCard(_ card: CrossDeviceCard, conversationIdHex: String?) async -> Bool {
        let targetID = conversationIdHex == nil ? selectedID : conversationIdHex.flatMap(UUID.init(uuidString:))
        guard let targetID else { return false }
        if !conversations.contains(where: { $0.id == targetID }) {
            guard let loaded = try? await storage.load(targetID) else { return false }
            if !conversations.contains(where: { $0.id == targetID }) { conversations.append(loaded) }
        }
        guard appendOrUpdateCrossDeviceCard(card, conversationIdHex: targetID.uuidString) else { return false }
        await persistence?.value
        return !unsavedConversationIDs.contains(targetID)
    }

    /// F-lite: Persists or updates a `crossDeviceCard(kind="screen")` carrying video payload (`videoRef`, `durationMs`, `posterRef`).
    @discardableResult
    func appendOrUpdateScreenVideoCard(
        _ card: CrossDeviceCard,
        video: DesktopScreenCardVideoPayload,
        conversationIdHex: String? = nil
    ) -> Bool {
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
            conversations[index].messages.append(DesktopMessage.crossDeviceScreenVideoMessage(card: card, video: video))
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
            if !conversations.contains(where: { $0.id == targetID }) { conversations.append(loaded) }
        }
        guard appendOrUpdateScreenVideoCard(card, video: video, conversationIdHex: targetID.uuidString) else { return false }
        await persistence?.value
        return !unsavedConversationIDs.contains(targetID)
    }

    /// §4: Persists or updates a `crossDeviceCard(kind="orchestration")` in-place by `cardId`.
    @discardableResult
    func appendOrUpdateOrchestrationCard(_ card: DesktopOrchestrationCard, conversationIdHex: String? = nil) -> Bool {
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
            conversations[index].messages.append(DesktopMessage.orchestrationCardMessage(card: card))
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
            if !conversations.contains(where: { $0.id == targetID }) { conversations.append(loaded) }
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
        let dialogueMessages = conversation.messages.filter { ($0.role == .user || $0.role == .assistant) && !$0.isHiddenFromTimeline && $0.crossDeviceCard == nil }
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
        for msg in conversation.messages.suffix(12) {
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
        for msg in conversation.messages.suffix(10) {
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
            .recall(query: recallQuery, limit: HandoffStore.maxWorkingMemories)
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
        let dialogueMessages = conversation.messages.filter { ($0.role == .user || $0.role == .assistant) && $0.crossDeviceCard == nil && !$0.isHiddenFromTimeline }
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

    func updateCrossDeviceCardStatus(cardId: String, status: CrossDeviceCard.Status, conversationID: UUID? = nil) {
        guard let selectedID = conversationID ?? selectedID,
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

    /// Resolves the target conversation for in-place handoff continuation:
    /// prefers the currently selected main conversation; if none is selected (or it's a specialist bot / unavailable),
    /// reuses an existing blank main conversation or silently creates an empty one.
    private func resolveHandoffTargetConversationID(switchToChatSurface: Bool) -> UUID? {
        let botIDs = specialistBotConversationIDs
        if let current = selectedID,
           !botIDs.contains(current),
           conversations.contains(where: { $0.id == current }) {
            if switchToChatSurface {
                activeSurface = .chat
                cloudDialoguePresented = false
            }
            return current
        }
        if let lastMain = lastMainConversationID,
           !botIDs.contains(lastMain),
           conversations.contains(where: { $0.id == lastMain }) {
            select(lastMain)
            if switchToChatSurface {
                activeSurface = .chat
                cloudDialoguePresented = false
            }
            return lastMain
        }
        if let existingBlank = conversations.first(where: { !botIDs.contains($0.id) && $0.messages.isEmpty }) {
            select(existingBlank.id)
            if switchToChatSurface {
                activeSurface = .chat
                cloudDialoguePresented = false
            }
            return existingBlank.id
        }
        createConversation()
        if switchToChatSurface {
            activeSurface = .chat
            cloudDialoguePresented = false
        }
        return selectedID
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
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard !handoff.isReturnResult, handoff.expiresAtMs > nowMs else { return nil }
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

        guard let targetID = resolveHandoffTargetConversationID(switchToChatSurface: switchToChatSurface) else {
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
        guard checkpoint.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return nil }
        guard let store = cloudSelf,
              !store.dismissedCheckpointKeys.contains(DesktopCloudSelfStore.checkpointDismissKey(for: checkpoint)) else { return nil }
        let key = DesktopCloudSelfStore.checkpointDismissKey(for: checkpoint)
        guard store.acceptingCheckpointKeys.insert(key).inserted else { return nil }
        defer { store.acceptingCheckpointKeys.remove(key) }

        guard let targetID = resolveHandoffTargetConversationID(switchToChatSurface: switchToChatSurface),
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
        resultID: String,
        sourceLabel: String,
        text: String,
        images: [DesktopMessageImage] = [],
        conversationIdHex: String?
    ) async -> Bool {
        let targetID = conversationIdHex == nil ? selectedID : conversationIdHex.flatMap(UUID.init(uuidString:))
        guard let targetID else { return false }
        if !conversations.contains(where: { $0.id == targetID }) {
            guard let loaded = try? await storage.load(targetID) else { return false }
            if !conversations.contains(where: { $0.id == targetID }) { conversations.append(loaded) }
        }
        guard let index = conversations.firstIndex(where: { $0.id == targetID }) else { return false }
        if conversations[index].messages.contains(where: { $0.remoteResultID == resultID }) {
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
        conversations[index].messages.append(message)
        conversations[index].updatedAt = Date()
        persist(conversations[index])
        await persistence?.value
        return !unsavedConversationIDs.contains(targetID)
    }

    /// §5.2 & §5.3: Handles an incoming `kind == "return_result"` handoff by downloading referenced attachments
    /// and writing the result directly into the original `targetConversationId` as an attributed normal assistant message.
    @discardableResult
    func applyReturnResultHandoff(_ handoff: DesktopUnifiedHandoffItem) async -> Bool {
        guard let localDeviceId = cloudSelf?.connection?.deviceId, handoff.targetDeviceId == localDeviceId,
              let targetHex = handoff.targetConversationId, UUID(uuidString: targetHex) != nil else { return false }
        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        var images: [DesktopMessageImage] = []
        var fileLines: [String] = []
        for msg in handoff.resolvedMessages {
            for reference in msg.attachments ?? [] {
                var savedPath: String? = nil
                var resolvedMime = reference.mimeType
                if let client = cloudSelf?.activeCloudClient,
                   let item = try? await client.getRelayItem(id: reference.relayId) {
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
                guard let savedPath else { return false }
                if resolvedMime.lowercased().hasPrefix("image/") {
                    images.append(DesktopMessageImage(url: savedPath, name: reference.name, title: reference.name))
                } else {
                    fileLines.append(DesktopCloudSelfStore.crossDeviceFileReference(name: reference.name, path: savedPath))
                }
            }
        }

        let detailLines = handoff.resolvedMessages
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var body = DesktopToolHumanDetailFormatter.remoteAssistantBody(
            detailLines.isEmpty ? handoff.summary : detailLines.joined(separator: "\n\n"),
            toolName: CrossDeviceToolNames.handoffToDevice
        )
        if !fileLines.isEmpty {
            let filesSection = fileLines.joined(separator: "\n")
            body = body.isEmpty ? filesSection : "\(body)\n\n\(filesSection)"
        }
        if body.isEmpty {
            body = images.isEmpty ? "已在 \(sourceName) 完成处理。" : "已在 \(sourceName) 完成处理，附带截图如下。"
        }

        return await persistRemoteAssistantReply(
            resultID: "handoff:return:\(handoff.id)",
            sourceLabel: sourceName,
            text: body,
            images: images,
            conversationIdHex: targetHex
        )
    }
}
