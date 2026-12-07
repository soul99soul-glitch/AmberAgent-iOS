import Foundation
@preconcurrency import Shared

/// Owns the snapshot/CAS/variant transaction for one conversation's run.
@MainActor
enum ChatConversationPersistence {
    static func commit(
        _ snapshot: [UIMessage],
        targetConversationId: KotlinUuid?,
        pendingRegeneration: PendingAssistantRegeneration?,
        store: IOSConversationStore?,
        writeBaseline: IOSConversationWriteBaseline?,
        state: ChatConversationRunState,
        isCurrentConversation: (KotlinUuid?) -> Bool,
        onBranchApplied: () -> Void
    ) async -> Bool {
        guard let store else { return true }
        if let pendingRegeneration,
           let targetConversationId,
           String(describing: targetConversationId) == String(describing: pendingRegeneration.conversationId) {
            guard let storedMessages = await store.messages(for: targetConversationId) else { return false }
            let generatedSuffix: [UIMessage] = pendingRegeneration.generatedMessageIndex >= 0 &&
                pendingRegeneration.generatedMessageIndex < snapshot.count
                ? Array(snapshot[pendingRegeneration.generatedMessageIndex...])
                : []
            let saved: Bool
            if let errorMessage = generatedSuffix.first(where: ChatViewModel.isLocalGenerationError) {
                saved = await store.save(
                    messages: storedMessages + [errorMessage],
                    to: targetConversationId,
                    ifUnchangedSince: writeBaseline
                )
            } else if let regeneratedIndex = generatedSuffix.lastIndex(where: ChatViewModel.isRegeneratedAnswerCandidate) {
                saved = await store.appendVariantAndTruncateAfter(
                    messageIndex: pendingRegeneration.targetMessageIndex,
                    message: generatedSuffix[regeneratedIndex],
                    trailingMessages: Array(generatedSuffix.dropFirst(regeneratedIndex + 1)),
                    conversationId: targetConversationId
                )
            } else if let outputLimitNotice = generatedSuffix.last(where: ChatViewModel.isOutputLimitNotice) {
                saved = await store.save(
                    messages: storedMessages + [outputLimitNotice],
                    to: targetConversationId,
                    ifUnchangedSince: writeBaseline
                )
            } else {
                saved = false
            }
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
