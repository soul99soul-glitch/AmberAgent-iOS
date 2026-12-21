import Foundation
@preconcurrency import Shared

/// Bridges `BotCollaborationCoordinator` to `ChatViewModel` + `IOSConversationStore` so
/// cross-bot turns run through the real iOS chat kernel, persist cleanly to each bot's
/// dedicated conversation, and resolve strictly with the assistant reply produced by that turn.
@MainActor
final class ChatBotCollaborationRunner {
    static let shared = ChatBotCollaborationRunner()

    private var terminalContinuations: [String: CheckedContinuation<BotMessageTurnOutcome, Never>] = [:]
    private weak var chatViewModel: ChatViewModel?
    private weak var conversationStore: IOSConversationStore?

    func attach(chatViewModel: ChatViewModel, conversationStore: IOSConversationStore) {
        self.chatViewModel = chatViewModel
        self.conversationStore = conversationStore
        let queue = BotPerTargetDispatchQueue(
            externalBusyCheck: { [weak chatViewModel] conversationId in
                guard let chatViewModel,
                      let uuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(conversationId) else {
                    return false
                }
                if let run = chatViewModel.runRegistry.run(for: uuid) {
                    return run.hasActiveOrQueuedTask || run.state.isLoading
                }
                return false
            },
            turnRunner: { [weak self] targetConversationId, messageText, metadata in
                guard let self else {
                    return BotMessageTurnOutcome(succeeded: false)
                }
                return await self.executeTurn(
                    targetConversationId: targetConversationId,
                    messageText: messageText,
                    metadata: metadata
                )
            }
        )
        BotCollaborationCoordinator.shared.attach(
            mainConversationIdProvider: { [weak conversationStore] in
                if let currentId = conversationStore?.currentConversation?.id.toHexDashString().lowercased(),
                   !SpecialistBotStore.shared.isSpecialistBotConversation(currentId) {
                    return currentId
                }
                if let remembered = SpecialistBotStore.shared.mainConversationId,
                   !SpecialistBotStore.shared.isSpecialistBotConversation(remembered) {
                    return remembered
                }
                return nil
            },
            dispatcher: queue
        )
    }

    func rebindQueuedTurn(from previousRunId: String, to runId: String) {
        if let continuation = terminalContinuations.removeValue(forKey: previousRunId) {
            terminalContinuations[runId] = continuation
        }
    }

    func failTurn(runId: String) {
        terminalContinuations.removeValue(forKey: runId)?.resume(returning: BotMessageTurnOutcome(succeeded: false))
    }

    func isAwaitingTurn(runId: String) -> Bool {
        terminalContinuations[runId] != nil
    }

    /// Called from `ChatRunTerminalCommit` whenever a local chat run reaches a terminal state.
    func notifyRunTerminated(
        runId: String,
        conversationId: String?,
        succeeded: Bool,
        messages: [UIMessage],
        baselineMessageIds: Set<String>
    ) {
        guard succeeded else { return failTurn(runId: runId) }
        let newAssistant = messages.last { msg in
            msg.role == MessageRole.assistant
                && !baselineMessageIds.contains(ChatMessageProjector.messageId(for: msg))
        }
        if let conversationId, let id = KotlinUuid.companion.parseOrNull(uuidString: conversationId) {
            MacGatewayStore.shared.chatSync.enqueueCompleted(messages, excluding: baselineMessageIds, in: id, gateway: .shared)
        }
        let replyText = newAssistant.flatMap { message -> String? in
            guard !ChatViewModel.isLocalGenerationError(message) else { return nil }
            let text = message.plainDisplayText().trimmingCharacters(in: .whitespacesAndNewlines)
            if let card = message.parts.compactMap({ $0 as? UIMessagePart.MiniApp }).first {
                return "\(text)\nappId: \(card.appId)"
            }
            return text
        }
        let assistantId = newAssistant.map(ChatMessageProjector.messageId(for:))

        // Record unread / preview for any completed turn in a Specialist Bot conversation.
        if let conversationId,
           let newAssistant,
           let replyText, !replyText.isEmpty,
           SpecialistBotStore.shared.isSpecialistBotConversation(conversationId) {
            _ = SpecialistBotStore.shared.recordIncomingReply(
                conversationId: conversationId,
                preview: replyText,
                timestampMs: ChatContextSnapshot.epochMillis(from: newAssistant.finishedAt ?? newAssistant.createdAt),
                messageId: assistantId
            )
        }

        if let continuation = terminalContinuations.removeValue(forKey: runId) {
            let outcome = BotMessageTurnOutcome(
                succeeded: !(replyText?.isEmpty ?? true),
                replyText: replyText
            )
            continuation.resume(returning: outcome)
        }
    }

