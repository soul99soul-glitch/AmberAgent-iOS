import Foundation
@preconcurrency import GatewayCore
import UniformTypeIdentifiers

// MARK: - Mac Local Dialogue Bridge (/v2/dialogue/* -> DesktopWorkspace + DesktopAgentTasks)

extension DesktopWorkspace {
    /// Connects a `DesktopMacDialogueCoordinator` to this workspace's local agent runtime.
    func attachMacDialogue(_ coordinator: DesktopMacDialogueCoordinator) {
        macDialogue = coordinator
        coordinator.assistantPreview = { [weak self] workItemId in
            guard let self, let active = dialogueGenerations[workItemId],
                  let last = conversations.first(where: { $0.id == active.conversationID })?.messages.last,
                  last.role == .assistant, !last.text.isEmpty else { return nil }
            return last.text
        }
        coordinator.onStartWorkItem = { [weak self, weak coordinator] item in
            guard let self, let coordinator else { return }
            self.startMacDialogueWorkItem(item, coordinator: coordinator)
        }
        coordinator.onFollowupAccepted = { [weak self, weak coordinator] workItemId in
            guard let self, let coordinator,
                  let id = coordinator.workItem(workItemId)?.localConversationID,
                  let conversation = self.conversations.first(where: { $0.id == id }),
                  let latest = coordinator.pendingFollowups(workItemId: workItemId).last else { return }
            self.dialoguePersonaStatus[id]?.refresh(soul: self.agentSoul, systemPrompt: self.settings.systemPrompt,
                                                   history: conversation.messages, latest: latest.text, isAddition: true)
        }
        coordinator.onStopWorkItem = { [weak self, weak coordinator] workItemId in
            guard let self, let coordinator else { return }
            self.stopMacDialogueWorkItem(workItemId, coordinator: coordinator)
        }
    }

    /// Mirrors unattended approval lifecycle transitions into the active Mac dialogue timeline.
    func handleDialogueApprovalUpdate(conversationID: UUID, approval: DesktopToolApproval?) {
        guard let coordinator = macDialogue,
              let workItemId = dialogueWorkItemByConversation[conversationID] else { return }
        if let approval {
            let meta = DesktopToolRegistry.approvalMetadata(for: approval.name, arguments: approval.arguments)
            let summary = meta.targetSummary ?? approval.name
            let text = meta.requiresLocalApproval
                ? "等待 Mac 本机批准高风险操作（\(meta.riskLevel.rawValue)）：\(summary)"
                : "等待审批（\(meta.riskLevel.rawValue)）：\(summary)"
            coordinator.appendProcessEvent(
                workItemId: workItemId,
                text: text,
                riskLevel: meta.riskLevel.rawValue,
                targetDevice: meta.targetDevice,
                targetSummary: meta.targetSummary,
                diffPreview: meta.diffPreview,
                requiresLocalApproval: meta.requiresLocalApproval
            )
        } else {
            coordinator.appendProcessEvent(workItemId: workItemId, text: "审批已处理，继续在 Mac 端执行…")
        }
    }

