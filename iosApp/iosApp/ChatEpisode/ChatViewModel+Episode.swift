import Foundation
import SwiftUI
@preconcurrency import Shared

extension ChatViewModel {

    /// Manual `✦ 新话题` entrypoint for the single-stream companion timeline.
    /// - Seals the current active messages into an archived `Episode` and inserts a lightweight divider.
    /// - Idempotent: returns `false` without inserting duplicate dividers when the stream is empty
    ///   or already sitting at an empty Episode boundary.
    /// - Triggers low-priority silent background distillation into memory/portrait when `>= 2` Q&A turns were completed
    ///   (skipped on execution lines).
    @discardableResult
    func startNewEpisode(
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0),
        isExecutionLine: Bool = false,
        episodeStore: ChatEpisodeStore = .shared,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        IOSPhoneAutomationLines.shared.cancelPendingContinuation()
        guard !currentConversationIsOrchestratedChild else { return false }
        guard let conversationId = currentConversationId else { return false }
        let conversationKey = conversationId.toHexDashString()
        if let storage = conversationStore?.storage {
            episodeStore.bindStorage(storage, for: conversationKey)
        }

        // Idempotency guard: never insert a duplicate divider if already at an empty boundary.
        guard !episodeStore.isAtEmptyBoundary(
            conversationId: conversationKey,
            messages: messages
        ) else {
            invalidateSuggestionRequest()
            chatSuggestions = []
            return false
        }

        let episodeSlice = episodeStore.unsealedNonSystemMessages(
            for: conversationKey,
            in: messages
        )
        guard let sealed = episodeStore.sealCurrentEpisodeIfNeeded(
            conversationId: conversationKey,
            messages: messages,
            reason: .manualNewTopic,
            nowMillis: nowMillis,
            isExecutionLine: isExecutionLine
        ) else {
            return false
        }

        invalidateSuggestionRequest()
        chatSuggestions = []
        refreshContextCompactBoundaries()
        bumpMessageRevision(reason: .settingsRefresh)

