import Foundation
@preconcurrency import Shared

/// Owns the snapshot/CAS/variant transaction for one conversation's run.
@MainActor
enum ChatConversationPersistence {
    static func commit(
        _ snapshot: [UIMessage],
        targetConversationId: KotlinUuid?,
        pendingRegeneration: PendingAssistantRegeneration?,
        regenerationOutput: [UIMessage]? = nil,
        regenerationSlot: ChatAsyncTaskSlot? = nil,
        store: IOSConversationStore?,
        writeBaseline: IOSConversationWriteBaseline?,
        state: ChatConversationRunState,
        isCurrentConversation: (KotlinUuid?) -> Bool,
        onBranchApplied: () -> Void
    ) async -> Bool {
        guard let store else { return true }
        if let pending = pendingRegeneration, let targetConversationId,
           targetConversationId == pending.conversationId {
            // Only the owning slot supplies an answer. Interjections and independent
            // replies belong after the branch, even when they finish first.
            guard let anchor = snapshot.firstIndex(where: { $0.id == pending.precedingUserId }) else { return false }
            let owned = regenerationSlot?.generatedMessageIds
                ?? Set((regenerationOutput ?? []).map(ChatMessageProjector.messageId(for:)))
            let additions = snapshot[(anchor + 1)...].filter {
                $0.role == .user || !owned.contains(ChatMessageProjector.messageId(for: $0))
            }
            let error = regenerationOutput?.first(where: ChatViewModel.isLocalGenerationError)
            let notice = regenerationOutput?.last(where: ChatViewModel.isOutputLimitNotice)
            let saved: Bool
            if error == nil, let answer = regenerationOutput?.last(where: ChatViewModel.isRegeneratedAnswerCandidate) {
                saved = await store.appendVariantAndTruncateAfter(
                    regeneration: pending, message: answer,
                    trailingMessages: [notice].compactMap { $0 } + additions,
                    conversationId: targetConversationId
                )
            } else {
                guard let (stored, baseline) = await store.messagesForAppend(for: targetConversationId) else { return false }
                let existing = Set(stored.map(\.id))
                let extra = ([error ?? notice].compactMap { $0 } + additions).filter { !existing.contains($0.id) }
                if extra.isEmpty {
                    saved = regenerationOutput == nil || !additions.isEmpty || regenerationSlot?.host?.isCommittingCancellation == true
                } else {
                    saved = await store.save(messages: stored + extra, to: targetConversationId, ifUnchangedSince: baseline)
                }
            }
            guard regenerationOutput != nil else { return saved }
            state.pendingAssistantRegeneration = nil
            if let persistedMessages = await store.messages(for: targetConversationId) {
                state.messages = persistedMessages
                if isCurrentConversation(targetConversationId) {
                    onBranchApplied()
                }
            }
            return saved
        }
        if let targetConversationId {
            guard let persistedMessages = await store.saveReturningPersistedMessages(
                messages: snapshot,
                to: targetConversationId,
                ifUnchangedSince: writeBaseline
            ) else {
                return false
            }
            syncExternalizedReferences(
                snapshot: snapshot,
                persistedMessages: persistedMessages,
                into: state
            )
            return true
        }
        return true
    }

    /// Writes back `UIMessage` instances replaced by storage during inline→blob externalization
    /// (`amber-blob://` lazy refs) into live `state.messages`, only when the live entry still holds
    /// the exact `UIMessage` reference sent in `snapshot` so concurrent streaming deltas are never clobbered.
    private static func syncExternalizedReferences(
        snapshot: [UIMessage],
        persistedMessages: [UIMessage],
        into state: ChatConversationRunState
    ) {
        guard !snapshot.isEmpty, !persistedMessages.isEmpty else { return }
        var snapshotByID: [KotlinUuid: UIMessage] = [:]
        snapshotByID.reserveCapacity(snapshot.count)
        for msg in snapshot {
            snapshotByID[msg.id] = msg
        }
        var replacements: [KotlinUuid: (expectedOld: UIMessage, persisted: UIMessage)] = [:]
        for persisted in persistedMessages {
            if let sent = snapshotByID[persisted.id], sent !== persisted {
                replacements[persisted.id] = (sent, persisted)
            }
        }
        guard !replacements.isEmpty else { return }

        var updated = state.messages
        var didReplace = false
        for index in updated.indices {
            let live = updated[index]
            if let pair = replacements[live.id], live === pair.expectedOld {
                updated[index] = pair.persisted
                didReplace = true
            }
        }
        if didReplace {
            state.messages = updated
        }
    }
}