    func startMacDialogueWorkItem(_ item: DesktopDialogueWorkItem, coordinator: DesktopMacDialogueCoordinator) {
        let workItemId = item.workItemId
        guard dialogueRunTasks[workItemId] == nil else { return }
        let task = Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            defer { self.dialogueRunTasks[workItemId] = nil }
            await self.executeMacDialogueWorkItem(item, coordinator: coordinator)
        }
        dialogueRunTasks[workItemId] = task
    }

    func stopMacDialogueWorkItem(_ workItemId: String, coordinator: DesktopMacDialogueCoordinator) {
        if let active = dialogueGenerations[workItemId] {
            for waiting in agentTasks.records where waiting.conversationID == active.conversationID && waiting.status == .waiting {
                agentTasks.cancel(waiting.id)
            }
            dialoguePersonaStatus[active.conversationID]?.clear()
            active.run.cancel()
        }
        if let task = dialogueRunTasks[workItemId], dialogueGenerations[workItemId] == nil {
            task.cancel()
        }
        // If no execution task is active yet (or already detached), settle immediately so clients never stall.
        if dialogueRunTasks[workItemId] == nil, dialogueGenerations[workItemId] == nil {
            coordinator.settle(workItemId: workItemId, outcome: "cancelled", text: "任务已停止。")
        }
    }

    private func resolveDialogueConversation(for item: DesktopDialogueWorkItem) -> (id: UUID, isNew: Bool) {
        let remoteKey = item.conversationId ?? item.topicId
        if let existingID = dialogueConversationByRemoteKey[remoteKey],
           summaries.contains(where: { $0.id == existingID }) || conversations.contains(where: { $0.id == existingID }) {
            if conversations.contains(where: { $0.id == existingID }),
               !generatingConversationIDs.contains(existingID),
               !mutatingBranchConversationIDs.contains(existingID),
               !scheduledRunConversationIDs.contains(existingID),
               !dialogueRunConversationIDs.contains(existingID) {
                return (existingID, false)
            }
        }
        var conversation = DesktopConversation()
        conversation.title = "📱 " + Self.shortTaskTitle(from: item.prompt)
        insertLoadedConversation(conversation, atFront: true)
        dialogueConversationByRemoteKey[remoteKey] = conversation.id
        return (conversation.id, true)
    }

    private func executeMacDialogueWorkItem(_ item: DesktopDialogueWorkItem, coordinator: DesktopMacDialogueCoordinator) async {
        let workItemId = item.workItemId
        await waitUntilLoaded()
        guard !isStorageReadOnlyLegacyFallback else {
            coordinator.settle(workItemId: workItemId, outcome: "failed", text: Self.readOnlyMessage)
            return
        }

        let remoteKey = item.conversationId ?? item.topicId
        if dialogueConversationByRemoteKey[remoteKey] == nil {
            dialogueConversationByRemoteKey[remoteKey] = coordinator.lastLocalConversationID(for: remoteKey)
        }
        if let id = dialogueConversationByRemoteKey[remoteKey] {
            await loadConversation(id)?.value
        }
        if Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) {
            coordinator.settle(workItemId: workItemId, outcome: "cancelled", text: "任务已停止。")
            return
        }
        if isManagingBackup {
            coordinator.settle(workItemId: workItemId, outcome: "failed", text: "Mac 端正在执行备份或恢复，本次委派未运行。")
            return
        }
        if item.isDeviceToolTask && !agentTasks.toolsEnabled {
            coordinator.settle(workItemId: workItemId, outcome: "failed",
                               text: "这台 Mac 的工具已关闭。请在 Amber 输入框旁打开「工具」，然后重新发起任务。")
            return
        }

        let resolved = resolveDialogueConversation(for: item)
        let conversationID = resolved.id
        let isNew = resolved.isNew
        let taskTitle = Self.shortTaskTitle(from: item.prompt)
        let runUUID = UUID()
        let startedAt = Date()
        let initialMessageCount = conversations.first(where: { $0.id == conversationID })?.messages.count ?? 0

        dialogueRunConversationIDs.insert(conversationID)
        dialogueWorkItemByConversation[conversationID] = workItemId
        agentTasks.unattendedConversations[conversationID] = taskTitle
        gatewayReporter?.runStarted(
            runID: runUUID,
            conversationID: conversationID,
            taskName: taskTitle,
            parentRunId: item.parentRunId,
            workItemId: workItemId,
            remoteConversationId: item.conversationId
        )

        var succeeded = false
        defer {
            dialoguePersonaStatus.removeValue(forKey: conversationID)?.clear()
            dialogueGenerations[workItemId] = nil
            dialogueRunConversationIDs.remove(conversationID)
            dialogueWorkItemByConversation[conversationID] = nil
            agentTasks.unattendedConversations[conversationID] = nil
            scheduleReturnResultFlushIfIdle(for: conversationID)
            if !dispatchNextPendingRoundtripIfIdle(for: conversationID) {
                dispatchPendingHandoffAutoGreetIfIdle(for: conversationID)
            }
            gatewayReporter?.runFinished(conversationID: conversationID, succeeded: succeeded,
                                         cancelled: coordinator.workItem(workItemId)?.lifecycle == .cancelled)
            drainNextBotDispatch(for: conversationID)
        }

        guard coordinator.markRunStarted(
            workItemId: workItemId,
            localConversationID: conversationID,
            statusText: "Mac 端正在处理…"
        ) else {
            if isNew { removeLoadedConversation(conversationID) }
            coordinator.settle(workItemId: workItemId, outcome: "failed", text: "无法保存运行状态，任务未启动。")
            return
        }

        let request: (DesktopProviderConfiguration, String)
        do {
            request = try requestConfiguration(conversationID: conversationID)
        } catch {
            if isNew { removeLoadedConversation(conversationID) }
            let message = "Mac 端尚未配置可用模型：\(error.localizedDescription)"
            coordinator.settle(workItemId: workItemId, outcome: "failed", text: message)
            return
        }

        // Strict L1-L3 policy: remote delegated work never auto-approves high-risk (L3) operations.
        let policy = DesktopApprovalPolicy(autoApproveOrdinary: agentTasks.autoApprove, autoApproveHighRisk: false,
                                           allowedTools: DesktopToolRegistry.l2ReversibleWriteTools)
        var pending = [(id: item.sourceInputId, text: item.prompt, attachmentCount: item.attachments?.count ?? 0)]
        var continuationInputs: [DesktopDialogueInputRecord] = []
        var lastOutcome: (state: DesktopMessageState, error: String?) = (.complete, nil)
        var finalAssistantText = ""
        var outcomeUnknown = false
        var followupSaveFailed = false

        while !pending.isEmpty {
            if Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) {
                lastOutcome = (.cancelled, nil)
                break
            }
            var userMessages: [DesktopMessage] = []
            do {
                for input in pending {
                    userMessages.append(try await dialogueUserMessage(inputId: input.id, text: input.text,
                        attachmentCount: input.attachmentCount, coordinator: coordinator))
                }
            } catch is CancellationError {
                lastOutcome = (.cancelled, nil)
                break
            } catch {
                lastOutcome = (.failed, "无法构造消息：\(error.localizedDescription)")
                break
            }
            if Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) {
                lastOutcome = (.cancelled, nil)
                break
            }
            guard let convIndex = conversations.firstIndex(where: { $0.id == conversationID }) else {
                lastOutcome = (.failed, "本地会话已删除。")
                break
            }
            let containsAttachments = pending.contains { $0.attachmentCount > 0 }
            pending = []
            conversations[convIndex].messages.append(contentsOf: userMessages)

            let prefixIDs = conversations[convIndex].messages.map(\.id)
            let history = conversations[convIndex].messages
            let reply = DesktopMessage(role: .assistant, text: "", state: .streaming)
            conversations[convIndex].messages.append(reply)
            conversations[convIndex].updatedAt = Date()
            persist(conversations[convIndex])
            if isNew && conversations[convIndex].messages.count <= 2 {
                persistMetadata(conversations[convIndex])
            }
            if containsAttachments {
                await persistence?.value
                if Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) {
                    finishDialogueReply(owner: conversationID, replyID: reply.id, state: .cancelled)
                    lastOutcome = (.cancelled, nil)
                    break
                }
                guard !unsavedConversationIDs.contains(conversationID) else {
                    finishDialogueReply(owner: conversationID, replyID: reply.id, state: .failed)
                    lastOutcome = (.failed, "Mac 无法保存带附件的消息。")
                    break
                }
                coordinator.releaseAttachments(for: item.sourceInputId)
            }

            let run: DesktopGeneration
            do {
                let messages = try requestMessages(history, conversationID: conversationID, configuration: request.0,
                    schedulingAllowed: false, interactiveToolsAllowed: false)
                run = try provider.start(
                    configuration: request.0,
                    apiKey: request.1,
                    messages: messages,
                    responseID: reply.id,
                    context: DesktopRunContext(
                        conversationID: conversationID,
                        toolsEnabled: agentTasks.toolsEnabled,
                        subagentsEnabled: agentTasks.subagentsEnabled,
                        approvalPolicy: policy,
                        isDeviceToolTask: item.isDeviceToolTask,
                        toolRounds: settings.agentToolRoundLimit,
                        runMinutes: settings.agentRunMinutes,
                        taskTitle: history.last(where: { $0.role == .user })?.text,
                        persistTurns: { [weak self] turns in
                            await self?.persistDialogueTurns(turns, owner: conversationID, prefixIDs: prefixIDs,
                                workItemId: workItemId, coordinator: coordinator) ?? false
                        },
                        drainSteer: { [weak self, weak coordinator] in
                            guard let self, let coordinator else { return [] }
                            return await self.drainDialogueFollowupsForEngine(workItemId: workItemId, coordinator: coordinator)
                        },
                        historySnapshot: historySnapshotProvider(for: conversationID)
                    )
                )
            } catch {
                finishDialogueReply(owner: conversationID, replyID: reply.id, state: .failed)
                await persistence?.value
                lastOutcome = (.failed, "Mac 端无法开始执行：\(error.localizedDescription)")
                break
            }

            if !coordinator.consumeFollowups(continuationInputs) {
                followupSaveFailed = true
                run.cancel()
            }
            if let latest = history.last {
                let status = makePersonaStatus(configuration: request.0, apiKey: request.1)
                dialoguePersonaStatus[conversationID] = status
                status?.refresh(soul: agentSoul, systemPrompt: settings.systemPrompt, history: Array(history.dropLast()),
                                latest: latest.text, isAddition: !continuationInputs.isEmpty)
            }
            dialogueGenerations[workItemId] = (run, conversationID, startedAt)
            if Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) {
                run.cancel()
            }

            lastOutcome = await withTaskCancellationHandler {
                await consumeDialogueRun(
                    run,
                    workItemId: workItemId,
                    owner: conversationID,
                    prefixIDs: prefixIDs,
                    replyID: reply.id,
                    coordinator: coordinator
                )
            } onCancel: {
                run.cancel()
            }
            dialoguePersonaStatus.removeValue(forKey: conversationID)?.clear()
            outcomeUnknown = run.hasUnknownToolOutcome
            dialogueGenerations[workItemId] = nil
            await persistence?.value

            if let text = conversations.first(where: { $0.id == conversationID })?
                .messages.last(where: { $0.role == .assistant })?.text
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                finalAssistantText = text
            }

            guard lastOutcome.state == .complete, !Task.isCancelled, !coordinator.isStoppingOrTerminal(workItemId) else {
                break
            }
            // If follow-ups arrived while streaming a plain-text turn (or after the final tool round),
            // consume them truthfully and run a continuation turn.
            let remaining = coordinator.pendingFollowups(workItemId: workItemId)
            if !remaining.isEmpty {
                continuationInputs = remaining
                pending = remaining.map { ($0.id, $0.text, $0.attachments?.count ?? 0) }
            }
        }

        let sources = gatewayReporter?.sources(forConversation: conversationID) ?? (refs: [], paths: [])
        if outcomeUnknown || followupSaveFailed {
            coordinator.settle(workItemId: workItemId, outcome: "failed",
                               text: outcomeUnknown ? "工具执行结果需要在 Mac 上核对。" : "补充指令未能保存，请核对本次执行。",
                               outcomeUnknown: true, sourceRefs: sources.refs, sourcePaths: sources.paths)
        } else if lastOutcome.state == .cancelled || coordinator.isStopping(workItemId) || Task.isCancelled {
            coordinator.settle(
                workItemId: workItemId,
                outcome: "cancelled",
                text: "任务已停止。",
                sourceRefs: sources.refs,
                sourcePaths: sources.paths
            )
        } else if lastOutcome.state == .complete {
            succeeded = true
            let outputArtifacts = await collectMacTaskOutputArtifacts(
                conversationID: conversationID,
                since: startedAt,
                initialMessageCount: initialMessageCount
            )
            coordinator.settle(
                workItemId: workItemId,
                outcome: "completed",
                text: finalAssistantText.isEmpty ? "任务已完成。" : finalAssistantText,
                sourceRefs: sources.refs,
                sourcePaths: sources.paths,
                artifacts: outputArtifacts
            )
        } else {
            let reason = lastOutcome.error ?? "Mac 端执行未完成。"
            coordinator.settle(
                workItemId: workItemId,
                outcome: "failed",
                text: reason,
                sourceRefs: sources.refs,
                sourcePaths: sources.paths
            )
        }
    }

    private func collectMacTaskOutputArtifacts(
        conversationID: UUID,
        since startedAt: Date,
        initialMessageCount: Int
    ) async -> [DesktopMacTaskOutputArtifact] {
        var collected: [DesktopMacTaskOutputArtifact] = []
        var seenNames = Set<String>()

        if let listing = try? await files.listing(conversationID: conversationID) {
            let createdOrUpdated = listing.files
                .filter { $0.byteCount > 0 && $0.byteCount <= DesktopDeviceToolExecutor.maxRelayArtifactBytes && $0.modifiedAt.timeIntervalSince(startedAt) >= -1.0 }
                .sorted { $0.modifiedAt.timeIntervalSince($1.modifiedAt) > 0 }
            for entry in createdOrUpdated.prefix(6) {
                guard let data = try? await files.read(conversationID: conversationID, path: entry.id),
                      !data.isEmpty, data.count <= DesktopDeviceToolExecutor.maxRelayArtifactBytes else { continue }
                let ext = URL(fileURLWithPath: entry.name).pathExtension
                let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
                if seenNames.insert(entry.name).inserted {
                    collected.append(DesktopMacTaskOutputArtifact(name: entry.name, mimeType: mime, data: data))
                }
            }
        }

        if collected.count < 6, let conv = conversations.first(where: { $0.id == conversationID }) {
            for message in conv.messages.dropFirst(min(initialMessageCount, conv.messages.count)) where message.role == .assistant {
                for image in message.images {
                    guard collected.count < 6 else { break }
                    if let file = CrossDeviceHandoffFile(dataURL: image.url, name: image.displayTitle),
                       seenNames.insert(file.name).inserted {
                        collected.append(DesktopMacTaskOutputArtifact(name: file.name, mimeType: file.mimeType, data: file.data))
                    }
                }
            }
        }
        return collected
    }

    private func drainDialogueFollowupsForEngine(
        workItemId: String,
        coordinator: DesktopMacDialogueCoordinator
    ) async -> [DesktopMessage] {
        let pending = coordinator.pendingFollowups(workItemId: workItemId)
        guard !pending.isEmpty else { return [] }
        var messages: [DesktopMessage] = []
        for input in pending {
            guard !Task.isCancelled, !coordinator.isStoppingOrTerminal(workItemId),
                  let message = try? await dialogueUserMessage(inputId: input.id, text: input.text,
                      attachmentCount: input.attachments?.count ?? 0, coordinator: coordinator) else { break }
            messages.append(message)
        }
        return Task.isCancelled || coordinator.isStoppingOrTerminal(workItemId) ? [] : messages
    }

    private func dialogueUserMessage(inputId: String, text: String, attachmentCount: Int,
                                     coordinator: DesktopMacDialogueCoordinator) async throws -> DesktopMessage {
        let payloads = try coordinator.attachmentInputs(for: inputId, count: attachmentCount)
        var attachments: [DesktopMessageAttachment] = []
        var captions: [String] = []
        for payload in payloads {
            let name = payload.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                ?? "附件"
            if let caption = payload.caption, !caption.isEmpty {
                captions.append("\n[\(name)] \(caption)\n")
            }
            let data = payload.dataBase64.flatMap { Data(base64Encoded: $0) }
                ?? payload.text.map { Data($0.utf8) }
            guard let data else { throw DesktopRuntimeError.message("附件内容不可用，请重新发送。") }
            let mime = payload.mimeType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
            let document = try await DesktopDocumentImport.readAttachment(data, name: name, mimeType: mime)
            attachments.append(DesktopMessageAttachment(document))
        }
        attachments.append(contentsOf: captions.map { .inlineText($0) })
        guard let id = UUID(uuidString: inputId) else { throw DesktopDialogueError.invalidRequest }
        return try provider.userMessage(id: id, text: text, attachments: attachments)
    }

    private func consumeDialogueRun(
        _ run: DesktopGeneration,
        workItemId: String,
        owner: UUID,
        prefixIDs: [UUID],
        replyID: UUID,
        coordinator: DesktopMacDialogueCoordinator
    ) async -> (state: DesktopMessageState, error: String?) {
        var assistantID: UUID? = replyID
        var lastCheckpoint = Date()
        var lastReportedTool: String?
        var reportedStreaming = false
        var result: (state: DesktopMessageState, error: String?)?

        func applyEvents(_ events: [DesktopProviderEvent]) {
            guard result == nil else { return }
            for event in events {
                guard let index = conversations.firstIndex(where: { $0.id == owner }) else {
                    result = (.failed, "本地会话已删除。")
                    return
                }
                switch event {
                case .snapshot(let text, let reasoning, let canonicalJSON, let unsupportedPartCount, let tools):
                    dialoguePersonaStatus[owner]?.received(text: text, tools: tools)
                    if let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == assistantID }) {
                        conversations[index].messages[messageIndex].text = text
                        conversations[index].messages[messageIndex].reasoning = reasoning
                        conversations[index].messages[messageIndex].canonicalJSON = canonicalJSON
                        conversations[index].messages[messageIndex].unsupportedPartCount = unsupportedPartCount
                        if conversations[index].messages[messageIndex].tools != tools {
                            conversations[index].messages[messageIndex].tools = tools
                        }
                    }
                    if let activeTool = tools.last?.name, !activeTool.isEmpty, activeTool != lastReportedTool {
                        lastReportedTool = activeTool
                        coordinator.coalesceProgressEvent(workItemId: workItemId, text: "Mac 端正在调用工具：\(activeTool)")
                    } else if !reportedStreaming, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        reportedStreaming = true
                        coordinator.coalesceProgressEvent(workItemId: workItemId, text: "Mac 端正在生成回复…")
                    }
                case .transcript(let turns):
                    guard !turns.isEmpty, replaceDialogueSuffix(turns, owner: owner, prefixIDs: prefixIDs) else { continue }
                    if let reply = turns.last(where: { $0.role == .assistant }) {
                        dialoguePersonaStatus[owner]?.received(text: reply.text, tools: reply.tools)
                    }
                    assistantID = turns.last?.role == .assistant ? turns.last?.id : nil
                    if let activeTool = turns.last?.tools.last?.name, !activeTool.isEmpty, activeTool != lastReportedTool {
                        lastReportedTool = activeTool
                        coordinator.coalesceProgressEvent(workItemId: workItemId, text: "Mac 端正在调用工具：\(activeTool)")
                    }
                case .complete:
                    result = (.complete, nil)
                case .cancelled:
                    result = (.cancelled, nil)
                case .failed(let message):
                    result = (.failed, message)
                    recordError(message, owner: owner)
                }
                if result != nil { break }
            }
            if let result {
                finishDialogueReply(owner: owner, replyID: assistantID, state: result.state)
            } else if Date().timeIntervalSince(lastCheckpoint) >= 2.5,
                      let value = conversations.first(where: { $0.id == owner }) {
                lastCheckpoint = Date()
                persist(value, streamingCheckpoint: true)
            }
        }

        for await _ in run.signals {
            applyEvents(run.drain())
            if result != nil { break }
        }
        applyEvents(run.drain())
        if let result { return result }
        finishDialogueReply(owner: owner, replyID: assistantID, state: .failed)
        return (.failed, "运行意外结束。")
    }

    @discardableResult
    private func replaceDialogueSuffix(_ turns: [DesktopMessage], owner: UUID, prefixIDs: [UUID]) -> Bool {
        guard let index = conversations.firstIndex(where: { $0.id == owner }) else { return false }
        let prefix = Array(conversations[index].messages.prefix(prefixIDs.count))
        guard prefix.map(\.id) == prefixIDs else { return false }
        conversations[index].messages = prefix + turns
        return true
    }

    private func finishDialogueReply(owner: UUID, replyID: UUID?, state: DesktopMessageState) {
        guard let index = conversations.firstIndex(where: { $0.id == owner }) else { return }
        if let replyID, let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == replyID }) {
            conversations[index].messages[messageIndex].state = state
        }
        conversations[index].updatedAt = Date()
        persist(conversations[index])
    }

    private func persistDialogueTurns(_ turns: [DesktopMessage], owner: UUID, prefixIDs: [UUID],
                                      workItemId: String, coordinator: DesktopMacDialogueCoordinator) async -> Bool {
        guard dialogueRunConversationIDs.contains(owner), replaceDialogueSuffix(turns, owner: owner, prefixIDs: prefixIDs),
              let value = conversations.first(where: { $0.id == owner }) else { return false }
        persist(value)
        let writer = persistence
        await writer?.value
        guard dialogueRunConversationIDs.contains(owner),
              conversations.contains(where: { $0.id == owner }),
              !unsavedConversationIDs.contains(owner) else { return false }
        let userIDs = Set(turns.filter { $0.role == .user }.map { $0.id.uuidString.lowercased() })
        let accepted = coordinator.pendingFollowups(workItemId: workItemId).filter { userIDs.contains($0.id) }
        guard !accepted.isEmpty else { return true }
        guard coordinator.consumeFollowups(accepted) else { return false }
        coordinator.appendProcessEvent(workItemId: workItemId, text: "已吸收新的补充要求，继续在 Mac 端执行…")
        return true
    }
}