        if !isExecutionLine && sealed.sealReason.allowsBackgroundDistillation {
            let memoryMode = conversationStore?.currentConversation?.memoryMode ?? .enabled
            ChatEpisodeDistiller.shared.scheduleDistillationIfEligible(
                episode: sealed,
                episodeMessages: episodeSlice,
                sharedSettings: sharedSettings,
                conversationMemoryMode: memoryMode,
                onDigestUpdated: { [weak self] in
                    guard let self, self.currentConversationId == conversationId else { return }
                    self.refreshContextCompactBoundaries()
                }
            )
            episodeStore.postProactiveEpisodeSealedNotificationIfNeeded(
                episode: sealed,
                isExecutionLine: false,
                notificationCenter: notificationCenter
            )
        }
        return true
    }

    /// Unified automatic Episode sealing entrypoint (§3.2), called before appending a new user-side turn
    /// (user send, scheduled wake marker, bot relay) or when opening a legacy conversation (`conversationOpen`).
    ///
    /// Rules checked in order:
    /// - `conversationOpen`: one-shot `legacyBackfill` when active hot zone exceeds 400 nodes (no distillation, no proactive notification).
    /// - `crossDay`: ordinary conversations only (local date changed and elapsed gap `>= 30m`).
    /// - `idleTimeout`: ordinary conversations only (elapsed gap `> 3h`; dedicated automation lines & execution lines exempt).
    /// - `turnThreshold`: ALL conversations (including dedicated & execution lines) at `>= 40` effective turns.
    /// - `tokenThreshold`: ALL conversations at `>= min(24k, compactionTrigger * 0.6)` estimated hot-zone tokens.
    @discardableResult
    func sealActiveEpisodeIfNeeded(
        trigger: ChatEpisodeAutoSealTrigger = .userSend,
        incomingMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0),
        conversationId targetConversationId: KotlinUuid? = nil,
        messages overrideMessages: [UIMessage]? = nil,
        isExecutionLine: Bool = false,
        conversationMemoryMode: ConversationMemoryMode? = nil,
        automationLines: IOSPhoneAutomationLines = .shared,
        episodeStore: ChatEpisodeStore = .shared,
        calendar: Calendar = .current,
        notificationCenter: NotificationCenter = .default
    ) -> ChatEpisodeRecord? {
        guard let conversationId = targetConversationId ?? currentConversationId else {
            return nil
        }
        let isCurrent = conversationId == currentConversationId
        let isExecutionLine = isExecutionLine || conversationStore?.isExecutionLine(conversationId) == true
        if isCurrent && currentConversationIsOrchestratedChild {
            return nil
        }
        let conversationKey = conversationId.toHexDashString()
        if let storage = conversationStore?.storage {
            episodeStore.bindStorage(storage, for: conversationKey)
        }
        let targetMessages = overrideMessages ?? messages

        if trigger == .conversationOpen {
            guard let backfilled = episodeStore.sealLegacyBackfillIfNeeded(
                conversationId: conversationKey,
                messages: targetMessages,
                nowMillis: incomingMillis
            ) else {
                return nil
            }
            if isCurrent {
                refreshContextCompactBoundaries()
            }
            return backfilled
        }

        // Dedicated automation lines and execution lines are exempt from time-based splits (`idleTimeout` / `crossDay`),
        // but still enforce `turnThreshold` and `tokenThreshold` to prevent unbounded hot-zone growth (§3.2).
        let exemptFromTimeSplits = isExecutionLine
            || automationLines.keepsContextForNextRequest(conversationID: conversationKey)
        let tokenThreshold = resolvedEpisodeTokenThreshold()

        guard let reason = episodeStore.evaluateAutoSealReason(
            conversationId: conversationKey,
            existingMessages: targetMessages,
            incomingMillis: incomingMillis,
            exemptFromTimeSplits: exemptFromTimeSplits,
            tokenThreshold: tokenThreshold,
            calendar: calendar
        ) else {
            return nil
        }

        let episodeSlice = episodeStore.unsealedNonSystemMessages(
            for: conversationKey,
            in: targetMessages
        )
        guard let sealed = episodeStore.sealCurrentEpisodeIfNeeded(
            conversationId: conversationKey,
            messages: targetMessages,
            reason: reason,
            nowMillis: incomingMillis,
            isExecutionLine: isExecutionLine
        ) else {
            return nil
        }

        if isCurrent {
            refreshContextCompactBoundaries()
        }

        if !isExecutionLine && reason.allowsBackgroundDistillation {
            let memoryMode = conversationMemoryMode
                ?? (isCurrent ? conversationStore?.currentConversation?.memoryMode : nil)
                ?? .enabled
            ChatEpisodeDistiller.shared.scheduleDistillationIfEligible(
                episode: sealed,
                episodeMessages: episodeSlice,
                sharedSettings: sharedSettings,
                conversationMemoryMode: memoryMode,
                onDigestUpdated: { [weak self] in
                    guard let self, self.currentConversationId == conversationId else { return }
                    self.refreshContextCompactBoundaries()
                }
            )
            episodeStore.postProactiveEpisodeSealedNotificationIfNeeded(
                episode: sealed,
                isExecutionLine: false,
                notificationCenter: notificationCenter
            )
        }
        return sealed
    }

    /// Hydrates episodes from SQLite and performs one-shot `legacyBackfill` if the opened conversation
    /// has more than 400 unsealed nodes (including when `loadHotWindow` capped the in-memory window at 400).
    @discardableResult
    func ensureEpisodesLoadedAndBackfillIfNeeded(
        conversationId targetConversationId: KotlinUuid? = nil,
        episodeStore: ChatEpisodeStore = .shared,
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) async -> ChatEpisodeRecord? {
        guard let conversationId = targetConversationId ?? currentConversationId,
              let store = conversationStore else {
            return nil
        }
        let isCurrent = conversationId == currentConversationId
        if isCurrent && currentConversationIsOrchestratedChild {
            return nil
        }
        let conversationKey = conversationId.toHexDashString()
        let windowStartSeq = store.windowStartSeq(for: conversationId)
        let hasOlder = store.hasOlder(for: conversationId)
        let hotMessages = isCurrent ? messages : (await store.messages(for: conversationId) ?? [])

        let backfilled = await episodeStore.sealLegacyBackfillFromStorageIfNeeded(
            conversationId: conversationKey,
            hotWindowMessages: hotMessages,
            windowStartSeq: windowStartSeq,
            hasOlder: hasOlder,
            storage: store.storage,
            nowMillis: nowMillis
        )
        if conversationStore === store, currentConversationId == conversationId {
            refreshContextCompactBoundaries()
        }
        return backfilled
    }

    /// Compatibility wrapper for callers/tests invoking the prior idle-gap entrypoint;
    /// delegates directly to `sealActiveEpisodeIfNeeded(trigger: .userSend, incomingMillis:)`.
    @discardableResult
    func sealActiveEpisodeForIdleGapIfNeeded(
        incomingTimestampMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0),
        automationLines: IOSPhoneAutomationLines = .shared
    ) -> ChatEpisodeRecord? {
        sealActiveEpisodeIfNeeded(
            trigger: .userSend,
            incomingMillis: incomingTimestampMillis,
            automationLines: automationLines
        )
    }

    /// Computes `min(24_000, compactionTriggerTokens * 0.6)` for the current model and compaction settings (§3.2).
    func resolvedEpisodeTokenThreshold() -> Int {
        let model = sharedSettings.snapshot.getCurrentChatModel()
        let modelId = model?.modelId ?? ""
        let contextWindow = ChatContextSnapshot.resolvedContextWindowTokens(
            modelWindow: model?.contextWindowTokens.map { Int(truncating: $0) },
            modelId: modelId
        ) ?? Int(ChatContextSnapshot.defaultContextWindowTokens)
        let rawForceRatio = Double(sharedSettings.snapshot.agentRuntime.contextCompaction.forceRatio)
        let effectiveRatio = rawForceRatio > 0 ? rawForceRatio : 0.85
        let compactionTrigger = max(1, Int(Double(contextWindow) * effectiveRatio))
        let scaled = max(1, Int(Double(compactionTrigger) * ChatEpisodeConstants.tokenThresholdCompactionRatio))
        return min(ChatEpisodeConstants.maxTokenThreshold, scaled)
    }

    /// Records the authoritative wall-clock timestamp for a newly appended message so gap & cross-day checks remain exact.
    func recordEpisodeMessageTimestamp(
        _ message: UIMessage,
        conversationId: KotlinUuid?,
        timestampMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) {
        guard let conversationId else { return }
        let conversationKey = conversationId.toHexDashString()
        if let storage = conversationStore?.storage {
            ChatEpisodeStore.shared.bindStorage(storage, for: conversationKey)
        }
        ChatEpisodeStore.shared.recordMessageTimestamp(
            conversationId: conversationKey,
            messageId: ChatMessageProjector.messageId(for: message),
            timestampMillis: timestampMillis
        )
    }
}
