import Foundation
import CryptoKit
import Observation
import OSLog
import SwiftUI
@preconcurrency import Shared

extension ChatViewModel {
    func rejectMessageMutationIfNeeded(in state: ChatConversationRunState? = nil) -> Bool {
        guard let store = conversationStore, let id = (state ?? currentRun.state).conversationId,
              store.isMessageMutationInProgress(for: id) else { return false }
        if isCurrentConversation(id) { configurationError = IOSConversationStore.messageMutationPendingMessage }
        return true
    }

    private func clearMessageMutationPendingErrorIfNeeded(for conversationId: KotlinUuid) {
        guard isCurrentConversation(conversationId),
              configurationError == IOSConversationStore.messageMutationPendingMessage,
              conversationStore?.isMessageMutationInProgress(for: conversationId) != true else {
            return
        }
        configurationError = nil
    }

    /// - Parameter startsGenerationAfterInsertion: composer 发送传 true：生成在用户消息
    ///   入场动画落位后才启动（见 `DeferredGenerationStart`）。其他调用方需要同步拿到 run。
    @discardableResult
    func sendMessage(startsGenerationAfterInsertion: Bool = false, fromRing: Bool = false) -> Bool {
        // 两处 composer 发送入口（ChatView.swift）都经过这里，且是同一事件帧内的
        // 第一行代码，用它做 tap-to-send 起点比按 startsGenerationAfterInsertion
        // 二次分支更简单，覆盖的非 composer 调用方（AppShell 全局发送）本就极少。
        ChatPerfTrace.event("SendTap")
        guard !rejectMessageMutationIfNeeded() else { return false }
        startDeferredGenerationNow()
        guard conversationStore?.isImportingConversationDocuments != true else {
            configurationError = "正在恢复会话，请等待完成后再发送。"
            return false
        }
        let submission = composerPayload(inputText)
        let text = submission.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let continuation: IOSIntelligentUISubmission?
        do { continuation = try intelligentUIContinuation(for: text) }
        catch {
            configurationError = error.localizedDescription
            return false
        }
        let prompt = continuation?.prompt(request: text) ?? text
        let metadata: [String: Kotlinx_serialization_jsonJsonElement]?
        do { metadata = try continuation?.metadata }
        catch {
            configurationError = error.localizedDescription
            return false
        }
        let hasImages = !pendingImages.isEmpty
        let hasMedia = !pendingMedia.isEmpty
        if let blockReason = composerSendBlockReason(for: inputText) {
            if case .configuration(let issue) = blockReason {
                configurationError = issue.message
            }
            return false
        }
        if isGenerationActive {
            if let selected = selectedFollowupRunId,
               currentRun.slot(forRunId: selected)?.isActiveOrQueued != true {
                configurationError = "所选任务已结束，请重新选择任务或发送为新需求。"
                return false
            }
            if hasMedia {
                selectedFileContextError = "生成进行中暂不支持中途插话附带音视频，请等本轮完成后发送。"
                return false
            }
            if hasImages, pendingImages.count > Self.maxImagesPerMessage {
                selectedFileContextError = "一次最多发送 \(Self.maxImagesPerMessage) 张图片"
                return false
            }
            let previous = pendingSelectedFilePreview
            pendingSelectedFilePreview = submission.file
            if sendLiveInterjection(text: prompt) { return true }
            pendingSelectedFilePreview = previous
            return false
        }
        // 空闲发送：双层能力+协议门控 & 混合附件 AND 校验（合同 §2.2）：
        // ready→直接发；fallback→图片走视觉模型兜底（音视频已通过校验）；blocked→整条拦截、保留草稿与全部附件。
        if hasImages || hasMedia {
            switch imageAttachmentState {
            case .blocked(let reason):
                selectedFileContextError = reason
                return false
            case .fallback:
                configurationError = nil
                pendingSelectedFilePreview = submission.file
                startVisionFallbackAndSend(text: prompt, images: pendingImages, media: pendingMedia, metadata: metadata)
                return true
            case .ready, .none:
                break
            }
        }
        configurationError = nil
        pendingSelectedFilePreview = submission.file
        sendUserMessage(
            text: prompt,
            images: pendingImages,
            media: pendingMedia,
            metadata: metadata,
            startsGenerationAfterInsertion: startsGenerationAfterInsertion, voiceInput: fromRing
        )
        return true
    }

    /// Sends an explicit Action Inbox suggestion independently of the composer draft.
    func sendInboxSuggestion(_ text: String, fromRing: Bool = false) -> Bool {
        guard !rejectMessageMutationIfNeeded(),
              conversationStore?.isImportingConversationDocuments != true,
              !isGenerationActive, !isLoading,
              composerSendBlockReason(for: text) == nil else { return false }
        sendUserMessage(text: text, images: [], voiceInput: fromRing, consumesComposer: false)
        return true
    }

    func sendCrossDeviceFileToAgent(_ file: SelectedDocumentReadResult, workspacePath: String) -> Bool {
        sendInboxSuggestion(Self.promptText(userText: "请处理这个文件。原始文件位于工作区：\(workspacePath)",
            selectedFilePreview: file))
    }