    private func executeTurn(
        targetConversationId: String,
        messageText: String,
        metadata: [String: String]
    ) async -> BotMessageTurnOutcome {
        guard let chatViewModel,
              let store = conversationStore,
              let targetUuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(targetConversationId) else {
            return BotMessageTurnOutcome(succeeded: false)
        }
        let targetBot = SpecialistBotStore.shared.findByConversationId(targetConversationId)
        if let expectedBotId = metadata[BotCollaborationToolCatalog.relayTargetBotIdMetadataKey],
           targetBot?.id != expectedBotId {
            return BotMessageTurnOutcome(succeeded: false)
        }
        guard let ensured = await store.ensureConversation(
            id: targetUuid,
            title: targetBot?.name ?? ""
        ) else {
            return BotMessageTurnOutcome(succeeded: false)
        }

        // Wait briefly if a foreground turn on the exact same conversation is already in progress.
        let run = chatViewModel.runRegistry.current(for: targetUuid)
        let state = run.state
        var waitedMs = 0
        while (run.hasActiveOrQueuedTask || state.isLoading || store.isMessageMutationInProgress(for: targetUuid)),
              waitedMs < 60_000 {
            try? await Task.sleep(for: .milliseconds(250))
            waitedMs += 250
        }
        guard !Task.isCancelled,
              !run.hasActiveOrQueuedTask,
              !state.isLoading,
              !store.isMessageMutationInProgress(for: targetUuid),
              targetBot.map({ SpecialistBotStore.shared.findById($0.id) != nil }) ?? true else {
            return BotMessageTurnOutcome(succeeded: false)
        }

        await ChatEpisodeStore.shared.loadIfNeeded(
            conversationId: targetUuid.toHexDashString(),
            storage: store.storage,
            windowStartSeq: store.windowStartSeq(for: targetUuid)
        )
        guard !Task.isCancelled, !run.hasActiveOrQueuedTask, !state.isLoading,
              let provider = chatViewModel.makeProviderSetting() else {
            return BotMessageTurnOutcome(succeeded: false)
        }

        let baseline = store.writeBaseline(for: targetUuid)
        let storedMessages: [UIMessage]
        if store.currentConversation?.id == targetUuid {
            storedMessages = state.messages.isEmpty ? ensured.currentMessages : state.messages
        } else {
            storedMessages = (await store.messages(for: targetUuid)) ?? ensured.currentMessages
        }

        _ = chatViewModel.sealActiveEpisodeIfNeeded(
            trigger: .botRelay,
            incomingMillis: Int64(Date().timeIntervalSince1970 * 1_000.0),
            conversationId: targetUuid,
            messages: storedMessages,
            conversationMemoryMode: ensured.memoryMode
        )
        guard SpecialistBotStore.shared.findByConversationId(targetConversationId)?.id == targetBot?.id else {
            return BotMessageTurnOutcome(succeeded: false)
        }
        let relayMessage = Self.makeRelayUserMessage(text: messageText, metadata: metadata)
        let snapshot = storedMessages + [relayMessage]
        let didPersist = await chatViewModel.persistMessagesSnapshot(
            snapshot,
            targetConversationId: targetUuid,
            pendingRegeneration: nil,
            store: store,
            writeBaseline: baseline,
            state: state
        )
        guard didPersist else {
            return BotMessageTurnOutcome(succeeded: false)
        }

        state.messages = snapshot
        if chatViewModel.currentConversationId == targetUuid {
            chatViewModel.bumpMessageRevision(reason: .userAppend)
        }

        let params = chatViewModel.makeTextGenerationParams(
            includePhoneControlTools: false,
            state: state
        )
        let anchorId = ChatMessageProjector.messageId(for: relayMessage)
        let inputDigest = chatInputDigest(for: messageText)
        let slot = ChatAsyncTaskSlot(
            conversationId: targetUuid,
            inputDigest: inputDigest,
            anchorUserMessageId: anchorId,
            phoneControlUserInitiated: false,
            providerSetting: provider,
            params: params,
            toolExposureBridge: state.toolExposureBridge,
            recipeCatalogSnapshot: chatViewModel.lastAssembledDynamicToolSnapshot,
            baselineMessages: snapshot
        )

        return await withCheckedContinuation { continuation in
            let assignedRunId = chatViewModel.startOrEnqueueTaskSlot(slot, in: run)
            terminalContinuations[assignedRunId] = continuation
        }
    }

    nonisolated static func makeRelayUserMessage(text: String, metadata: [String: String]) -> UIMessage {
        let seed = UIMessage.companion.user(prompt: "")
        var jsonMeta: [String: Kotlinx_serialization_jsonJsonElement] = [:]
        for (key, value) in metadata {
            if let data = try? JSONEncoder().encode(value),
               let literal = String(data: data, encoding: .utf8) {
                jsonMeta[key] = Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: literal)
            }
        }
        let part = IosToolOutputJsonBridge.shared.textPart(text: text, metadata: jsonMeta)
        return UIMessage(
            id: seed.id,
            role: seed.role,
            parts: [part],
            annotations: seed.annotations,
            createdAt: seed.createdAt,
            finishedAt: seed.finishedAt,
            modelId: seed.modelId,
            usage: seed.usage,
            translation: seed.translation
        )
    }
}