    /// Sends a committed voice-call utterance directly through the active conversation's
    /// real Agent pipeline without touching or clearing any text composer draft.
    func sendVoiceCallMessage(_ text: String, delegationItemId: String? = nil, voiceCallId: String? = nil, visibleMessageID: String? = nil) -> ChatAsyncTaskSlot? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !rejectMessageMutationIfNeeded(),
              conversationStore?.isImportingConversationDocuments != true else {
            return nil
        }
        startDeferredGenerationNow()
        if let blockReason = composerSendBlockReason(for: trimmed) {
            if case .configuration(let issue) = blockReason {
                configurationError = issue.message
            }
            return nil
        }
        if delegationItemId == nil && isGenerationActive {
            cancelGeneration()
        }
        configurationError = nil
        let metadata = delegationItemId.map { ChatVoiceDelegationMetadata.makeMetadata(delegationItemId: $0) }
            ?? voiceCallId.map(ChatVoiceCallMetadata.makeTranscriptMetadata(callId:))
        let (digest, conversationId, messageId) = visibleMessageID.map { (chatInputDigest(for: trimmed), currentConversationId, $0) } ?? appendUserMessage(
            text: trimmed,
            images: [],
            metadata: metadata,
            consumesComposer: false
        )
        if autoGenerateResponses {
            generateResponse(
                inputDigest: digest,
                conversationId: conversationId,
                phoneControlUserInitiated: true,
                anchorUserMessageId: messageId,
                personaMessage: trimmed,
                voiceCallId: delegationItemId == nil ? voiceCallId : nil,
                // Typed in-call messages already have a visible user bubble.
                voiceInput: delegationItemId == nil && visibleMessageID == nil
            )
        }
        return currentRun.orderedSlots.last { $0.anchorUserMessageId == messageId }
    }

    /// Sends one or more images captured during an active voice call directly into the main
    /// chat timeline without hanging up the call or disturbing the text composer draft.
    func sendVoiceCallImages(
        _ images: [PendingChatImage],
        text: String,
        onResponseStarting: @escaping (ChatAsyncTaskSlot?, String?) -> Void
    ) -> String? {
        guard !rejectMessageMutationIfNeeded(),
              conversationStore?.isImportingConversationDocuments != true else {
            return "当前会话正在保存或恢复，请稍后再发图。"
        }
        startDeferredGenerationNow()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveText = trimmed.isEmpty ? "帮我看看这张图" : trimmed
        guard !isRecognizingImages, !hasPendingUserGate else { return "请先处理当前的看图或确认请求。" }
        if let blockReason = composerSendBlockReason(for: effectiveText) {
            if case .configuration(let issue) = blockReason {
                return issue.message
            }
            return "当前会话暂无法发送图片。"
        }
        if autoGenerateResponses {
            switch imageAttachmentState(forImageCount: images.count) {
            case .blocked(let reason):
                return reason
            case .fallback:
                guard !isGenerationActive else { return "当前任务仍在进行，请稍后再发图。" }
                startVisionFallbackAndSend(text: effectiveText, images: images, consumesComposer: false,
                                           onResponseStarting: onResponseStarting)
                return nil
            case .ready, .none:
                break
            }
        }
        configurationError = nil
        let (digest, conversationId, messageId) = appendUserMessage(
            text: effectiveText,
            images: images,
            metadata: nil,
            consumesComposer: false
        )
        if autoGenerateResponses {
            generateResponse(
                inputDigest: digest,
                conversationId: conversationId,
                phoneControlUserInitiated: true,
                anchorUserMessageId: messageId,
                allowsConcurrentBackgroundJob: true,
                personaMessage: effectiveText
            )
        }
        let slot = currentRun.orderedSlots.last { $0.anchorUserMessageId == messageId }
        if autoGenerateResponses, slot == nil { return "图片已发送，但分析暂未启动，请稍后重试。" }
        onResponseStarting(slot, nil)
        return nil
    }

    /// Appends a completed realtime voice-call transcript turn (user or assistant)
    /// into conversation storage without starting a new text generation.
    /// When `voiceCallId` is provided, the transcript is tagged with call metadata so it stays
    /// hidden from the main timeline, feeds subsequent model context, and opens in the call card.
    @discardableResult
    func appendRealtimeVoiceTranscriptMessage(
        role: MessageRole,
        text: String,
        voiceCallId: String? = nil,
        in conversation: ChatConversationRunState? = nil
    ) -> String? {
        let owner = conversation ?? currentRun.state
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !rejectMessageMutationIfNeeded(in: owner),
              conversationStore?.isImportingConversationDocuments != true else {
            return nil
        }
        let now = chatNowLocalDateTime()
        let normalizedCallId = voiceCallId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let textPart: UIMessagePart.Text
        if let normalizedCallId, !normalizedCallId.isEmpty {
            textPart = IosToolOutputJsonBridge.shared.textPart(
                text: trimmed,
                metadata: ChatVoiceCallMetadata.makeTranscriptMetadata(callId: normalizedCallId)
            )
        } else {
            textPart = UIMessagePart.Text(text: trimmed, metadata: nil)
        }
        let message = UIMessage(
            id: KotlinUuid.companion.random(),
            role: role,
            parts: [textPart],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let messageId = ChatMessageProjector.messageId(for: message)
        owner.messages.append(message)
        if isCurrentConversation(owner.conversationId), normalizedCallId?.isEmpty != false {
            bumpMessageRevision(reason: role == .user ? .userAppend : .assistantStreamClosed)
        }
        Task { @MainActor [weak self] in
            _ = await self?.persistMessages(state: owner)
        }
        return messageId
    }

    /// Publish the visible result only after the conversation owner accepts the write.
    /// The tool ledger can replay this receipt without running the tool again.
    @discardableResult
    func appendVisibleVoiceCallMessage(
        content: String,
        title: String? = nil,
        voiceCallId: String? = nil,
        in conversation: ChatConversationRunState? = nil
    ) async -> String? {
        let owner = conversation ?? currentRun.state
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty,
              !rejectMessageMutationIfNeeded(in: owner),
              conversationStore?.isImportingConversationDocuments != true else {
            return nil
        }
        let fullText = VoiceSendToChatRequest(content: trimmedContent, title: title).formattedMessageText
        let now = chatNowLocalDateTime()
        let normalizedCallId = voiceCallId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let textPart: UIMessagePart.Text
        if let normalizedCallId, !normalizedCallId.isEmpty {
            textPart = IosToolOutputJsonBridge.shared.textPart(
                text: fullText,
                metadata: ChatVoiceCallMetadata.makeVisibleResultMetadata(callId: normalizedCallId)
            )
        } else {
            textPart = UIMessagePart.Text(text: fullText, metadata: nil)
        }
        let message = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [textPart],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        if conversationStore != nil {
            guard owner.conversationId != nil, await persistMessages(state: owner, appending: [message]) else { return nil }
        } else {
            owner.messages.append(message)
            if isCurrentConversation(owner.conversationId) { bumpMessageRevision(reason: .toolResultAppended) }
        }
        return ChatMessageProjector.messageId(for: message)
    }

    /// Updates a previously flushed realtime voice transcript in-place (e.g. when partial user
    /// speech was flushed on delegation start and final transcript arrives at `turn.done`).
    func updateRealtimeVoiceTranscriptMessage(
        id messageId: String, text: String, in conversation: ChatConversationRunState? = nil
    ) {
        let owner = conversation ?? currentRun.state
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !rejectMessageMutationIfNeeded(in: owner),
              conversationStore?.isImportingConversationDocuments != true,
              let index = owner.messages.lastIndex(where: { ChatMessageProjector.messageId(for: $0) == messageId }) else {
            return
        }
        let existing = owner.messages[index]
        let existingTextPart = existing.parts.first as? UIMessagePart.Text
        let existingText = existing.parts
            .compactMap { ($0 as? UIMessagePart.Text)?.text }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard existingText != trimmed else { return }
        let updatedTextPart: UIMessagePart.Text
        if let existingMetadata = existingTextPart?.metadata {
            updatedTextPart = IosToolOutputJsonBridge.shared.textPart(
                text: trimmed,
                metadata: existingMetadata
            )
        } else {
            updatedTextPart = UIMessagePart.Text(text: trimmed, metadata: nil)
        }
        owner.messages[index] = UIMessage(
            id: existing.id,
            role: existing.role,
            parts: [updatedTextPart],
            annotations: existing.annotations,
            createdAt: existing.createdAt,
            finishedAt: chatNowLocalDateTime(),
            modelId: existing.modelId,
            usage: existing.usage,
            translation: existing.translation
        )
        if isCurrentConversation(owner.conversationId), !ChatMessageProjector.isVoiceCallTranscript(owner.messages[index]) {
            bumpMessageRevision(reason: existing.role == .user ? .userAppend : .assistantStreamClosed)
        }
        Task { @MainActor [weak self] in
            _ = await self?.persistMessages(state: owner)
        }
    }

    /// Appends a call-end summary card (`📞 语音通话 · 03:18`) with duration, turn count,
    /// and a 2-line local preview into the current conversation timeline.
    @discardableResult
    func appendVoiceCallSummaryMarker(
        durationSeconds: Int,
        turnCount: Int,
        voiceCallId: String? = nil,
        digestAvailable: Bool = false,
        digestEnabled: Bool = true,
        attemptID: UUID? = nil,
        in conversation: ChatConversationRunState? = nil
    ) -> (messageId: String, callId: String, persistence: Task<Bool, Never>)? {
        let owner = conversation ?? currentRun.state
        guard turnCount > 0 else { return nil }
        let summaryText = VoiceCallSummaryFormatter.timelineSummaryText(durationSeconds: durationSeconds)
        let trimmedCallId = voiceCallId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCallId = trimmedCallId.isEmpty ? UUID().uuidString.lowercased() : trimmedCallId
        let entries = ChatVoiceCallMetadata.transcriptEntries(forCallId: resolvedCallId, in: owner.messages)
        let userEntryCount = entries.filter(\.isUser).count
        let resolvedTurnCount = max(turnCount, userEntryCount > 0 ? userEntryCount : (entries.isEmpty ? 0 : 1))
        let previewLines = ChatVoiceCallMetadata.buildPreviewLines(from: entries)
        var minutes = digestEnabled ? VoiceCallMinutes.initial(entries, available: digestAvailable) : .init(digestStatus: .idle)
        if minutes.digestStatus == .generating { minutes.generationOwner = attemptID }
        let metadata = ChatVoiceCallMetadata.makeSummaryCardMetadata(
            callId: resolvedCallId,
            durationSeconds: durationSeconds,
            turnCount: resolvedTurnCount,
            previewLines: previewLines,
            minutes: minutes
        )
        let now = chatNowLocalDateTime()
        let summaryMessage = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [IosToolOutputJsonBridge.shared.textPart(text: summaryText, metadata: metadata)],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let messageId = ChatMessageProjector.messageId(for: summaryMessage)
        owner.messages.append(summaryMessage)
        if isCurrentConversation(owner.conversationId) { bumpMessageRevision(reason: .assistantStreamClosed) }
        let persistence = Task { @MainActor [weak self] in
            guard let self, await self.persistMessages(state: owner) else { return false }
            if !entries.isEmpty {
                self.wakeScheduler.pluginEvent("voice_call.ended", metadata: [
                    "callId": resolvedCallId, "durationSec": durationSeconds, "turnCount": resolvedTurnCount
                ], conversationId: owner.conversationId?.toHexDashString())
            }
            return true
        }
        return (messageId, resolvedCallId, persistence)
    }

    func retryVoiceMinutes(_ callId: String) {
        let owner = currentRun.state
        guard let attempt = VoiceMinutesAttempt(callId) else { return }
        Task { @MainActor in
            defer { finishVoiceMinutes(attempt, in: owner) }
            guard !rejectMessageMutationIfNeeded(in: owner),
                  conversationStore?.isImportingConversationDocuments != true,
                  let marker = owner.messages.last(where: { ChatVoiceCallMetadata.summaryCard(for: $0)?.callId == callId }),
                  let card = ChatVoiceCallMetadata.summaryCard(for: marker),
                  card.minutes.digestStatus != .generating else { return }
            let id = ChatMessageProjector.messageId(for: marker)
            guard await updateVoiceCallSummaryMarker(messageId: id, callId: callId,
                minutes: card.minutes.generating(attempt.id), in: owner), !Task.isCancelled else { return }
            let stored: [UIMessage]?
            if let uuid = owner.conversationId { stored = try? await conversationStore?.messagesForExport(for: uuid) }
            else { stored = nil }
            let messages = VoiceCallPostCallDigestCoordinator.mergeTranscriptMessages(persisted: stored, live: owner.messages)
            let entries = ChatVoiceCallMetadata.transcriptEntries(forCallId: callId, in: messages)
            _ = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
                callId: callId, summaryMessageId: id, entries: entries, durationSeconds: card.durationSeconds,
                conversationId: owner.conversationId?.toHexDashString(), conversation: owner, viewModel: self,
                sharedSettings: sharedSettings, manual: true, auxSummarizer: entries.isEmpty ? nil : voiceSummarizer(for: owner.conversationId))
        }
    }

    // A rejected write or interrupted task must not leave the visible card spinning.
    func finishVoiceMinutes(_ attempt: VoiceMinutesAttempt, in owner: ChatConversationRunState) {
        defer { attempt.finish() }
        guard let index = owner.messages.lastIndex(where: {
            ChatVoiceCallMetadata.summaryCard(for: $0)?.callId == attempt.callID
        }), let card = ChatVoiceCallMetadata.summaryCard(for: owner.messages[index]),
           card.minutes.generationOwner == attempt.id else { return }
        replaceVoiceMarker(at: index, in: owner, card: card, minutes: card.minutes.recovered)
    }

    @discardableResult
    func updateVoiceCallSummaryMarker(
        messageId: String, callId: String, minutes: VoiceCallMinutes,
        extractedTodos: [String] = [], extractedMemories: [String] = [],
        in owner: ChatConversationRunState
    ) async -> Bool {
        guard !rejectMessageMutationIfNeeded(in: owner),
              conversationStore?.isImportingConversationDocuments != true,
              let index = owner.messages.lastIndex(where: { ChatMessageProjector.messageId(for: $0) == messageId }),
              let card = ChatVoiceCallMetadata.summaryCard(for: owner.messages[index]),
              card.callId == callId else { return false }
        let resolved = minutes.digestStatus == .failed ? card.minutes.recovered : minutes
        let updated = replaceVoiceMarker(at: index, in: owner, card: card, minutes: resolved,
                                         extractedTodos: extractedTodos, extractedMemories: extractedMemories)
        guard let store = conversationStore, let conversationId = owner.conversationId else { return true }
        guard await store.replaceBackgroundMessage(updated, in: conversationId) else {
            if owner.messages.indices.contains(index), owner.messages[index] === updated {
                replaceVoiceMarker(at: index, in: owner, card: card, minutes: card.minutes.recovered)
            }
            return false
        }
        return true
    }

    @discardableResult
    private func replaceVoiceMarker(at index: Int, in owner: ChatConversationRunState,
                                    card existingCard: VoiceCallSummaryCardModel, minutes: VoiceCallMinutes,
                                    extractedTodos: [String] = [], extractedMemories: [String] = []) -> UIMessage {
        let existing = owner.messages[index]
        let summaryText = existing.parts
            .compactMap { ($0 as? UIMessagePart.Text)?.text }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = ChatVoiceCallMetadata.makeSummaryCardMetadata(
            callId: existingCard.callId,
            durationSeconds: existingCard.durationSeconds,
            turnCount: existingCard.turnCount,
            previewLines: existingCard.previewLines,
            minutes: minutes,
            summaryPoints: minutes.keyPoints,
            extractedTodos: extractedTodos.isEmpty ? existingCard.extractedTodos : extractedTodos,
            extractedMemories: extractedMemories.isEmpty ? existingCard.extractedMemories : extractedMemories
        )
        let updated = UIMessage(
            id: existing.id,
            role: existing.role,
            parts: [IosToolOutputJsonBridge.shared.textPart(
                text: summaryText.isEmpty ? VoiceCallSummaryFormatter.timelineSummaryText(durationSeconds: existingCard.durationSeconds) : summaryText,
                metadata: metadata
            )],
            annotations: existing.annotations,
            createdAt: existing.createdAt,
            finishedAt: existing.finishedAt,
            modelId: existing.modelId,
            usage: existing.usage,
            translation: existing.translation
        )
        owner.messages[index] = updated
        if isCurrentConversation(owner.conversationId) { bumpMessageRevision(reason: .assistantStreamClosed) }
        return updated
    }

    /// A task can start as a running card and finish as attributed prose in the same row.
    private static func crossDeviceMessageIndex(in messages: [UIMessage], key: String, isCard: Bool) -> Int? {
        let sharedResult = key.hasPrefix("device-call:") || key.hasPrefix("result:") || key.hasPrefix("handoff:return:")
        func lookup(_ candidate: String) -> Int? {
            messages.lastIndex { message in
                if isCard || sharedResult, ChatCrossDeviceCardMetadata.card(for: message)?.cardId == candidate {
                    return true
                }
                return (!isCard || sharedResult) && ChatCrossDeviceAttributionMetadata.dedupeKey(for: message) == candidate
            }
        }
        return lookup(key) ?? UnifiedDelegationResultKey.legacyKey(for: key).flatMap(lookup)
    }

    /// Inserts or updates a persisted §4 `crossDeviceCard` message in the current or specified conversation.
    /// Card text is written in human- and Agent-readable form so local Agent turns after restart can read it directly.
    @discardableResult
    func appendOrUpdateCrossDeviceCard(
        _ card: CrossDeviceCard,
        targetConversationIdHex: String? = nil
    ) async -> Bool {
        func initialCardMessage() -> UIMessage {
            if card.status == .running && (card.cardId.hasPrefix("device-call:") || card.cardId.hasPrefix("handoff:return:")) {
                return ChatCrossDeviceCardMetadata.makeMessage(for: card, id: IOSChatSync.stableID("collab-card:\(card.cardId)"))
            }
            return ChatCrossDeviceCardMetadata.makeMessage(for: card)
        }
        let pendingApproval = card.kind == .approval && card.status == .pending
        let original = currentRun.state
        let normalizedTarget = targetConversationIdHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var targetUUID = normalizedTarget.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) }
        if pendingApproval {
            var existingOwner = pendingApprovalCardOwners[card.cardId]
            if existingOwner == nil,
               let persisted = CrossDeviceInboxCardHistory.approvalCardOwner(card.cardId, defaults: settingsStore.defaults),
               let persistedUUID = KotlinUuid.companion.parseOrNull(uuidString: persisted) {
                if persistedUUID == original.conversationId || runRegistry.run(for: persistedUUID) != nil {
                    existingOwner = persistedUUID
                } else {
                    guard let exists = try? await conversationStore?.conversationExistsOrThrow(id: persistedUUID) else { return false }
                    if exists {
                        existingOwner = persistedUUID
                    } else {
                        CrossDeviceInboxCardHistory.removeApprovalCardOwner(card.cardId, defaults: settingsStore.defaults)
                    }
                }
            }
            // A foreign conversation can be absent locally. Never redirect a failed load or write.
            if existingOwner == nil, let target = targetUUID, target != original.conversationId, runRegistry.run(for: target) == nil {
                guard let exists = try? await conversationStore?.conversationExistsOrThrow(id: target) else { return false }
                if !exists { targetUUID = nil }
            }
            guard !Task.isCancelled, let owner = existingOwner ?? targetUUID else { return false }
            pendingApprovalCardOwners[card.cardId] = owner
            targetUUID = owner
        }
        let liveOwner = (!pendingApproval && normalizedTarget == nil) || (targetUUID != nil && targetUUID == currentConversationId)
            ? currentRun.state : targetUUID.flatMap { runRegistry.run(for: $0)?.state }
        if let owner = liveOwner {
            guard let ownerId = owner.conversationId else { return false }
            if let existingIndex = Self.crossDeviceMessageIndex(in: owner.messages, key: card.cardId, isCard: true) {
                if card.status == .running, ChatCrossDeviceCardMetadata.card(for: owner.messages[existingIndex])?.status != .running {
                    return true
                }
                let existingId = owner.messages[existingIndex].id
                owner.messages[existingIndex] = ChatCrossDeviceCardMetadata.makeMessage(for: card, id: existingId)
            } else {
                owner.messages.append(initialCardMessage())
            }
            if isCurrentConversation(ownerId) {
                bumpMessageRevision(reason: .assistantStreamClosed)
            }
            let saved = await persistMessages(state: owner)
            if saved, card.kind == .approval {
                if card.status == .pending {
                    CrossDeviceInboxCardHistory.recordApprovalCardOwner(
                        card.cardId,
                        conversationId: ownerId.toHexDashString(),
                        expiresAt: card.payload.expiresAt,
                        defaults: settingsStore.defaults
                    )
                } else {
                    CrossDeviceInboxCardHistory.removeApprovalCardOwner(card.cardId, defaults: settingsStore.defaults)
                }
            }
            return saved
        }

        guard let store = conversationStore,
              let targetUUID else { return false }
        let baseline = store.writeBaseline(for: targetUUID)
        guard let conversation = try? await store.loadConversationForOrchestration(targetUUID) else {
            return false
        }
        var updatedMessages = conversation.currentMessages
        if let existingIndex = Self.crossDeviceMessageIndex(in: updatedMessages, key: card.cardId, isCard: true) {
            if card.status == .running, ChatCrossDeviceCardMetadata.card(for: updatedMessages[existingIndex])?.status != .running {
                return true
            }
            let existingId = updatedMessages[existingIndex].id
            updatedMessages[existingIndex] = ChatCrossDeviceCardMetadata.makeMessage(for: card, id: existingId)
        } else {
            updatedMessages.append(initialCardMessage())
        }
        let saved = await store.save(messages: updatedMessages, to: targetUUID, ifUnchangedSince: baseline)
        if saved, card.kind == .approval {
            if card.status == .pending {
                CrossDeviceInboxCardHistory.recordApprovalCardOwner(
                    card.cardId,
                    conversationId: targetUUID.toHexDashString(),
                    expiresAt: card.payload.expiresAt,
                    defaults: settingsStore.defaults
                )
            } else {
                CrossDeviceInboxCardHistory.removeApprovalCardOwner(card.cardId, defaults: settingsStore.defaults)
            }
        }
        return saved
    }

    /// Inserts or updates a persisted ordinary assistant message with cross-device source attribution
    /// (e.g. `Amber·Mac` / `Amber·云端`), without wrapping in a heavy card frame.
    @discardableResult
    func appendOrUpdateAttributedAssistantMessage(
        dedupeKey: String,
        text: String,
        sourceLabel: String,
        images: [UIMessagePart.Image] = [],
        documents: [UIMessagePart.Document] = [],
        targetConversationIdHex: String? = nil
    ) async -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || !images.isEmpty || !documents.isEmpty else { return false }
        let normalizedTarget = targetConversationIdHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let currentHex = currentRun.state.conversationId?.toHexDashString().lowercased()

        let targetUUID = normalizedTarget.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) }
        let liveOwner = normalizedTarget == nil || normalizedTarget == currentHex
            ? currentRun.state : targetUUID.flatMap { runRegistry.run(for: $0)?.state }
        if let owner = liveOwner {
            guard owner.conversationId != nil else { return false }
            if let existingIndex = Self.crossDeviceMessageIndex(in: owner.messages, key: dedupeKey, isCard: false) {
                let existingId = owner.messages[existingIndex].id
                owner.messages[existingIndex] = ChatCrossDeviceAttributionMetadata.makeMessage(
                    dedupeKey: dedupeKey,
                    text: trimmedText,
                    sourceLabel: sourceLabel,
                    images: images,
                    documents: documents,
                    id: existingId
                )
            } else {
                owner.messages.append(ChatCrossDeviceAttributionMetadata.makeMessage(
                    dedupeKey: dedupeKey,
                    text: trimmedText,
                    sourceLabel: sourceLabel,
                    images: images,
                    documents: documents
                ))
            }
            if isCurrentConversation(owner.conversationId) {
                bumpMessageRevision(reason: .assistantStreamClosed)
            }
            return await persistMessages(state: owner)
        }

        guard let store = conversationStore,
              let targetUUID else { return false }
        let baseline = store.writeBaseline(for: targetUUID)
        guard let conversation = try? await store.loadConversationForOrchestration(targetUUID) else {
            return false
        }
        var updatedMessages = conversation.currentMessages
        if let existingIndex = Self.crossDeviceMessageIndex(in: updatedMessages, key: dedupeKey, isCard: false) {
            let existingId = updatedMessages[existingIndex].id
            updatedMessages[existingIndex] = ChatCrossDeviceAttributionMetadata.makeMessage(
                dedupeKey: dedupeKey,
                text: trimmedText,
                sourceLabel: sourceLabel,
                images: images,
                documents: documents,
                id: existingId
            )
        } else {
            updatedMessages.append(ChatCrossDeviceAttributionMetadata.makeMessage(
                dedupeKey: dedupeKey,
                text: trimmedText,
                sourceLabel: sourceLabel,
                images: images,
                documents: documents
            ))
        }
        return await store.save(messages: updatedMessages, to: targetUUID, ifUnchangedSince: baseline)
    }

    /// Updates an existing `crossDeviceCard` status in place (e.g. approval resolved or handoff continued).
    func updateCrossDeviceCardStatus(cardId: String, status: CrossDeviceCard.Status, targetConversationIdHex: String? = nil) async {
        let isApproval = cardId.hasPrefix("approval:")
        // A previously persisted approval can live in the current conversation or another saved conversation after restart.
        let visibleApproval = isApproval &&
            Self.crossDeviceMessageIndex(in: currentRun.state.messages, key: cardId, isCard: true) != nil
        let persistedApprovalOwner = isApproval
            ? CrossDeviceInboxCardHistory.approvalCardOwner(cardId, defaults: settingsStore.defaults)
                .flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) }
            : nil
        let target = pendingApprovalCardOwners[cardId]
            ?? (visibleApproval ? currentConversationId : persistedApprovalOwner ?? targetConversationIdHex.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) })
            ?? currentConversationId
        guard let target else { return }
        let messages: [UIMessage]
        if target == currentConversationId {
            messages = currentRun.state.messages
        } else if let owner = runRegistry.run(for: target)?.state {
            messages = owner.messages
        } else if let saved = try? await conversationStore?.loadConversationForOrchestration(target) {
            messages = saved.currentMessages
        } else {
            return
        }
        guard var card = messages.reversed().lazy.compactMap(ChatCrossDeviceCardMetadata.card(for:))
            .first(where: { $0.cardId == cardId }) else { return }
        if card.status == status {
            if isApproval && status != .pending {
                pendingApprovalCardOwners.removeValue(forKey: cardId)
                CrossDeviceInboxCardHistory.removeApprovalCardOwner(cardId, defaults: settingsStore.defaults)
            }
            return
        }
        card.status = status
        if await appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: target.toHexDashString()) {
            pendingApprovalCardOwners.removeValue(forKey: cardId)
            if isApproval && status != .pending {
                CrossDeviceInboxCardHistory.removeApprovalCardOwner(cardId, defaults: settingsStore.defaults)
            }
        }
    }

    /// Unified single entry: continues an explicit handoff directly inside the current conversation stream.
    /// Downloads attachments locally (degrading gracefully on single-attachment failures), inserts a single-line
    /// expandable source marker, persists ongoing `<cross-device-continuity>` context, and triggers one auto-greet turn.
    @discardableResult
    func continueFromCrossDeviceHandoffInCurrentConversation(_ handoff: IOSHandoffItem) async -> Bool {
        guard handoff.permitsIntake else { return false }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard !handoff.isReturnResult, handoff.expiresAtMs > nowMs,
              acceptingHandoffIds.insert(handoff.id).inserted else { return false }
        defer { acceptingHandoffIds.remove(handoff.id) }

        let slot = MacGatewayStore.shared.slot(for: handoff.endpointRole)
        if CrossDeviceInboxCardHistory.hasAcceptedHandoff(handoff.id, defaults: slot.defaults, deviceId: handoff.pairingDeviceId) {
            return true
        }
        if currentConversationId == nil {
            guard await startNewConversation(reuseEmpty: true) else { return false }
        }
        guard let convUUID = currentConversationId else { return false }
        let convId = convUUID.toHexDashString()
        let continuityId = PendingCrossDeviceContinuityContext.handoffContinuityId(handoff.id)
        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "另一台设备"
        let cardId = "handoff:continued:\(handoff.id)"

        // Idempotent guard: if this exact handoff is already persisted on this conversation, do not duplicate the marker
        // or overwrite `autoGreeted`.
        if let existing = IOSCrossDeviceContinuityStore.shared.active(for: convId),
           existing.continuityId == continuityId,
           currentRun.state.messages.contains(where: { ChatCrossDeviceCardMetadata.card(for: $0)?.cardId == cardId }) {
            return true
        }

        // Download referenced attachments locally before writing marker & continuity context.
        // Single-attachment download failure degrades gracefully without blocking text handoff.
        let client = slot.client
        var localAttachments: [IOSCrossDeviceLocalAttachment] = []
        var cardAttachments: [CrossDeviceCardAttachment] = []
        var failedAttachmentNames: [String] = []
        for msg in handoff.resolvedMessages.suffix(CrossDeviceHandoffBuilder.maxMessageCount) {
            for reference in msg.attachments ?? [] {
                guard let client,
                      let item = try? await client.getRelayItem(id: reference.relayId),
                      let data = item.dataBase64.flatMap({ Data(base64Encoded: $0) }) ?? item.text.map({ Data($0.utf8) }),
                      !data.isEmpty else {
                    failedAttachmentNames.append(reference.name)
                    continue
                }
                let mime = item.mimeType.isEmpty ? reference.mimeType : item.mimeType
                let persistedPath = MacGatewayStore.persistCrossDeviceMedia(
                    data: data,
                    mimeType: mime,
                    preferredName: item.filename ?? reference.name
                )
                guard !persistedPath.isEmpty else {
                    failedAttachmentNames.append(reference.name)
                    continue
                }
                var workspaceOrLocalPath = persistedPath
                if !mime.lowercased().hasPrefix("image/"),
                   let imported = try? await workspaceStore.importFile(
                    url: URL(fileURLWithPath: persistedPath),
                    source: "cross_device_handoff"
                   ) {
                    workspaceOrLocalPath = imported.workspacePath
                }
                localAttachments.append(IOSCrossDeviceLocalAttachment(
                    name: reference.name,
                    mimeType: mime,
                    localPath: workspaceOrLocalPath
                ))
                cardAttachments.append(CrossDeviceCardAttachment(
                    name: reference.name,
                    mimeType: mime,
                    sizeBytes: Int64(data.count),
                    relayId: reference.relayId,
                    localPath: persistedPath
                ))
            }
        }
        guard handoff.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return false }

        let rawTopic = (handoff.title ?? handoff.continuity?.topicTitle)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
        let topic = rawTopic.map { String($0.prefix(40)) } ?? ""
        var summaryText = (handoff.continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            ?? handoff.summary.trimmingCharacters(in: .whitespacesAndNewlines))
        if !failedAttachmentNames.isEmpty {
            let note = "（部分附件未下载：\(failedAttachmentNames.joined(separator: "、"))）"
            summaryText = summaryText.isEmpty ? note : "\(summaryText)\n\(note)"
        }
        let card = CrossDeviceCard(
            kind: .handoff,
            cardId: cardId,
            sourceDeviceId: handoff.sourceDeviceId,
            sourceDeviceName: sourceName,
            title: topic,
            status: .done,
            createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
            payload: CrossDeviceCardPayload(
                summary: summaryText.nilIfBlank,
                detailText: summaryText.nilIfBlank,
                attachments: cardAttachments.isEmpty ? nil : cardAttachments,
                handoffId: handoff.id,
                direction: "in",
                messageCount: handoff.resolvedMessages.count,
                pendingTask: handoff.pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            )
        )
        let saved = await appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: convId)
        guard saved else { return false }
        let markerMessageId = await handoffMarkerMessageId(cardId, in: convUUID)

        let activeContinuity = PendingCrossDeviceContinuityContext(
            continuityId: continuityId,
            sourceDeviceId: handoff.sourceDeviceId,
            sourceDeviceName: sourceName,
            sourcePlatform: handoff.sourcePlatform,
            topicTitle: rawTopic,
            summary: handoff.summary,
            pendingTask: handoff.pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
            recentMessages: handoff.resolvedMessages.suffix(6).map {
                IOSHandoffRecentMessage(role: $0.role, text: $0.text)
            },
            continuity: handoff.continuity,
            localAttachments: localAttachments,
            acceptedAtMs: Int64(Date().timeIntervalSince1970 * 1_000),
            autoGreeted: false
        )
        IOSCrossDeviceContinuityStore.shared.save(activeContinuity, for: convId)
        let origin = CrossDeviceHandoffOriginPointer(
            handoffId: handoff.id,
            sourceDeviceId: handoff.sourceDeviceId,
            sourceDeviceName: sourceName,
            sourceConversationId: handoff.resolvedConversationId ?? "",
            importedThroughMessageId: markerMessageId
        )
        IOSHandoffOriginStore.save(origin, for: convId)
        CrossDeviceInboxCardHistory.recordAcceptedHandoff(
            handoff.id, expiresAtMs: handoff.expiresAtMs, defaults: slot.defaults, deviceId: handoff.pairingDeviceId
        )
        if let markerMessageId {
            triggerHandoffAutoGreet(
                conversationId: convUUID,
                continuityId: continuityId,
                sourceDeviceName: sourceName,
                anchorMessageId: markerMessageId
            )
        }
        return true
    }

    /// Continues a remote device's passive session checkpoint directly inside the current conversation stream.
    @discardableResult
    func continueFromRemoteCheckpointInCurrentConversation(_ checkpoint: IOSDeviceSessionCheckpoint) async -> Bool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard checkpoint.expiresAtMs > nowMs else { return false }
        if currentConversationId == nil {
            guard await startNewConversation(reuseEmpty: true) else { return false }
        }
        guard let convUUID = currentConversationId else { return false }
        let convId = convUUID.toHexDashString()
        let continuityId = PendingCrossDeviceContinuityContext.checkpointContinuityId(
            deviceId: checkpoint.deviceId,
            conversationId: checkpoint.conversationId,
            updatedAtMs: checkpoint.updatedAtMs
        )
        let sourceName = checkpoint.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "另一台设备"
        let cardId = "checkpoint:continued:\(checkpoint.deviceId):\(checkpoint.updatedAtMs)"

        if currentRun.state.messages.contains(where: { ChatCrossDeviceCardMetadata.card(for: $0)?.cardId == cardId }) {
            return true
        }

        let rawTopic = (checkpoint.title ?? checkpoint.continuity?.topicTitle)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
        let topic = rawTopic.map { String($0.prefix(40)) } ?? ""
        let summaryText = checkpoint.resolvedWhatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingTask = checkpoint.continuity?.openLoops.first?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let card = CrossDeviceCard(
            kind: .handoff,
            cardId: cardId,
            sourceDeviceId: checkpoint.deviceId,
            sourceDeviceName: sourceName,
            title: topic,
            status: .done,
            createdAt: nowMs,
            payload: CrossDeviceCardPayload(
                summary: summaryText.nilIfBlank,
                detailText: summaryText.nilIfBlank,
                direction: "in",
                messageCount: checkpoint.recentMessages.count,
                pendingTask: pendingTask
            )
        )
        let saved = await appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: convId)
        guard saved else { return false }
        let markerMessageId = await handoffMarkerMessageId(cardId, in: convUUID)

        let activeContinuity = PendingCrossDeviceContinuityContext(
            continuityId: continuityId,
            sourceDeviceId: checkpoint.deviceId,
            sourceDeviceName: sourceName,
            sourcePlatform: checkpoint.platform,
            topicTitle: rawTopic,
            summary: checkpoint.summary,
            pendingTask: pendingTask,
            recentMessages: Array(checkpoint.recentMessages.suffix(6)),
            continuity: checkpoint.continuity,
            localAttachments: [],
            acceptedAtMs: nowMs,
            autoGreeted: false
        )
        IOSCrossDeviceContinuityStore.shared.save(activeContinuity, for: convId)
        if let sourceConv = checkpoint.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sourceConv.isEmpty, !checkpoint.deviceId.isEmpty {
            let origin = CrossDeviceHandoffOriginPointer(
                handoffId: continuityId,
                sourceDeviceId: checkpoint.deviceId,
                sourceDeviceName: sourceName,
                sourceConversationId: sourceConv,
                importedThroughMessageId: markerMessageId
            )
            IOSHandoffOriginStore.save(origin, for: convId)
        }
        if let markerMessageId {
            triggerHandoffAutoGreet(
                conversationId: convUUID,
                continuityId: continuityId,
                sourceDeviceName: sourceName,
                anchorMessageId: markerMessageId
            )
        }
        return true
    }

    private func handoffMarkerMessageId(_ cardId: String, in conversationId: KotlinUuid) async -> String? {
        if runRegistry.run(for: conversationId) == nil,
           let saved = try? await conversationStore?.loadConversationForOrchestration(conversationId),
           runRegistry.run(for: conversationId) == nil {
            runRegistry.current(for: conversationId).state.messages = saved.currentMessages
        }
        return runRegistry.run(for: conversationId)?.state.messages.last {
            ChatCrossDeviceCardMetadata.card(for: $0)?.cardId == cardId
        }.map(ChatMessageProjector.messageId(for:))
    }

    func enqueueDeviceReply(_ reply: CrossDeviceReply) async {
        guard autoGenerateResponses, let id = KotlinUuid.companion.parseOrNull(uuidString: reply.conversationId) else { return }
        if runRegistry.run(for: id) == nil {
            guard let saved = try? await conversationStore?.loadConversationForOrchestration(id) else { return }
            if runRegistry.run(for: id) == nil {
                runRegistry.current(for: id).state.messages = saved.currentMessages
            }
        }
        pendingDeviceReplies[id.toHexDashString().lowercased(), default: []].append(reply)
        dispatchDeviceReplyIfIdle(for: id)
    }

    private func dispatchDeviceReplyIfIdle(for id: KotlinUuid) {
        let key = id.toHexDashString().lowercased()
        guard let reply = pendingDeviceReplies[key]?.first,
              !runRegistry.current(for: id).hasActiveOrQueuedTask,
              !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: id) else { return }
        pendingDeviceReplies[key]?.removeFirst()
        deviceReportStartCount += 1
        generateResponse(inputDigest: chatInputDigest(for: reply.key), conversationId: id,
                         transientInternalUserPrompt: reply.prompt, suppressTools: true)
    }

    /// Triggers a single tool-free, persona-aligned auto-greet assistant turn for a newly continued handoff,
    /// without inserting any persisted user message. Queues if the conversation is currently generating.
    func triggerHandoffAutoGreet(
        conversationId: KotlinUuid,
        continuityId: String,
        sourceDeviceName: String,
        anchorMessageId: String? = nil
    ) {
        let convIdHex = conversationId.toHexDashString().lowercased()
        let store = IOSCrossDeviceContinuityStore.shared
        guard let active = store.active(for: convIdHex),
              active.continuityId == continuityId,
              !active.autoGreeted else {
            return
        }
        let targetRun = runRegistry.current(for: conversationId)
        if targetRun.hasActiveOrQueuedTask
            || IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: conversationId) {
            pendingHandoffAutoGreetByConversation[convIdHex] = PendingHandoffAutoGreet(
                conversationId: conversationId,
                continuityId: continuityId,
                sourceDeviceName: sourceDeviceName,
                anchorMessageId: anchorMessageId
            )
            return
        }
        pendingHandoffAutoGreetByConversation.removeValue(forKey: convIdHex)
        guard autoGenerateResponses else { return }
        guard store.beginAutoGreet(continuityId: continuityId, for: convIdHex) else { return }
        let prompt = PendingCrossDeviceContinuityContext.autoGreetInternalPrompt(sourceDeviceName: sourceDeviceName)
        let digest = chatInputDigest(for: "handoff-open:\(continuityId)")
        generateResponse(
            inputDigest: digest,
            conversationId: conversationId,
            phoneControlUserInitiated: false,
            anchorUserMessageId: anchorMessageId,
            allowsConcurrentBackgroundJob: false,
            personaMessage: nil,
            voiceCallId: nil,
            transientInternalUserPrompt: prompt,
            suppressTools: true,
            handoffAutoGreetContinuityId: continuityId
        )
    }

    func handleAutoGreetSlotTerminal(
        _ slot: ChatAsyncTaskSlot,
        terminalStatus: AgentRunStatus,
        finalMessages: [UIMessage]
    ) {
        guard let key = slot.handoffAutoGreetKey else { return }
        let baselineIds = slot.baselineMessageIds
        let hasAssistantText = finalMessages.contains { msg in
            guard msg.role == .assistant,
                  !baselineIds.contains(ChatMessageProjector.messageId(for: msg)),
                  !Self.isLocalGenerationError(msg),
                  !ChatCrossDeviceCardMetadata.isCrossDeviceCard(msg) else {
                return false
            }
            return !msg.toText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let markGreeted = terminalStatus != .recoveryPending && (hasAssistantText || terminalStatus == .cancelled)
        IOSCrossDeviceContinuityStore.shared.completeAutoGreet(
            continuityId: key.continuityId,
            for: key.conversationId,
            markGreeted: markGreeted
        )
    }

    func dispatchPendingHandoffAutoGreetIfIdle(for conversationId: KotlinUuid) {
        dispatchDeviceReplyIfIdle(for: conversationId)
        let convIdHex = conversationId.toHexDashString().lowercased()
        guard let pending = pendingHandoffAutoGreetByConversation[convIdHex] else { return }
        let targetRun = runRegistry.current(for: conversationId)
        guard !targetRun.hasActiveOrQueuedTask,
              !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: conversationId) else {
            return
        }
        pendingHandoffAutoGreetByConversation.removeValue(forKey: convIdHex)
        triggerHandoffAutoGreet(
            conversationId: pending.conversationId,
            continuityId: pending.continuityId,
            sourceDeviceName: pending.sourceDeviceName,
            anchorMessageId: pending.anchorMessageId
        )
    }

    func cancelPendingHandoffAutoGreet(for conversationIdHex: String) {
        let key = conversationIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        pendingHandoffAutoGreetByConversation.removeValue(forKey: key)
        IOSCrossDeviceContinuityStore.shared.markActiveAutoGreeted(for: key)
    }

    // MARK: - §3 & §4 Unified Cross-Device Chat Roundtrip (B-Side Ingestion, Queueing, Terminal Auto-Return)

    /// Ingests an incoming unified cross-device roundtrip message (`kind="continue", autoReturn=true`)
    /// into the current conversation as an ordinary user message tagged with `来自 {sourceDeviceName}`.
    /// Strictly enforces Persist-Before-Ack: returns `true` only after both the conversation message
    /// and `IOSPendingRoundtripReply(state: .pendingReply)` are durably persisted.
    @discardableResult
    func ingestCrossDeviceRoundtripMessage(
        _ handoff: IOSHandoffItem,
        triggerReplyImmediately: Bool = true,
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) async -> Bool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard handoff.permitsIntake, handoff.isUnifiedRoundtripRequest, handoff.expiresAtMs > nowMs else { return false }
        let key = handoff.resolvedRoundtripKey
        guard !key.isEmpty else { return false }
        let inflightKey = "rt:\(key)"
        guard acceptingHandoffIds.insert(inflightKey).inserted else { return false }
        defer { acceptingHandoffIds.remove(inflightKey) }

        let dedupeKey = "roundtrip:in:\(key)"
        let existing = roundtripStore.record(for: key, nowMs: nowMs)
        if let existing, existing.state != .persisting {
            if existing.state == .pendingReply && triggerReplyImmediately {
                await startOrEnqueueRoundtripReply(for: existing, roundtripStore: roundtripStore)
            } else if existing.state == .pendingReturn {
                Task { @MainActor in
                    _ = await (roundtripGateway ?? .shared).sendRoundtripReturnResult(for: existing, roundtripStore: roundtripStore)
                }
            }
            return true
        }
        let convUUID: KotlinUuid
        if let existing {
            guard let owner = KotlinUuid.companion.parseOrNull(uuidString: existing.conversationId) else { return false }
            convUUID = owner
        } else {
            if currentConversationId == nil {
                guard await startNewConversation(reuseEmpty: true) else { return false }
            }
            guard let currentConversationId else { return false }
            convUUID = currentConversationId
        }
        let convId = convUUID.toHexDashString()
        let targetState = runRegistry.current(for: convUUID).state
        if !isCurrentConversation(convUUID), targetState.messages.isEmpty {
            guard let saved = try? await conversationStore?.loadConversationForOrchestration(convUUID) else { return false }
            targetState.messages = saved.currentMessages
        }
        let sourceName = handoff.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "另一台设备"
        let existingMessage = targetState.messages.first {
            ChatCrossDeviceAttributionMetadata.dedupeKey(for: $0) == dedupeKey
        }

        // Best-effort download of attachments referenced by the incoming message (single failure never blocks prose).
        let slot = (roundtripGateway ?? .shared).slot(for: handoff.endpointRole)
        let messageId = existingMessage?.id
            ?? existing.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0.anchorMessageId) }
            ?? KotlinUuid.companion.random()
        if existing == nil {
            // Keep the owner and anchor across a crash between the transcript write and the ready transition.
            let intake = IOSPendingRoundtripReply(
                roundtripId: key, handoffId: handoff.id, conversationId: convId,
                anchorMessageId: messageId.toHexDashString(),
                sourceDeviceId: handoff.sourceDeviceId, sourceDeviceName: sourceName,
                sourceConversationId: handoff.resolvedConversationId ?? "",
                endpointRole: handoff.endpointRole,
                pairingDeviceId: handoff.pairingDeviceId ?? slot.connection?.deviceId ?? "",
                state: .persisting, createdAtMs: nowMs, expiresAtMs: handoff.expiresAtMs, deliveryId: handoff.deliveryId
            )
            guard roundtripStore.insertIfAbsent(intake, nowMs: nowMs) else { return false }
        }
        let client = slot.client
        var imageParts: [UIMessagePart.Image] = []
        var documentParts: [UIMessagePart.Document] = []
        var localAttachments: [IOSCrossDeviceLocalAttachment] = []
        var cardAttachments: [CrossDeviceCardAttachment] = []
        var attachmentNotes: [String] = []
        let incomingAttachments = handoff.resolvedMessages.flatMap { $0.attachments ?? [] }
        for reference in existingMessage == nil ? Array(incomingAttachments.prefix(4)) : [] {
            guard let client,
                  let item = try? await client.getRelayItem(id: reference.relayId),
                  let data = item.dataBase64.flatMap({ Data(base64Encoded: $0) }) ?? item.text.map({ Data($0.utf8) }),
                  !data.isEmpty else {
                continue
            }
            let mime = item.mimeType.isEmpty ? reference.mimeType : item.mimeType
            let persistedPath = MacGatewayStore.persistCrossDeviceMedia(
                data: data,
                mimeType: mime,
                preferredName: item.filename ?? reference.name
            )
            guard !persistedPath.isEmpty else { continue }
            var workspaceOrLocalPath = persistedPath
            if mime.lowercased().hasPrefix("image/") {
                imageParts.append(UIMessagePart.Image(
                    url: "data:\(mime);base64,\(data.base64EncodedString())",
                    metadata: nil
                ))
            } else {
                if let imported = try? await workspaceStore.importFile(
                    url: URL(fileURLWithPath: persistedPath),
                    source: "cross_device_roundtrip"
                ) {
                    workspaceOrLocalPath = imported.workspacePath
                }
                documentParts.append(UIMessagePart.Document(
                    url: URL(fileURLWithPath: persistedPath).absoluteString,
                    fileName: reference.name,
                    mime: mime,
                    metadata: nil
                ))
                attachmentNotes.append("[附带文件：\(reference.name)（\(workspaceOrLocalPath)）]")
            }
            localAttachments.append(IOSCrossDeviceLocalAttachment(
                name: reference.name,
                mimeType: mime,
                localPath: workspaceOrLocalPath
            ))
            cardAttachments.append(CrossDeviceCardAttachment(
                name: reference.name,
                mimeType: mime,
                sizeBytes: Int64(data.count),
                relayId: reference.relayId,
                localPath: persistedPath
            ))
        }

        guard handoff.expiresAtMs > Int64(Date().timeIntervalSince1970 * 1_000) else { return false }

        // Only attach the compact collapsible context bar and continuity context when sender passed `includeContext=true`.
        var replyContinuity = existing?.continuity
        if handoff.hasExplicitContextPayload && replyContinuity == nil {
            let rawTopic = (handoff.title ?? handoff.continuity?.topicTitle)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfBlank
            let topic = rawTopic.map { String($0.prefix(40)) } ?? ""
            let summaryText = (handoff.continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                ?? handoff.summary.trimmingCharacters(in: .whitespacesAndNewlines))
            let cardId = "roundtrip:ctx:\(key)"
            let card = CrossDeviceCard(
                kind: .handoff,
                cardId: cardId,
                sourceDeviceId: handoff.sourceDeviceId,
                sourceDeviceName: sourceName,
                title: topic,
                status: .done,
                createdAt: nowMs,
                payload: CrossDeviceCardPayload(
                    summary: summaryText.nilIfBlank,
                    detailText: summaryText.nilIfBlank,
                    attachments: cardAttachments.isEmpty ? nil : cardAttachments,
                    handoffId: handoff.id,
                    direction: "in",
                    messageCount: max(0, handoff.resolvedMessages.count - 1),
                    pendingTask: nil
                )
            )
            if existingMessage == nil {
                guard await appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: convId) else { return false }
            }

            let activeContinuity = PendingCrossDeviceContinuityContext(
                continuityId: "roundtrip:\(key)",
                sourceDeviceId: handoff.sourceDeviceId,
                sourceDeviceName: sourceName,
                sourcePlatform: handoff.sourcePlatform,
                topicTitle: rawTopic,
                summary: handoff.summary,
                pendingTask: handoff.pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                recentMessages: handoff.resolvedMessages.dropLast().suffix(6).map {
                    IOSHandoffRecentMessage(role: $0.role, text: $0.text)
                },
                continuity: handoff.continuity,
                localAttachments: localAttachments,
                acceptedAtMs: nowMs,
                autoGreeted: true
            )
            IOSCrossDeviceContinuityStore.shared.save(activeContinuity, for: convId)
            replyContinuity = activeContinuity
        }

        let extractedBody = handoff.extractedIncomingRoundtripMessage
        let fullUserText = ([extractedBody] + attachmentNotes)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        let finalUserText = fullUserText.isEmpty ? "（来自 \(sourceName) 的消息）" : fullUserText

        let incomingMessage = existingMessage ?? ChatCrossDeviceAttributionMetadata.makeIncomingUserMessage(
            dedupeKey: dedupeKey,
            text: finalUserText,
            sourceLabel: sourceName,
            images: imageParts,
            documents: documentParts,
            id: messageId
        )
        let anchorMessageId = ChatMessageProjector.messageId(for: incomingMessage)
        guard await persistMessages(state: targetState, appending: [incomingMessage]),
              let ready = roundtripStore.transition(roundtripId: key, expectedStates: [.persisting], mutate: {
                  $0.anchorMessageId = anchorMessageId
                  $0.state = .pendingReply
                  $0.continuity = replyContinuity
              }) else { return false }

        if triggerReplyImmediately {
            await startOrEnqueueRoundtripReply(for: ready, roundtripStore: roundtripStore)
        }
        return true
    }

    private func ownsRoundtripReply(_ record: IOSPendingRoundtripReply, anchor: UIMessage? = nil) -> Bool {
        let slot = (roundtripGateway ?? .shared).slot(for: record.endpointRole)
        guard slot.endpointRole == record.endpointRole, !record.pairingDeviceId.isEmpty,
              slot.connection?.deviceId == record.pairingDeviceId,
              slot.pairedDevicesCapabilities.contains(where: { $0.deviceId == record.sourceDeviceId })
        else { return false }
        guard let anchor else { return true }
        return anchor.role == .user && ChatMessageProjector.messageId(for: anchor) == record.anchorMessageId &&
            ChatCrossDeviceAttributionMetadata.dedupeKey(for: anchor) == "roundtrip:in:\(record.roundtripId)"
    }

    /// Triggers or queues B-side normal generation for a persisted `PendingRoundtripReply`.
    /// Unlike legacy auto-greet, pending roundtrip requests are never discarded when the user sends a message.
    func startOrEnqueueRoundtripReply(
        for record: IOSPendingRoundtripReply,
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) async {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard record.expiresAtMs > nowMs else { return }
        guard let latest = roundtripStore.record(for: record.roundtripId, nowMs: nowMs),
              latest.state == .pendingReply, latest.expiresAtMs > nowMs, ownsRoundtripReply(latest) else {
            return
        }
        guard let targetConvUUID = KotlinUuid.companion.parseOrNull(uuidString: latest.conversationId),
              conversationStore?.isDeletedConversation(targetConvUUID) != true else { return }
        let convKey = targetConvUUID.toHexDashString().lowercased()
        let targetRun = runRegistry.current(for: targetConvUUID)
        if targetRun.hasActiveOrQueuedTask
            || IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: targetConvUUID) {
            var queue = pendingRoundtripReplyIdsByConversation[convKey] ?? []
            if !queue.contains(latest.roundtripId) {
                queue.append(latest.roundtripId)
                pendingRoundtripReplyIdsByConversation[convKey] = queue
            }
            return
        }
        guard autoGenerateResponses else { return }

        if targetRun.state.messages.isEmpty,
           targetConvUUID != currentConversationId,
           let saved = try? await conversationStore?.loadConversationForOrchestration(targetConvUUID) {
            targetRun.state.messages = saved.currentMessages
        }
        guard !Task.isCancelled, !targetRun.hasActiveOrQueuedTask,
              roundtripStore.record(for: latest.roundtripId) == latest,
              let anchor = targetRun.state.messages.first(where: {
                  ChatMessageProjector.messageId(for: $0) == latest.anchorMessageId
              }), ownsRoundtripReply(latest, anchor: anchor) else { return }

        // Single-start lock: transition `pending_reply` -> `replying` before launching LLM.
        guard let replying = roundtripStore.transition(
            roundtripId: latest.roundtripId,
            expectedStates: [.pendingReply],
            nowMs: nowMs,
            mutate: { $0.state = .replying }
        ) else {
            return
        }

        let anchorText = anchor.toText().trimmingCharacters(in: .whitespacesAndNewlines)
        conversationStore?.storage.recordCollabActivity(name: "execute_start")
        let digest = chatInputDigest(for: "roundtrip:\(replying.roundtripId)")
        generateResponse(
            inputDigest: digest,
            conversationId: targetConvUUID,
            phoneControlUserInitiated: false,
            anchorUserMessageId: replying.anchorMessageId,
            allowsConcurrentBackgroundJob: false,
            personaMessage: anchorText,
            voiceCallId: nil,
            transientInternalUserPrompt: nil,
            suppressTools: false,
            handoffAutoGreetContinuityId: nil,
            roundtripReplyContext: ChatRoundtripReplyContext(
                roundtripId: replying.roundtripId,
                sourceDeviceName: replying.sourceDeviceName,
                continuity: replying.continuity
            )
        )
    }

    private struct BackgroundFastReplyRequestBox: @unchecked Sendable {
        let providerSetting: ProviderSetting
        let params: TextGenerationParams
        let messages: [UIMessage]
    }

    private struct BackgroundFastReplyChunkBox: @unchecked Sendable {
        let value: MessageChunk?
    }

    /// Sentinel emitted by the background fast-reply prompt when a cross-device request requires tools/device access.
    nonisolated static let backgroundFastReplyNeedsToolsSentinel = "[[NEEDS_FOREGROUND_TOOLS]]"

    /// §3 Background APNs `handoff` fast-path: attempts a single-turn, no-tool (`tools = []`) direct text reply
    /// for unexpired `pending_reply` roundtrip records within the caller's background budget (<= 22s).
    /// Any tool requirement, error, timeout, or cancellation cleanly leaves the record as `pending_reply`
    /// without mutating the conversation transcript, marking `failed`, or sending a partial `return_result`.
    @discardableResult
    func attemptBackgroundFastRoundtripReplies(
        roundtripStore: IOSPendingRoundtripReplyStore = .shared,
        providerOverride: (any IOSAgentTextProvider)? = nil,
        returnResultSender: (@MainActor (IOSPendingRoundtripReply, IOSPendingRoundtripReplyStore) async -> Bool)? = nil
    ) async -> Bool {
        guard !Task.isCancelled,
              autoGenerateResponses,
              conversationStore?.isImportingConversationDocuments != true else {
            return false
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let pending = roundtripStore.pendingReplies(nowMs: nowMs)
        guard !pending.isEmpty else { return false }
        var repliedAny = false
        for record in pending {
            guard !Task.isCancelled else { break }
            if await attemptBackgroundFastRoundtripReply(
                for: record,
                roundtripStore: roundtripStore,
                providerOverride: providerOverride,
                returnResultSender: returnResultSender
            ) {
                repliedAny = true
            }
        }
        return repliedAny
    }

    private func hasAssistantReplyAfterAnchor(in messages: [UIMessage], anchorId: String) -> Bool {
        guard let anchorIndex = messages.firstIndex(where: { ChatMessageProjector.messageId(for: $0) == anchorId }) else {
            return false
        }
        guard anchorIndex + 1 < messages.count else { return false }
        return messages[(anchorIndex + 1)...].contains { msg in
            msg.role == .assistant
                && !Self.isLocalGenerationError(msg)
                && !ChatCrossDeviceCardMetadata.isCrossDeviceCard(msg)
        }
    }

    private static func backgroundFastReplySystemPrompt(sourceDeviceName: String) -> String {
        let cleanDevice = sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = cleanDevice.isEmpty ? "另一台设备" : cleanDevice
        return """
        [internal:cross_device_roundtrip_bg_fast] 本条用户消息由用户从「\(device)」跨端发来，当前 iPhone 正处于后台快速直出模式（本轮已禁用所有工具，无法联网搜索、读取/修改手机日历、提醒事项、相册、剪贴板、文件、电量、待办、记忆写入或操控 App）。
        - 如果仅凭已有上下文和通用知识即可直接给出完整、自然的文本答复，请直接回答；你的回复会由系统自动带回「\(device)」的原对话。
        - 如果该请求需要调用工具、查询实时信息、访问手机本地数据或执行设备操作，请只输出精确标记 `\(backgroundFastReplyNeedsToolsSentinel)`（不要附带其他文字），系统会在用户打开 App 时自动用完整工具能力完成。
        """
    }

    @discardableResult
    private func attemptBackgroundFastRoundtripReply(
        for record: IOSPendingRoundtripReply,
        roundtripStore: IOSPendingRoundtripReplyStore,
        providerOverride: (any IOSAgentTextProvider)?,
        returnResultSender: (@MainActor (IOSPendingRoundtripReply, IOSPendingRoundtripReplyStore) async -> Bool)?
    ) async -> Bool {
        let key = record.roundtripId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !Task.isCancelled else { return false }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard let latest = roundtripStore.record(for: key, nowMs: nowMs),
              latest.state == .pendingReply,
              latest.expiresAtMs > nowMs, ownsRoundtripReply(latest) else {
            return false
        }
        guard backgroundFastReplyCancelHandlers[key] == nil,
              !backgroundFastReplyCommittingIds.contains(key) else {
            return false
        }
        guard let targetConvUUID = KotlinUuid.companion.parseOrNull(uuidString: latest.conversationId),
              conversationStore?.isDeletedConversation(targetConvUUID) != true else { return false }
        let targetRun = runRegistry.current(for: targetConvUUID)
        guard !targetRun.hasActiveOrQueuedTask,
              !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: targetConvUUID) else {
            return false
        }
        if targetRun.state.messages.isEmpty,
           targetConvUUID != currentConversationId,
           let saved = try? await conversationStore?.loadConversationForOrchestration(targetConvUUID) {
            targetRun.state.messages = saved.currentMessages
        }
        guard !Task.isCancelled,
              let anchorIndex = targetRun.state.messages.firstIndex(where: {
                  ChatMessageProjector.messageId(for: $0) == latest.anchorMessageId
              }) else {
            return false
        }
        guard !hasAssistantReplyAfterAnchor(in: targetRun.state.messages, anchorId: latest.anchorMessageId) else {
            return false
        }
        let anchor = targetRun.state.messages[anchorIndex]
        guard ownsRoundtripReply(latest, anchor: anchor) else { return false }
        // Requests carrying document files or images unsupported natively by the chat model require foreground tools/vision.
        if anchor.parts.contains(where: { $0 is UIMessagePart.Document }) {
            return false
        }
        if anchor.parts.contains(where: { $0 is UIMessagePart.Image }),
           currentModel.map(Self.modelSupportsImageInput) != true {
            return false
        }
        guard let resolvedProvider = makeProviderSetting() else {
            return false
        }

        // Build strictly tool-free params (`tools = []` and empty built-in model tools).
        let baseParams = makeTextGenerationParams(
            includePhoneControlTools: false,
            state: targetRun.state,
            excludedToolNames: ChatRoundtripReplyContext.excludedToolNames
        )
        let noToolParams = TextGenerationParams(
            model: baseParams.model.withoutBuiltInTools,
            temperature: baseParams.temperature,
            topP: baseParams.topP,
            maxTokens: baseParams.maxTokens,
            tools: [],
            reasoningLevel: baseParams.reasoningLevel,
            customHeaders: baseParams.customHeaders,
            customBody: baseParams.customBody
        )

        let conversationPrefix = Array(targetRun.state.messages.prefix(anchorIndex + 1))
        let activeEpisode = ChatEpisodeContextSupport.activeEpisodeMessages(
            from: conversationPrefix,
            conversationId: targetConvUUID.toHexDashString()
        )
        var uploadMessages = messagesByInjectingRuntimeContext(
            activeEpisode,
            mcpEnabledOverride: false,
            state: targetRun.state,
            recordRuleHits: false
        )
        uploadMessages = [PromptTranscript.shared.sectionMessage(
            name: "crossDeviceRoundtripBgFast",
            text: Self.backgroundFastReplySystemPrompt(sourceDeviceName: latest.sourceDeviceName)
        )] + uploadMessages
        if let continuity = latest.continuity {
            uploadMessages = [PromptTranscript.shared.sectionMessage(
                name: "crossDeviceContinuity",
                text: continuity.renderSystemContextBlock(compact: false)
            )] + uploadMessages
        }

        let step = IOSAgentProviderStep(provider: providerOverride ?? auxiliaryTextProvider)
        let citationTracker = IOSMemoryCitationTracker(enforceCitationAllowlist: true)
        let requestBox = BackgroundFastReplyRequestBox(
            providerSetting: resolvedProvider,
            params: noToolParams,
            messages: uploadMessages
        )
        let generationTask = Task<BackgroundFastReplyChunkBox, Error> {
            try Task.checkCancellation()
            let prepared = try await step.prepareStepRequest(
                providerSetting: requestBox.providerSetting,
                params: requestBox.params
            )
            try Task.checkCancellation()
            let result = try await step.streamStep(
                request: prepared,
                messages: requestBox.messages,
                citationTracker: citationTracker,
                onAssistantStage: nil,
                onAssistantText: nil,
                onAssistantReasoning: nil,
                onAssistantMessageSnapshot: nil
            )
            return BackgroundFastReplyChunkBox(value: result)
        }
        backgroundFastReplyCancelHandlers[key] = { generationTask.cancel() }
        defer {
            generationTask.cancel()
            backgroundFastReplyCancelHandlers.removeValue(forKey: key)
        }

        let chunk: MessageChunk?
        do {
            let boxed = try await withTaskCancellationHandler {
                try await generationTask.value
            } onCancel: {
                generationTask.cancel()
            }
            chunk = boxed.value
        } catch {
            // Timeout, expiration, network error, or foreground preemption: leave cleanly in `pending_reply`.
            return false
        }

        guard !Task.isCancelled,
              let assistantMessage = chunk?.choices.first?.message,
              assistantMessage.getTools().isEmpty else {
            return false
        }

        let rawJoined = assistantMessage.parts.compactMap { part -> String? in
            guard let textPart = part as? UIMessagePart.Text else { return nil }
            let stripper = IOSMemoryCitationStripper()
            let stripped = stripper.feed(textPart.text) + stripper.finish()
            let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

        guard !rawJoined.isEmpty,
              !rawJoined.contains(Self.backgroundFastReplyNeedsToolsSentinel) else {
            return false
        }
        let cleanedReplyForReturn = stripAssistantBubbleSplitMarkers(text: rawJoined)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedReplyForReturn.isEmpty else {
            return false
        }

        // Re-verify no foreground run or duplicate reply raced in before committing.
        let commitNowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        guard !Task.isCancelled,
              !targetRun.hasActiveOrQueuedTask,
              !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: targetConvUUID),
              !hasAssistantReplyAfterAnchor(in: targetRun.state.messages, anchorId: latest.anchorMessageId),
              let currentRecord = roundtripStore.record(for: key, nowMs: commitNowMs),
              currentRecord == latest, ownsRoundtripReply(currentRecord, anchor: anchor),
              currentRecord.expiresAtMs > commitNowMs else {
            return false
        }

        backgroundFastReplyCommittingIds.insert(key)
        defer { backgroundFastReplyCommittingIds.remove(key) }

        guard roundtripStore.transition(
            roundtripId: key,
            expectedStates: [.pendingReply],
            nowMs: commitNowMs,
            mutate: { $0.state = .replying }
        ) != nil else {
            return false
        }

        let now = chatNowLocalDateTime()
        let finalAssistantMessage = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: rawJoined, metadata: nil)],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: noToolParams.model.id,
            usage: assistantMessage.usage,
            translation: nil
        )
        let persisted = await persistMessages(state: targetRun.state, appending: [finalAssistantMessage])
        guard persisted else {
            // Clean rollback to `pending_reply` if persistence failed.
            roundtripStore.transition(roundtripId: key, expectedStates: [.replying]) { item in
                item.state = .pendingReply
            }
            return false
        }

        guard let pendingReturn = roundtripStore.transition(
            roundtripId: key,
            expectedStates: [.replying],
            mutate: { item in
                item.replyText = cleanedReplyForReturn
                item.replyAttachmentPaths = []
                item.isFailureNotice = nil
                item.terminalPhase = "completed"
                item.state = .pendingReturn
            }
        ) else {
            return false
        }

        if let returnResultSender {
            _ = await returnResultSender(pendingReturn, roundtripStore)
        } else {
            #if DEBUG
            if let testSender = roundtripReturnSenderForTesting {
                if await testSender(pendingReturn, .returned) {
                    roundtripStore.transition(roundtripId: pendingReturn.roundtripId, expectedStates: [.pendingReturn]) {
                        $0.state = .returned
                    }
                }
                return true
            }
            #endif
            _ = await (roundtripGateway ?? .shared).sendRoundtripReturnResult(
                for: pendingReturn,
                retryDelaysSeconds: [1],
                roundtripStore: roundtripStore
            )
        }
        return true
    }

    /// Resumes any background-persisted `pending_reply` roundtrip records upon returning to foreground.
    func resumePendingCrossDeviceRoundtripReplies(
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) async {
        if !backgroundFastReplyCancelHandlers.isEmpty {
            for (_, cancel) in backgroundFastReplyCancelHandlers {
                cancel()
            }
            backgroundFastReplyCancelHandlers.removeAll()
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        for interrupted in roundtripStore.allRecords(nowMs: nowMs)
        where interrupted.state == .replying && interrupted.expiresAtMs > nowMs && ownsRoundtripReply(interrupted) {
            let owner = KotlinUuid.companion.parseOrNull(uuidString: interrupted.conversationId)
            let hasActiveSlot = owner.flatMap { runRegistry.run(for: $0) }?.orderedSlots.contains {
                !$0.isTerminal && $0.roundtripReplyContext?.roundtripId == interrupted.roundtripId
            } == true
            let hasBackgroundJob = owner.map {
                IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: $0)
                    || IOSChatBackgroundGenerationCoordinator.shared.isWaitingForForegroundResume(conversationId: $0)
            } == true
            let isCommittingFastReply = backgroundFastReplyCommittingIds.contains(interrupted.roundtripId)
            if !hasActiveSlot && !hasBackgroundJob && !isCommittingFastReply {
                failUnstartedRoundtripReply(
                    ChatRoundtripReplyContext(roundtripId: interrupted.roundtripId, sourceDeviceName: interrupted.sourceDeviceName),
                    reason: "应用关闭时回复中断",
                    roundtripStore: roundtripStore
                )
            }
        }
        for pending in roundtripStore.pendingReplies(nowMs: nowMs) {
            guard !Task.isCancelled else { return }
            await startOrEnqueueRoundtripReply(for: pending, roundtripStore: roundtripStore)
        }
    }

    func dispatchNextPendingRoundtripIfIdle(
        for conversationId: KotlinUuid,
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) {
        guard UIApplication.shared.applicationState == .active else { return }
        let convKey = conversationId.toHexDashString().lowercased()
        guard var queue = pendingRoundtripReplyIdsByConversation[convKey], !queue.isEmpty else { return }
        let targetRun = runRegistry.current(for: conversationId)
        guard !targetRun.hasActiveOrQueuedTask,
              !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: conversationId) else {
            return
        }
        let nextId = queue.removeFirst()
        if queue.isEmpty {
            pendingRoundtripReplyIdsByConversation.removeValue(forKey: convKey)
        } else {
            pendingRoundtripReplyIdsByConversation[convKey] = queue
        }
        guard let record = roundtripStore.record(for: nextId), record.state == .pendingReply else {
            dispatchNextPendingRoundtripIfIdle(for: conversationId, roundtripStore: roundtripStore)
            return
        }
        Task { @MainActor [weak self] in
            await self?.startOrEnqueueRoundtripReply(for: record, roundtripStore: roundtripStore)
        }
    }

    func failUnstartedRoundtripReply(
        _ roundtrip: ChatRoundtripReplyContext,
        reason: String,
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) {
        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "iPhone"
        let shortReason = String(reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)).nilIfBlank ?? "模型未就绪"
        let failText = "\(deviceName) 暂时没能完成回复（\(shortReason)），你可以稍后再试。"
        guard let updated = roundtripStore.transition(
            roundtripId: roundtrip.roundtripId,
            expectedStates: [.pendingReply, .replying],
            mutate: { item in
                item.replyText = failText
                item.isFailureNotice = true
                item.terminalPhase = "failed"
                item.state = .pendingReturn
            }
        ) else { return }
        dispatchRoundtripReturn(updated, markStateOnSuccess: .failed, roundtripStore: roundtripStore)
    }

    /// Extracts B-side final assistant text & non-process-screenshot attachments on run terminal
    /// and automatically returns them to A's origin conversation via `return_result`.
    func handleRoundtripSlotTerminal(
        _ slot: ChatAsyncTaskSlot,
        roundtrip: ChatRoundtripReplyContext,
        terminalStatus: AgentRunStatus,
        finalMessages: [UIMessage],
        roundtripStore: IOSPendingRoundtripReplyStore = .shared
    ) {
        guard terminalStatus != .recoveryPending else { return }
        guard let existing = roundtripStore.record(for: roundtrip.roundtripId),
              !existing.state.isTerminal else {
            return
        }

        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "iPhone"
        if terminalStatus == .cancelled {
            let cancelText = "已在 \(deviceName) 取消这次回复。"
            if let updated = roundtripStore.transition(
                roundtripId: roundtrip.roundtripId,
                expectedStates: [.pendingReply, .replying],
                mutate: { item in
                    item.replyText = cancelText
                    item.replyAttachmentPaths = []
                    item.isFailureNotice = true
                    item.terminalPhase = "cancelled"
                    item.state = .pendingReturn
                }
            ) {
                dispatchRoundtripReturn(updated, markStateOnSuccess: .failed, roundtripStore: roundtripStore)
            }
            return
        }

        let baselineIds = slot.baselineMessageIds
        let newAssistantMessages = finalMessages.filter { msg in
            msg.role == .assistant
                && !baselineIds.contains(ChatMessageProjector.messageId(for: msg))
                && !Self.isLocalGenerationError(msg)
                && !ChatCrossDeviceCardMetadata.isCrossDeviceCard(msg)
        }

        let textSegments: [String] = newAssistantMessages.compactMap { msg in
            let combined = msg.parts.compactMap { part -> String? in
                guard let textPart = part as? UIMessagePart.Text else { return nil }
                let cleaned = stripAssistantBubbleSplitMarkers(text: textPart.text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            }.joined(separator: "\n\n")
            return combined.isEmpty ? nil : combined
        }
        let replyText = textSegments.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

        // Collect non-process-screenshot attachments (direct assistant images & documents only; tool output screenshots excluded).
        var attachmentPaths: [String] = []
        var seenPaths = Set<String>()
        for msg in newAssistantMessages {
            for part in msg.parts {
                if let doc = part as? UIMessagePart.Document,
                   let url = URL(string: doc.url), url.isFileURL,
                   FileManager.default.fileExists(atPath: url.path),
                   seenPaths.insert(url.path).inserted {
                    attachmentPaths.append(url.path)
                } else if let img = part as? UIMessagePart.Image {
                    if let fileURL = URL(string: img.url), fileURL.isFileURL,
                       FileManager.default.fileExists(atPath: fileURL.path),
                       seenPaths.insert(fileURL.path).inserted {
                        attachmentPaths.append(fileURL.path)
                    } else if let file = CrossDeviceHandoffFile(dataURL: img.url, name: "reply-image.jpg") {
                        let persisted = MacGatewayStore.persistCrossDeviceMedia(
                            data: file.data,
                            mimeType: file.mimeType,
                            preferredName: file.name
                        )
                        if !persisted.isEmpty, seenPaths.insert(persisted).inserted {
                            attachmentPaths.append(persisted)
                        }
                    }
                }
                if attachmentPaths.count >= 4 { break }
            }
            if attachmentPaths.count >= 4 { break }
        }

        if terminalStatus == .completed, (!replyText.isEmpty || !attachmentPaths.isEmpty) {
            if let updated = roundtripStore.transition(
                roundtripId: roundtrip.roundtripId,
                expectedStates: [.pendingReply, .replying],
                mutate: { item in
                    item.replyText = replyText
                    item.replyAttachmentPaths = attachmentPaths
                    item.terminalPhase = "completed"
                    item.state = .pendingReturn
                }
            ) {
                dispatchRoundtripReturn(updated, markStateOnSuccess: .returned, roundtripStore: roundtripStore)
            }
            return
        }

        // Generation failed or produced no visible content: send concise human-readable failure notice back to A.
        let errorText = finalMessages
            .reversed()
            .first { msg in
                !baselineIds.contains(ChatMessageProjector.messageId(for: msg)) && Self.isLocalGenerationError(msg)
            }?
            .toText()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let shortReason = errorText.flatMap {
            String(IOSCredentialRedactor.redactCredentials($0).prefix(80)).nilIfBlank
        } ?? "暂时无法生成回复"
        let failText = "\(deviceName) 暂时没能完成回复（\(shortReason)），你可以稍后再试。"
        if let updated = roundtripStore.transition(
            roundtripId: roundtrip.roundtripId,
            expectedStates: [.pendingReply, .replying],
            mutate: { item in
                item.replyText = failText
                item.replyAttachmentPaths = []
                item.isFailureNotice = true
                item.terminalPhase = "failed"
                item.state = .pendingReturn
            }
        ) {
            dispatchRoundtripReturn(updated, markStateOnSuccess: .failed, roundtripStore: roundtripStore)
        }
    }

    private func dispatchRoundtripReturn(
        _ record: IOSPendingRoundtripReply,
        markStateOnSuccess: IOSPendingRoundtripReply.State,
        roundtripStore: IOSPendingRoundtripReplyStore
    ) {
        #if DEBUG
        if let sender = roundtripReturnSenderForTesting {
            Task { @MainActor in
                let ok = await sender(record, markStateOnSuccess)
                if ok {
                    roundtripStore.transition(roundtripId: record.roundtripId) { $0.state = markStateOnSuccess }
                }
            }
            return
        }
        #endif
        Task { @MainActor in
            _ = await (roundtripGateway ?? .shared).sendRoundtripReturnResult(
                for: record,
                roundtripStore: roundtripStore
            )
        }
    }

    /// Only an exact, explicit reference attaches the user's latest card draft to ordinary chat.
    private func intelligentUIContinuation(for text: String) throws -> IOSIntelligentUISubmission? {
        let intent = text.trimmingCharacters(in: CharacterSet(charactersIn: "。.!！?？"))
        guard ["按这个继续", "基于选择继续", "按当前选择继续"].contains(intent),
              let store = conversationStore, let conversationID = currentConversationId?.toHexDashString(),
              let source = store.intelligentUIStateStore.activeSource(for: conversationID) else { return nil }
        guard sharedSettings.snapshot.agentRuntime.generativeUi.enabled,
              sharedSettings.snapshot.agentRuntime.generativeUi.enableActions else {
            throw IOSIntelligentUIProtocolError(reason: "任务卡交互已关闭，请在设置中启用后继续。")
        }
        guard !isGenerationActive, !isLoading else { throw IOSIntelligentUIProtocolError(reason: "当前回复结束后可按任务卡选择继续。") }
        guard let message = messages.first(where: { $0.id.toHexDashString() == source.messageID }),
              message.role == .assistant, message.parts.indices.contains(source.textPartIndex),
              let textPart = message.parts[source.textPartIndex] as? UIMessagePart.Text,
              IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: IOSIntelligentUITerminal.completedKey) == "completed" else {
            throw IOSIntelligentUIProtocolError(reason: "最近操作的任务卡不在当前分支或尚未完成，请重新选择当前方案。")
        }
        let definition = IOSIntelligentUIProtocol.parse(textPart.text, isStreaming: false).compactMap { segment -> IOSIntelligentUICardDefinition? in
            if case .card(let card) = segment, card.cardID == source.cardID { return card }
            return nil
        }.first
        guard let definition else { throw IOSIntelligentUIProtocolError(reason: "任务卡内容已变更，请重新选择。") }
        store.intelligentUIStateStore.register(source: source, definition: definition)
        let draft = store.intelligentUIStateStore.draft(for: source, definition: definition)
        return try IOSIntelligentUISubmission(source: source, definition: definition, draft: draft)
    }

    func refreshIntelligentUIReceipts(messages: [UIMessage], conversationID: String?) {
        guard let conversationID else { return }
        intelligentUIHost?.refreshReceipts(messages: messages, conversationID: conversationID)
        let branchMessages = IOSGenUIWave2Runtime.branchReceiptMessages(
            from: messages,
            branchNodeID: conversationID.caseInsensitiveCompare(currentConversationId?.toHexDashString() ?? "") == .orderedSame
                ? (conversationStore?.currentRecapBranchID ?? "main") : "main"
        )
        genUINativeHost?.refreshReceipts(
            conversationID: conversationID,
            activeBranchMessages: branchMessages
        )
    }

    /// Submits a GenUI v2 Native card event as a new user message carrying explicit natural-language
    /// projection + `metadata["amber.genui.event"]` without overwriting composer draft (§2.4).
    func submitGenUINativeEvent(
        source: GenUINativeSource,
        surface: GenUINativeSurface,
        receipt: GenUINativeEventReceipt,
        naturalText: String
    ) async -> GenUINativeSubmitResult {
        guard let store = conversationStore,
              let conversationID = currentConversationId,
              conversationID.toHexDashString().caseInsensitiveCompare(source.conversationID) == .orderedSame else {
            return .failure("卡片不属于当前会话，请返回原会话后提交。")
        }
        guard !store.isMessageMutationInProgress(for: conversationID) else {
            return .failure(IOSConversationStore.messageMutationPendingMessage)
        }
        guard source.branchNodeID == (store.currentRecapBranchID ?? "main") else {
            return .failure("卡片已切换分支，请返回原分支后提交。")
        }
        guard sharedSettings.snapshot.agentRuntime.generativeUi.enabled,
              sharedSettings.snapshot.agentRuntime.generativeUi.enableActions else {
            return .failure("原生交互卡片操作已关闭，请在设置中启用后提交。")
        }
        guard !store.isImportingConversationDocuments else {
            return .failure("正在恢复会话，请等待完成后再提交。")
        }
        guard !intelligentUISubmissionsInFlight.contains(source.conversationID) else {
            return .failure("这张卡片正在提交，请稍候。")
        }
        guard !isGenerationActive, !isLoading, retryMutationRunId == nil else {
            return .failure("当前回复结束后可提交（已保留你的草稿）。")
        }
        guard !currentConversationIsOrchestratedChild else {
            return .failure("此会话由父线程编排，暂不支持直接输入。")
        }
        guard !hasPendingUserGate else {
            return .failure("请先处理当前待确认的操作。")
        }
        if autoGenerateResponses, let issue = configurationIssue {
            return .failure(issue.message)
        }
        guard let sourceMessage = messages.first(where: {
            $0.id.toHexDashString().caseInsensitiveCompare(source.messageID) == .orderedSame
        }), sourceMessage.role == .assistant else {
            return .failure("卡片来源已不在当前分支，请基于最新回复操作。")
        }
        let hasMatchingSurface = sourceMessage.parts.contains { part in
            if let text = part as? UIMessagePart.Text,
               let raw = IOSGenUIWave2Runtime.textSurfaceJSON(in: text),
               let parsed = GenUINativeSurface.decodeValidated(from: raw),
               parsed.surfaceId == source.surfaceID && parsed.revision == source.revision {
                return true
            }
            if let tool = part as? UIMessagePart.Tool,
               let raw = IOSGenUIWave2Runtime.toolSurfaceJSON(in: tool),
               let parsed = GenUINativeSurface.decodeValidated(from: raw),
               parsed.surfaceId == source.surfaceID && parsed.revision == source.revision {
                return true
            }
            return false
        }
        guard hasMatchingSurface else {
            return .failure("卡片版本已更新或不在当前分支，请重新确认。")
        }
        guard let eventJSON = receipt.toJSONString() else {
            return .failure("无法编码交互回执。")
        }

        intelligentUISubmissionsInFlight.insert(source.conversationID)
        defer { intelligentUISubmissionsInFlight.remove(source.conversationID) }

        let run = currentRun
        let userTextPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: naturalText, metadata: nil),
            updates: [GenUINativeSurface.eventMetadataKey: eventJSON]
        )
        let newMessageID = KotlinUuid.companion.random()
        let newMessageHexID = newMessageID.toHexDashString()
        let now = chatNowLocalDateTime()
        let userMessage = UIMessage(
            id: newMessageID,
            role: .user,
            parts: [userTextPart],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        run.state.messages.append(userMessage)
        if currentRun === run { bumpMessageRevision(reason: .userAppend) }
        let inputDigest = chatInputDigest(for: naturalText)
        let snapshot = run.state.messages
        let baseline = store.writeBaseline(for: conversationID)
        let saved = await persistMessagesSnapshot(
            snapshot,
            targetConversationId: conversationID,
            pendingRegeneration: nil,
            store: store,
            writeBaseline: baseline,
            state: run.state
        )
        guard saved else {
            run.state.messages.removeAll { $0.id.toHexDashString() == newMessageHexID }
            if currentRun === run { bumpMessageRevision(reason: .userAppend) }
            return .failure("选择未能保存，草稿已保留，请重试。")
        }
        let durableMessages: [UIMessage]?
        if store.currentConversation?.id == conversationID {
            durableMessages = store.currentMessages
        } else {
            durableMessages = await store.messages(for: conversationID)
        }
        guard let durableMessages,
              durableMessages.contains(where: { message in
                  message.id.toHexDashString() == newMessageHexID &&
                  IOSGenUIWave2Runtime.eventReceipts(in: message).contains(where: { $0.eventId == receipt.eventId })
              }) else {
            return .failure("提交未进入当前保存分支，草稿已保留，请重试。")
        }
        run.state.messages = durableMessages
        refreshIntelligentUIReceipts(messages: durableMessages, conversationID: source.conversationID)
        guard currentRun === run,
              currentConversationId == conversationID,
              autoGenerateResponses,
              !store.isImportingConversationDocuments,
              !isGenerationActive,
              !isLoading,
              !hasPendingUserGate,
              retryMutationRunId == nil,
              !currentConversationIsOrchestratedChild,
              configurationIssue == nil,
              sharedSettings.snapshot.agentRuntime.generativeUi.enabled,
              sharedSettings.snapshot.agentRuntime.generativeUi.enableActions else {
            return .saved
        }
        generateResponse(
            inputDigest: inputDigest,
            conversationId: conversationID,
            phoneControlUserInitiated: true
        )
        return .started
    }

    /// Card input is independent of the composer and becomes runnable only after its user message is saved.
    func submitIntelligentUI(_ submission: IOSIntelligentUISubmission) async -> IOSIntelligentUISubmitResult {
        guard let store = conversationStore, let conversationID = currentConversationId,
              conversationID.toHexDashString() == submission.source.conversationID else {
            return .failure("任务卡不属于当前会话，请返回原会话后提交。")
        }
        guard !store.isMessageMutationInProgress(for: conversationID) else {
            return .failure(IOSConversationStore.messageMutationPendingMessage)
        }
        guard sharedSettings.snapshot.agentRuntime.generativeUi.enabled,
              sharedSettings.snapshot.agentRuntime.generativeUi.enableActions else {
            return .failure("任务卡交互已关闭，请在设置中启用后提交。")
        }
        guard !store.isImportingConversationDocuments else { return .failure("正在恢复会话，请等待完成后再提交。") }
        guard !intelligentUISubmissionsInFlight.contains(submission.source.conversationID) else {
            return .failure("这张任务卡正在提交。")
        }
        guard !isGenerationActive, !isLoading, retryMutationRunId == nil else { return .failure("当前回复结束后可提交。") }
        guard !currentConversationIsOrchestratedChild else { return .failure("此会话由父线程编排，暂不支持直接输入。") }
        guard !hasPendingUserGate else { return .failure("请先处理当前待确认的操作。") }
        if autoGenerateResponses, let issue = configurationIssue { return .failure(issue.message) }
        guard let sourceMessage = messages.first(where: { $0.id.toHexDashString() == submission.source.messageID }),
              sourceMessage.role == .assistant,
              sourceMessage.parts.indices.contains(submission.source.textPartIndex),
              let textPart = sourceMessage.parts[submission.source.textPartIndex] as? UIMessagePart.Text else {
            return .failure("任务卡来源已不在当前分支，请使用当前方案。")
        }
        guard IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: IOSIntelligentUITerminal.completedKey) == "completed" else {
            return .failure("任务卡所在回复尚未成功完成，请重新生成后选择。")
        }
        let cards = IOSIntelligentUIProtocol.parse(textPart.text, isStreaming: false).compactMap { segment -> IOSIntelligentUICardDefinition? in
            if case .card(let definition) = segment { return definition }
            return nil
        }
        guard let definition = cards.first(where: { $0.cardID == submission.source.cardID }) else {
            return .failure("任务卡内容已变更，请重新选择。")
        }
        store.intelligentUIStateStore.register(source: submission.source, definition: definition)
        let draft = store.intelligentUIStateStore.draft(for: submission.source, definition: definition)
        guard submission.matches(draft) else { return .failure("任务卡选择已变更，请按当前选择重新提交。") }
        let metadata: [String: Kotlinx_serialization_jsonJsonElement]
        do {
            let expected = try IOSIntelligentUISubmission(source: submission.source, definition: definition, draft: draft)
            guard expected.goal == submission.goal, expected.question == submission.question,
                  expected.option == submission.option, expected.inputs == submission.inputs,
                  expected.taskKind == submission.taskKind, expected.studySummary == submission.studySummary,
                  submission.inputs.allSatisfy({ $0.value.count <= 2_000 }) else {
                return .failure("提交内容与当前任务卡选择不一致，请重新提交。")
            }
            metadata = try submission.metadata
        } catch { return .failure(error.localizedDescription) }
        refreshIntelligentUIReceipts(messages: messages, conversationID: submission.source.conversationID)
        guard intelligentUIHost?.receipts[submission.source]?.matches(draft) != true else {
            return .failure("此选择已经提交；修改后可以再提交。")
        }
        intelligentUISubmissionsInFlight.insert(submission.source.conversationID)
        defer { intelligentUISubmissionsInFlight.remove(submission.source.conversationID) }
        let run = currentRun
        let insertion = appendUserMessage(text: submission.prompt(), images: [], metadata: metadata,
                                          consumesComposer: false, persistsImmediately: false)
        let snapshot = run.state.messages
        let baseline = store.writeBaseline(for: conversationID)
        let saved = await persistMessagesSnapshot(snapshot, targetConversationId: conversationID,
                                                  pendingRegeneration: nil, store: store,
                                                  writeBaseline: baseline, state: run.state)
        guard saved else {
            run.state.messages.removeAll { $0.id.toHexDashString() == insertion.messageId }
            if currentRun === run { bumpMessageRevision(reason: .userAppend) }
            return .failure("任务卡选择未能保存，请重试。")
        }
        let durableMessages: [UIMessage]?
        if store.currentConversation?.id == conversationID {
            durableMessages = store.currentMessages
        } else {
            durableMessages = await store.messages(for: conversationID)
        }
        guard let durableMessages,
              durableMessages.contains(where: { message in
                  message.id.toHexDashString() == insertion.messageId && message.parts.contains { part in
                      guard let text = part as? UIMessagePart.Text,
                            let raw = IosToolOutputJsonBridge.shared.metadataString(part: text, key: IOSIntelligentUISubmission.metadataKey),
                            let persisted = try? JSONDecoder().decode(IOSIntelligentUISubmission.self, from: Data(raw.utf8)) else { return false }
                      return persisted.id == submission.id
                  }
              }) else { return .failure("任务卡提交已不在当前保存分支，请重新选择后提交。") }
        run.state.messages = durableMessages
        refreshIntelligentUIReceipts(messages: durableMessages, conversationID: submission.source.conversationID)
        guard let durableSource = durableMessages.first(where: { $0.id.toHexDashString() == submission.source.messageID }),
              durableSource.parts.indices.contains(submission.source.textPartIndex),
              let durableText = durableSource.parts[submission.source.textPartIndex] as? UIMessagePart.Text,
              durableText.text == textPart.text,
              IosToolOutputJsonBridge.shared.metadataString(part: durableText, key: IOSIntelligentUITerminal.completedKey) == "completed" else { return .saved }
        guard currentRun === run, currentConversationId == conversationID, autoGenerateResponses,
              !store.isImportingConversationDocuments, !isGenerationActive, !isLoading, !hasPendingUserGate,
              retryMutationRunId == nil, !currentConversationIsOrchestratedChild,
              configurationIssue == nil,
              sharedSettings.snapshot.agentRuntime.generativeUi.enabled,
              sharedSettings.snapshot.agentRuntime.generativeUi.enableActions else { return .saved }
        generateResponse(inputDigest: insertion.digest, conversationId: conversationID, phoneControlUserInitiated: true)
        return .started
    }

    /// Starts a Watch question through the same provider, tool and persistence
    /// pipeline as a normal text turn. Watch input is accepted only while the
    /// phone is idle, so an existing draft or run can never be commandeered.
    @discardableResult
    /// The reply-length request is appended after validation and stays visible.
    static func watchMessage(_ text: String, replyInstruction: String?) -> String {
        replyInstruction.map { "\(text)\n\n\($0)" } ?? text
    }

    func startWatchQuestion(
        text: String,
        conversationId requestedConversationId: String? = nil,
        replyInstruction: String? = nil
    ) async -> IOSWatchQuestionStartResult {
        startDeferredGenerationNow()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2_000 else {
            return .failure("请输入 1–2000 个字符")
        }
        guard !isStartingWatchQuestion else {
            return .failure("已有一条 Watch 请求正在启动")
        }
        guard autoGenerateResponses else {
            return .failure("iPhone 当前未启用自动回答")
        }
        guard let store = conversationStore else {
            return .failure("iPhone 聊天状态不可用")
        }
        guard !hasActiveChatGeneration,
              inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              pendingImages.isEmpty,
              pendingMedia.isEmpty,
              pendingSelectedFilePreview == nil,
              !isAttachingSelectedFile,
              !isRecognizingImages,
              !hasPendingUserGate else {
            return .failure("iPhone 当前有未完成的任务、草稿或附件")
        }
        if let issue = configurationIssue {
            return .failure(issue.message)
        }

        isStartingWatchQuestion = true
        defer { isStartingWatchQuestion = false }

        let targetConversationId: KotlinUuid
        if let requestedConversationId {
            guard let summary = await store.appIntentSummaries(limit: nil).first(where: {
                $0.id.toHexDashString().caseInsensitiveCompare(requestedConversationId) == .orderedSame
            }) else {
                return .failure("找不到这条对话")
            }
            targetConversationId = summary.id
            guard await store.selectConversationIfAvailable(id: targetConversationId) else {
                return .failure("无法打开这条对话")
            }
            reloadFromStore(reason: .conversationSwitch)
        } else {
            guard await store.newConversation() else {
                return .failure("无法新建对话")
            }
            reloadFromStore(reason: .conversationSwitch)
            guard let createdConversationId = currentConversationId else {
                return .failure("无法确定新对话")
            }
            targetConversationId = createdConversationId
        }

        // Selection is asynchronous. Recheck the target and all gates before
        // handing the text to the established sendMessage path.
        guard currentConversationId?.toHexDashString().caseInsensitiveCompare(
            targetConversationId.toHexDashString()
        ) == .orderedSame,
              !hasActiveChatGeneration,
              inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              pendingImages.isEmpty,
              pendingMedia.isEmpty,
              pendingSelectedFilePreview == nil,
              !isAttachingSelectedFile,
              !isRecognizingImages,
              !hasPendingUserGate else {
            return .failure("iPhone 状态已改变，请稍后重试")
        }

        inputText = Self.watchMessage(trimmed, replyInstruction: replyInstruction)
        guard sendMessage() else {
            return .failure(configurationError ?? selectedFileContextError ?? "iPhone 无法发送这条消息")
        }
        guard let runId = kernelRunHost.currentRunId else {
            return .failure("iPhone 无法启动这条任务")
        }
        return IOSWatchQuestionStartResult(
            conversationId: targetConversationId.toHexDashString(),
            runId: runId,
            failureMessage: nil
        )
    }

    func modifyGeneratedImage(sourceImageURL: String, prompt: String, aspectRatio: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSource = sourceImageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rejectMessageMutationIfNeeded(), !rejectVisionRecognitionMutationIfNeeded() else { return }
        guard !trimmedPrompt.isEmpty, !trimmedSource.isEmpty else { return }
        guard !isGenerationActive else {
            selectedFileContextError = IOSAppLocalization.string(
                "请等当前回复结束后再修改图片",
                defaultValue: "请等当前回复结束后再修改图片"
            )
            return
        }

        configurationError = nil
        let input = Self.imageEditToolInput(
            prompt: trimmedPrompt,
            sourceImageURL: trimmedSource,
            aspectRatio: aspectRatio
        )
        let params = makeTextGenerationParams()
        kernelRunHost.runImageTool(
            input: input,
            conversationId: currentConversationId,
            modelDisplayName: params.model.displayName
        )
    }

    /// Appends the user message (keeping image parts for in-bubble display) and persists it.
    /// Returns the input digest + conversation id so the caller can start generation.
    @discardableResult
    func appendUserMessage(
        text: String,
        images: [PendingChatImage],
        media: [PendingChatMedia] = [],
        metadata: [String: Kotlinx_serialization_jsonJsonElement]? = nil,
        consumesComposer: Bool = true,
        persistsImmediately: Bool = true
    ) -> (digest: String, conversationId: KotlinUuid?, messageId: String) {
        if consumesComposer { suggestionMessageSubmitted(text) }
        currentRun.state.clearChildResultWait()
        if let convHex = currentConversationId?.toHexDashString() {
            cancelPendingHandoffAutoGreet(for: convHex)
        }
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1_000.0)
        _ = sealActiveEpisodeIfNeeded(trigger: .userSend, incomingMillis: nowMillis)
        let prompt = Self.promptText(userText: text, selectedFilePreview: consumesComposer ? pendingSelectedFilePreview : nil)
        let digestFallback = media.first.map { $0.kind == .video ? "[video]" : "[audio]" } ?? "[image]"
        let digest = chatInputDigest(for: prompt.isEmpty ? digestFallback : prompt)
        let userMsg = makeUserMessage(prompt: prompt, images: images, media: media, metadata: metadata)
        let messageId = ChatMessageProjector.messageId(for: userMsg)
        recordEpisodeMessageTimestamp(userMsg, conversationId: currentConversationId, timestampMillis: nowMillis)
        pendingAssistantRegeneration = nil
        // iMessage 式上屏：仅显式前台发送在渲染层门控一次气泡入场，不把整棵时间线包裹进全局弹簧事务，
        // 避免底部锚点与状态占位行继承弹性位移，同时解决新分块（index % 10 == 0）首条消息丢 transition 的问题。
        if !isStartingWatchQuestion && !ChatMessageProjector.isVoiceDelegationTrigger(userMsg) {
            ChatUserSendEntranceGate.arm("local-user:\(messageId)")
        }
        if RingReadout.submission != nil { RingReadout.shared.trackLocal(userMsg) }
        messages.append(userMsg)
        bumpMessageRevision(reason: .userAppend)
        invalidateSuggestionRequest()
        chatSuggestions = []
        if consumesComposer {
            inputText = ""
            pendingSelectedFilePreview = nil
            clearPendingImages()
            selectedFileContextError = nil
        }
        let runConversationId = currentConversationId
        // 用户消息立即落盘：即使随后生成崩溃/被杀进程，用户输入也不会丢。
        if persistsImmediately {
            Task { @MainActor [weak self] in
                _ = await self?.persistMessages(conversationId: runConversationId)
            }
        }
        return (digest, runConversationId, messageId)
    }

    /// Sends the user message and kicks off generation. For non-vision models the image
    /// parts are recognized and replaced in upload preparation before the request
    /// leaves for the provider.
    private func sendUserMessage(
        text: String,
        images: [PendingChatImage],
        media: [PendingChatMedia] = [],
        metadata: [String: Kotlinx_serialization_jsonJsonElement]? = nil,
        startsGenerationAfterInsertion: Bool = false,
        voiceInput: Bool = false,
        consumesComposer: Bool = true
    ) {
        guard startsGenerationAfterInsertion, autoGenerateResponses else {
            let (digest, conversationId, messageId) = appendUserMessage(
                text: text, images: images, media: media, metadata: metadata, consumesComposer: consumesComposer
            )
            guard autoGenerateResponses else { return }
            generateResponse(
                inputDigest: digest,
                conversationId: conversationId,
                phoneControlUserInitiated: true,
                anchorUserMessageId: messageId,
                personaMessage: text, voiceInput: voiceInput
            )
            return
        }
        let token = UUID()
        let (digest, conversationId, messageId) = appendUserMessage(
            text: text, images: images, media: media, metadata: metadata, consumesComposer: consumesComposer
        )
        deferredGenerationStart = DeferredGenerationStart(
            token: token,
            personaMessage: text,
            voiceInput: voiceInput,
            run: currentRun,
            inputDigest: digest,
            conversationId: conversationId,
            anchorUserMessageId: messageId
        )
        // 停止键与思考占位仍在发送当帧出现，只有启动工作后移。
        isLoading = true
        // 以入场弹簧的视觉时长为准，而非动画完成回调：懒加载列表里的新行在事务
        // 结算后才布局，回调会在动画开始前就触发。token 保证只启动一次。
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.userMessageSendSpring.duration))
            self?.startDeferredGeneration(token: token)
        }
    }

    /// 用户消息入场弹簧；生成启动也以它的视觉时长为界，二者不会脱节。


    /// 生成启动（参数与工具目录组装、Kernel、后台保活、记忆召回）在主线程上要
    /// 同步跑上百毫秒；与发送放在同一事件里会挡住用户气泡上屏并打断入场动画。
    /// composer 发送因此等入场动画落位再启动；需要 run 已存在的入口先补启动。

    private func startDeferredGeneration(token: UUID) {
        guard let pending = deferredGenerationStart, pending.token == token else { return }
        deferredGenerationStart = nil
        guard currentRun === pending.run else {
            // 动画期间已离开该会话：当前消息与配置不再属于它，不能代为启动。
            pending.run.state.isLoading = pending.run.hasActiveOrQueuedTask
            NSLog("[ChatViewModel] deferred generation dropped after conversation switch")
            return
        }
        generateResponse(
            inputDigest: pending.inputDigest,
            conversationId: pending.conversationId,
            phoneControlUserInitiated: true,
            anchorUserMessageId: pending.anchorUserMessageId,
            personaMessage: pending.personaMessage, voiceInput: pending.voiceInput
        )
    }

    /// 需要 run 已存在的入口（再次发送、停止、新建会话、会话切换、Watch 提问）先立即启动。
    func startDeferredGenerationNow() {
        guard let token = deferredGenerationStart?.token else { return }
        startDeferredGeneration(token: token)
    }

    // MARK: - Steer 队列（P1-a）

    @discardableResult
    func resolveComposerApproval(_ card: ChatApprovalCards.Card, allow: Bool) -> Bool {
        let run = currentRun
        guard run.state.approvalCards.visible(card.category) === card,
              let host = run.host(forRunId: card.runId) else { return false }
        return host.resolveComposerApproval(card, allow: allow)
    }

    func approvePendingSearchTool() {
        guard let card = currentRun.state.approvalCards.visible(.search) else { return }
        resolveComposerApproval(card, allow: true)
    }

    func approvePendingWebMountTool(requestId: String) {
        kernelRunHost.approvePendingWebMountTool(requestId: requestId)
    }

    func denyPendingWebMountTool(requestId: String) {
        kernelRunHost.denyPendingWebMountTool(requestId: requestId)
    }

    func approvePendingIshHandoffTool(
        requestId: String,
        requestRunId: String?,
        scope: IshToolApprovalScope = .once
    ) {
        kernelRunHost.approvePendingIshHandoffTool(
            requestId: requestId,
            requestRunId: requestRunId,
            scope: scope
        )
    }

    func denyPendingIshHandoffTool(requestId: String, requestRunId: String?) {
        kernelRunHost.denyPendingIshHandoffTool(
            requestId: requestId,
            requestRunId: requestRunId
        )
    }

    func isShowingThemeTryOnApproval(_ approval: AmberThemeTryOnApproval) -> Bool {
        currentRun.host(forRunId: approval.runId) != nil
            && pendingMcpApproval?.id == approval.requestId
            && pendingMcpApproval?.toolName == "theme_pack_import"
    }

    @discardableResult
    func resolveThemeTryOnApproval(_ approval: AmberThemeTryOnApproval, allow: Bool) -> Bool {
        guard let run = runRegistry.allRuns.first(where: { $0.host(forRunId: approval.runId) != nil }),
              run.state.pendingMcpApproval?.id == approval.requestId,
              run.state.pendingMcpApproval?.toolName == "theme_pack_import",
              let host = run.host(forRunId: approval.runId) else { return false }
        return allow
            ? host.approvePendingMcpTool(requestId: approval.requestId)
            : host.denyPendingMcpTool(requestId: approval.requestId)
    }

    func approvePendingMcpTool(requestId: String) {
        let background = IOSChatBackgroundGenerationCoordinator.shared.egressApprovals
        let owner = currentConversationId?.toHexDashString()
        if background.request(for: owner)?.id == requestId {
            guard UIApplication.shared.applicationState == .active else { return }
            background.resolve(requestId, conversationId: owner, allow: true)
            return
        }
        kernelRunHost.approvePendingMcpTool(requestId: requestId)
    }

    func denyPendingMcpTool(requestId: String) {
        if IOSChatBackgroundGenerationCoordinator.shared.egressApprovals.resolve(requestId,
            conversationId: currentConversationId?.toHexDashString(), allow: false) { return }
        kernelRunHost.denyPendingMcpTool(requestId: requestId)
    }

    /// Wave B2: recipe 审批卡（mutation step / recipe_import）。
    func approvePendingRecipeTool(requestId: String) {
        kernelRunHost.approvePendingRecipeTool(requestId: requestId)
    }

    func denyPendingRecipeTool(requestId: String) {
        kernelRunHost.denyPendingRecipeTool(requestId: requestId)
    }

    @discardableResult
    func answerPendingAskUser(_ answer: String) -> Bool {
        kernelRunHost.answerPendingAskUser(answer)
    }

    @discardableResult
    func skipPendingAskUser() -> Bool {
        answerPendingAskUser("")
    }

    func canApprovePendingToolFromWatch(
        runId: String,
        requestId: String
    ) -> Bool {
        host(runId: runId)?.canApprovePendingToolFromWatch(
            runId: runId,
            requestId: requestId
        ) ?? false
    }

    @discardableResult
    func resolvePendingToolApprovalFromWatch(
        runId: String,
        requestId: String,
        allow: Bool
    ) -> Bool {
        host(runId: runId)?.resolvePendingToolApprovalFromWatch(
            runId: runId,
            requestId: requestId,
            allow: allow
        ) ?? false
    }

    @discardableResult
    func submitWatchUserAnswer(
        runId: String,
        requestId: String,
        text: String
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return host(runId: runId)?.answerPendingAskUserFromWatch(
            runId: runId,
            requestId: requestId,
            answer: trimmed
        ) ?? false
    }

    func cancelGeneration() {
        startDeferredGenerationNow()
        currentRun.state.clearChildResultWait()
        if let convHex = currentConversationId?.toHexDashString() {
            cancelPendingHandoffAutoGreet(for: convHex)
        }
        defer {
            if !currentRun.hasActiveOrQueuedTask,
               !isGenerationActiveForCurrentConversation,
               currentRun.state.isLoading {
                currentRun.state.isLoading = false
                runActivityRevision &+= 1
            }
        }
        if let activeSlot = currentRun.orderedSlots.last(where: { $0.isActiveOrQueued && $0.host?.isCancelling != true })
            ?? currentRun.orderedSlots.last(where: \.isActiveOrQueued) {
            _ = cancelGeneration(runId: activeSlot.runId)
            return
        }
        // cancel() itself publishes the cancelled watch snapshot; do not clear first.
        if let activeHost = currentRun.allActiveHosts.last(where: { !$0.isCancelling })
            ?? currentRun.allActiveHosts.last {
            activeHost.cancel()
            runActivityRevision &+= 1
            return
        }
        if kernelRunHost.isRunning {
            kernelRunHost.cancel()
            runActivityRevision &+= 1
            return
        }
        defer { _ = reconcileOrphanSteerQueueIfIdle(state: currentRun.state) }
        guard let currentConversationId else { return }
        _ = IOSChatBackgroundGenerationCoordinator.shared.cancelActiveJob(
            conversationId: currentConversationId
        )
    }

    @discardableResult
    func cancelGeneration(runId: String) -> Bool {
        if let (run, slot) = runRegistry.findSlot(runId: runId) {
            if let key = slot.handoffAutoGreetKey {
                IOSCrossDeviceContinuityStore.shared.completeAutoGreet(
                    continuityId: key.continuityId,
                    for: key.conversationId,
                    markGreeted: true
                )
            }
            cancelUnconsumedFollowups(for: slot, state: run.state)
            if slot.isQueuedForConcurrencySlot {
                runRegistry.removePendingTask(slotId: slot.slotId)
                slot.isQueuedForConcurrencySlot = false
                if let placeholderId = slot.queuedPlaceholderMessageId {
                    slot.queuedPlaceholderMessageId = nil
                    run.state.messages.removeAll {
                        ChatMessageProjector.messageId(for: $0) == placeholderId
                    }
                }
                if let pending = run.state.pendingAssistantRegeneration, pending.slotId == slot.slotId {
                    run.state.messages = pending.restoringOriginalTail(in: run.state.messages)
                    run.state.pendingAssistantRegeneration = nil
                }
                slot.isTerminal = true
                if let roundtrip = slot.roundtripReplyContext {
                    handleRoundtripSlotTerminal(
                        slot,
                        roundtrip: roundtrip,
                        terminalStatus: .cancelled,
                        finalMessages: run.state.messages
                    )
                }
                ChatBotCollaborationRunner.shared.failTurn(runId: slot.runId)
                scheduleTerminalHostRelease(for: slot, in: run)
                refreshLiveTaskMessageIds(in: run)
                if isCurrentConversation(run.state.conversationId) {
                    bumpMessageRevision(reason: .generationCancelled)
                }
                slot.onVoiceUpdate?(.generationCancelled)
                runActivityRevision &+= 1
                _ = reconcileOrphanSteerQueueIfIdle(state: run.state)
                return true
            }
            if let host = slot.host,
               host.cancel(runId: slot.runId) || host.cancel(runId: runId) {
                // 不在 Host 提交取消快照前提前置 slot.isTerminal = true，否则
                // setMessages / persistMessagesSnapshot 会因 guard !taskSlot.isTerminal
                // 静默丢弃已生成的半截回复与 "User cancelled." 工具填充；
                // Host 终态提交完成后由 finishCancelledRun -> setIsLoading(false) / onRunTerminal 统一收口。
                slot.keepaliveMonitorTask?.cancel()
                slot.keepaliveMonitorTask = nil
                slot.personaStatus.clear()
                runActivityRevision &+= 1
                _ = reconcileOrphanSteerQueueIfIdle(state: run.state)
                return true
            }
            if !slot.isTerminal, slot.host?.isRunning != true {
                markTaskSlotTerminal(slot, in: run)
                _ = reconcileOrphanSteerQueueIfIdle(state: run.state)
                return true
            }
        }
        if host(runId: runId)?.cancel(runId: runId) == true {
            runActivityRevision &+= 1
            dequeueNextPendingTasksIfPossible()
            return true
        }
        return IOSChatBackgroundGenerationCoordinator.shared.cancelJob(runId: runId)
    }

    @discardableResult
    func handoffGenerationToBackgroundIfNeeded(honorKeepAliveLease: Bool = false) -> Bool {
        let hosts = runRegistry.allRuns.flatMap(\.allActiveHosts)
        var didHandoffAll = true
        for host in hosts {
            if !host.handoffCurrentGenerationToBackground(
                conversationStore: conversationStore,
                honorKeepAliveLease: honorKeepAliveLease
            ) {
                didHandoffAll = false
            }
        }
        return didHandoffAll
    }

    @discardableResult
    func prepareForConversationChange() -> Bool {
        prepareForConversationChange(to: nil)
    }

    /// The first user bubble is intentionally persisted asynchronously so it
    /// survives a process kill. If the user taps New Chat in that short window,
    /// the Store still sees an empty current document; force a new ID instead of
    /// reusing the conversation that already has a visible, unsaved message.
    @discardableResult
    func startNewConversation(automationLines: IOSPhoneAutomationLines = .shared, reuseEmpty: Bool = true, commitIf: () -> Bool = { true }) async -> Bool {
        guard let store = conversationStore, commitIf() else { return false }
        startDeferredGenerationNow()
        guard !store.isImportingConversationDocuments else {
            store.publishUserVisibleError(IOSUserVisibleError(
                title: "暂时无法新建对话",
                message: "正在恢复会话，请等待完成后再试。",
                severity: .warning
            ))
            return false
        }
        let sourceConversationId = currentConversationId
        let sourceIsAutomation = sourceConversationId.map { automationLines.isDedicated(conversationID: $0.toHexDashString()) } ?? false
        let mustCreateNewConversation = !reuseEmpty || sourceIsAutomation || (sourceConversationId == store.currentConversation?.id &&
            !messages.isEmpty && store.currentMessages.isEmpty)
        guard prepareForConversationChange() else { return false }
        if mustCreateNewConversation {
            return await store.newConversation(commitIf: {
                commitIf() && self.currentConversationId == sourceConversationId
            })
        }
        return await store.startNewConversationReusingEmpty(commitIf: {
            commitIf() && self.currentConversationId == sourceConversationId
        })
    }

    // MARK: - Message branching actions (Android ChatService parity)
    //
    // These operate on the Conversation tree via IOSConversationStore. After
    // mutating the tree they re-sync `self.messages` (the flat currentMessages
    // projection) so the chat list reflects the new branch, then re-run
    // generation for regenerate. Mirrors Android ChatService.regenerateAtMessage
    // / editMessage.

    /// Regenerate the assistant reply that follows a given message index.
    /// - If the target is a USER message: drop everything after it and re-run
    ///   generation (Android's USER-regenerate path).
    /// - If the target is an ASSISTANT message: drop it + everything after, then
    ///   re-run from the preceding user turn (produces a fresh variant; the old
    ///   reply is replaced in this minimal implementation — full variant
    ///   retention is surfaced via selectVariant for nodes that already have
    ///   multiple siblings).
    func regenerate(atMessageIndex index: Int) {
        guard !rejectMessageMutationIfNeeded(), !rejectIntelligentUISubmissionMutationIfNeeded(), !rejectVisionRecognitionMutationIfNeeded(), !isGenerationActive,
              !currentConversationIsOrchestratedChild,
              let store = conversationStore,
              let conversation = store.currentConversation,
              index >= 0, index < conversation.messageNodes.count else {
            return
        }
        let state = currentRun.state
        Task { @MainActor [weak self] in
            _ = await self?.regenerateImmediately(
                atMessageIndex: index,
                conversation: conversation,
                state: state
            )
        }
    }

    @discardableResult
    func regenerateImmediately(
        atMessageIndex index: Int,
        conversation: Conversation,
        state: ChatConversationRunState
    ) async -> Bool {
        guard let store = conversationStore,
              index >= 0, index < conversation.messageNodes.count else {
            return false
        }

        let conversationId = conversation.id
        clearMessageMutationPendingErrorIfNeeded(for: conversationId)
        defer { clearMessageMutationPendingErrorIfNeeded(for: conversationId) }
        let targetNode = conversation.messageNodes[index]
        let nodes = conversation.messageNodes
        guard let precedingUser = nodes[...index].lastIndex(where: { $0.role == .user }),
              canResendMedia(in: nodes[precedingUser].currentMessage) else { return false }
        if targetNode.role == MessageRole.user {
            let needsTruncation = index + 1 < conversation.messageNodes.count
            let didTruncate = await store.truncateAfter(
                messageIndex: index,
                conversationId: conversationId
            )
            guard !needsTruncation || didTruncate,
                  applyPersistedBranchIfCurrent(
                      conversationId: conversationId,
                      state: state,
                      store: store
                  ) else {
                return false
            }
            state.pendingAssistantRegeneration = nil
            let digest = chatInputDigest(for: regenerateDigestSeed())
            generateResponse(inputDigest: digest, conversationId: conversationId, phoneControlUserInitiated: true)
        } else {
            // A regenerated assistant reply has no immediate storage mutation.
            // Do not start an invisible run after a user switched to another chat.
            guard isCurrentConversation(conversationId) else { return false }
            // Keep the original assistant node; the new answer is appended as a variant.
            let uploadMessages = Array(conversation.currentMessages.prefix(precedingUser + 1))
            let pending = PendingAssistantRegeneration(
                conversationId: conversation.id,
                targetNodeId: targetNode.id, selectedMessageId: targetNode.currentMessage.id,
                precedingUserId: nodes[precedingUser].currentMessage.id,
                originalTail: Array(conversation.currentMessages.dropFirst(uploadMessages.count))
            )
            state.pendingAssistantRegeneration = pending
            state.messages = uploadMessages
            bumpMessageRevision(reason: .branchChange)
            let digest = chatInputDigest(for: regenerateDigestSeed())
            generateResponse(inputDigest: digest, conversationId: conversation.id, slotId: pending.slotId,
                             phoneControlUserInitiated: true)
        }
        let didStart = (runRegistry.run(for: conversationId)?.hasActiveOrQueuedTask == true)
            || (host(for: conversationId)?.isRunning == true)
        if !didStart {
            state.pendingAssistantRegeneration = nil
            if targetNode.role != MessageRole.user,
               isCurrentConversation(conversationId) {
                state.messages = conversation.currentMessages
                bumpMessageRevision(reason: .branchChange)
            }
        }
        return didStart
    }

    /// Historical rows only observe their own streaming state. Check the whole
    /// conversation on a tap and again when the editor submits.
    func editableMessageIndex(for messageId: String) -> Int? {
        guard let store = conversationStore else { return nil }
        let reason: String
        if isGenerationActive {
            reason = "请等当前回复结束后再编辑或发送。"
        } else if rejectMessageMutationIfNeeded() || rejectIntelligentUISubmissionMutationIfNeeded() {
            reason = configurationError ?? IOSConversationStore.messageMutationPendingMessage
        } else if rejectVisionRecognitionMutationIfNeeded() {
            reason = Self.visionRecognitionPendingMessage
        } else if currentConversationIsOrchestratedChild {
            reason = "此会话由父线程编排，暂不支持编辑消息。"
        } else if let index = store.currentMessages.firstIndex(where: {
            $0.role == .user && ChatMessageProjector.messageId(for: $0) == messageId
        }) {
            return index
        } else {
            reason = "原消息已变化，请重新选择要编辑的消息。"
        }
        store.publishUserVisibleError(IOSUserVisibleError(title: "暂时无法编辑消息", message: reason, severity: .info))
        return nil
    }

    func editMessage(atMessageIndex index: Int, newText: String) {
        guard messages.indices.contains(index) else { return }
        editMessage(messageId: ChatMessageProjector.messageId(for: messages[index]), newText: newText)
    }

    /// Edit a user message in place and re-run generation from it. The edited
    /// text replaces the selected variant; the conversation is truncated after
    /// the edited user turn (Android's editMessage = append-variant + re-run).
    func editMessage(messageId: String, newText: String, onSaved: @escaping () -> Void = {}) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let index = editableMessageIndex(for: messageId),
              let store = conversationStore, let conversation = store.currentConversation else { return }
        let original = conversation.messageNodes[index].currentMessage
        guard canResendMedia(in: original) else { return }
        let edited = Self.editedUserMessage(original: original, newText: trimmed)
        let conversationId = conversation.id
        let state = currentRun.state
        clearMessageMutationPendingErrorIfNeeded(for: conversationId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.clearMessageMutationPendingErrorIfNeeded(for: conversationId) }
            let saved = await store.appendVariantAndTruncateAfter(
                messageIndex: index,
                message: edited,
                conversationId: conversationId
            )
            guard saved else { return }
            onSaved()
            guard self.applyPersistedBranchIfCurrent(
                conversationId: conversationId, state: state, store: store
            ) else { return }
            state.pendingAssistantRegeneration = nil
            let digest = chatInputDigest(for: trimmed)
            self.generateResponse(inputDigest: digest, conversationId: conversationId, phoneControlUserInitiated: true)
        }
    }

    /// Delete a single message (and its node). No generation.
    func deleteMessage(atMessageIndex index: Int) {
        guard messages.indices.contains(index) else { return }
        deleteMessage(messageId: ChatMessageProjector.messageId(for: messages[index]))
    }

    /// Switch the visible variant of a node (no generation).
    func selectVariant(messageIndex: Int, variantIndex: Int) {
        guard !rejectMessageMutationIfNeeded(), !rejectIntelligentUISubmissionMutationIfNeeded(), !rejectVisionRecognitionMutationIfNeeded(), !isGenerationActive,
              !currentConversationIsOrchestratedChild,
              let store = conversationStore,
              let conversation = store.currentConversation,
              messageIndex >= 0, messageIndex < conversation.messageNodes.count else { return }
        let conversationId = conversation.id
        let state = currentRun.state
        clearMessageMutationPendingErrorIfNeeded(for: conversationId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.clearMessageMutationPendingErrorIfNeeded(for: conversationId) }
            let selected = await store.selectVariant(
                messageIndex: messageIndex,
                variantIndex: variantIndex,
                conversationId: conversationId
            )
            guard selected else { return }
            _ = self.applyPersistedBranchIfCurrent(
                conversationId: conversationId,
                state: state,
                store: store
            )
        }
    }

    /// Branch persistence may complete after the user has selected another
    /// conversation. Keep that write in its owner document, but never replace
    /// the visible timeline or start generation for the newly selected chat.
    @discardableResult
    private func applyPersistedBranchIfCurrent(
        conversationId: KotlinUuid,
        state: ChatConversationRunState,
        store: IOSConversationStore
    ) -> Bool {
        guard state.conversationId == conversationId,
              isCurrentConversation(conversationId),
              store.currentConversation?.id == conversationId else {
            return false
        }
        state.messages = store.currentMessages
        retireOrphanedTaskSlotsAfterBranchChange(in: runRegistry.current(for: conversationId))
        refreshIntelligentUIReceipts(messages: state.messages, conversationID: conversationId.toHexDashString())
        bumpMessageRevision(reason: .branchChange)
        return true
    }

    /// Variant info for the UI (to render `< n/m >` when a node has siblings).
    func variantInfo(atMessageIndex index: Int) -> IOSConversationStore.VariantInfo? {
        conversationStore?.variantInfo(forMessageIndex: index)
    }

    func messageIndex(forMessageId messageId: String) -> Int? {
        messages.firstIndex { ChatMessageProjector.messageId(for: $0) == messageId }
    }

    func regenerate(messageId: String) {
        guard let index = messageIndex(forMessageId: messageId) else { return }
        regenerate(atMessageIndex: index)
    }

    func deleteMessage(messageId: String) {
        guard !rejectIntelligentUISubmissionMutationIfNeeded(),
              !rejectVisionRecognitionMutationIfNeeded(),
              !isGenerationActive,
              !currentConversationIsOrchestratedChild,
              let store = conversationStore,
              let conversation = store.currentConversation else { return }
        let conversationId = conversation.id
        let state = currentRun.state
        if state.pendingDeleteMessageCount == 0, rejectMessageMutationIfNeeded() {
            return
        }
        guard messageIndex(forMessageId: messageId) != nil else { return }
        clearMessageMutationPendingErrorIfNeeded(for: conversationId)
        let previousDelete = state.messageDeletionTail
        state.pendingDeleteMessageCount += 1
        let task = Task { @MainActor [weak self] in
            defer {
                state.pendingDeleteMessageCount = max(0, state.pendingDeleteMessageCount - 1)
                self?.clearMessageMutationPendingErrorIfNeeded(for: conversationId)
            }
            await previousDelete?.value
            if let pendingSave = state.messagePersistenceTail {
                _ = await pendingSave.value
            }
            guard let self else { return }
            let deleted = await store.deleteMessage(
                messageId: messageId,
                conversationId: conversationId
            ) { removedIDs in
                self.removeDeletedFollowups(removedIDs, from: state)
            }
            guard deleted else { return }
            _ = self.applyPersistedBranchIfCurrent(
                conversationId: conversationId,
                state: state,
                store: store
            )
        }
        state.messageDeletionTail = task
    }

    func selectVariant(messageId: String, variantIndex: Int) {
        guard let index = messageIndex(forMessageId: messageId) else { return }
        selectVariant(messageIndex: index, variantIndex: variantIndex)
    }

#if DEBUG
    func generateResponseForTesting(inputDigest: String, conversationId: KotlinUuid?) {
        generateResponse(inputDigest: inputDigest, conversationId: conversationId)
    }

    /// 工具循环边界的 VM 队列语义：mailbox 先于 steer。
    func nextRoundMessagesAfterMailboxAndSteerConsumptionForTesting(
        baseMessages: [UIMessage]
    ) async -> [UIMessage] {
        let mailboxMessages = await drainMailbox(conversationId: currentConversationId)
        let steerMessages = await drainSteerQueue(conversationId: currentConversationId)
        return baseMessages + mailboxMessages + steerMessages
    }

    func drainMailboxAtNewRunHeadForTesting(
        conversationId: KotlinUuid?,
        displayMessagesOverride: [UIMessage]?
    ) async -> [UIMessage] {
        guard displayMessagesOverride == nil else { return [] }
        return await drainMailbox(conversationId: conversationId)
    }

    func shouldApplyVisionRecognitionResultForTesting(
        conversationId: KotlinUuid?,
        userMessageId: String
    ) -> Bool {
        shouldApplyVisionRecognitionResult(conversationId: conversationId, userMessageId: userMessageId)
    }

    func applyVisionRecognitionFailureForTesting(
        message: String,
        conversationId: KotlinUuid?,
        userMessageId: String
    ) async {
        await applyVisionRecognitionFailure(
            message: message,
            conversationId: conversationId,
            userMessageId: userMessageId
        )
    }

    func applyVisionRecognitionSuccessForTesting(
        conversationId: KotlinUuid?,
        userMessageId: String
    ) {
        guard shouldApplyVisionRecognitionResult(conversationId: conversationId, userMessageId: userMessageId) else { return }
        clearVisionRecognitionPendingPrompt()
    }
#endif

    private func regenerateDigestSeed() -> String {
        messages.last(where: { $0.role == MessageRole.user })?.toText() ?? ""
    }

    // MARK: - Private

}
