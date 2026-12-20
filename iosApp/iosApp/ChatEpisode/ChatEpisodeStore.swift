import Foundation
@preconcurrency import Shared

/// Manages Episode topic boundaries, automatic sealing, and SQLite-backed persistence per conversation.
/// In-memory cached on `@MainActor` so timeline projection and prompt assembly never perform disk I/O on render paths;
/// SQLite reads/writes happen asynchronously through KMP `SqliteConversationStorage` (with synchronous flush hook for tests).
@MainActor
final class ChatEpisodeStore {
    static let shared = ChatEpisodeStore()
    static let maxCachedNonActiveConversations = 12

    private struct EffectiveTurnCacheEntry {
        let count: Int
        let firstMessageId: String?
        let lastMessageId: String?
        let lastMessageRef: ObjectIdentifier?
        let awaitingAssistant: Bool
        let completedTurns: Int
    }

    private let legacySidecarDirectoryURL: URL
    private let defaultStorage: SqliteConversationStorage?
    private let maxCachedNonActiveConversations: Int
    private var storageByConversation: [String: SqliteConversationStorage] = [:]
    private var cache: [String: ChatEpisodeLedger] = [:]
    /// Cached `messageId -> sqlite seq` per conversation for seq-based boundary resolution (§3.1).
    private var messageSeqByConversation: [String: [String: Int64]] = [:]
    /// Lowest `fromSeq` already covered in `messageSeqByConversation[key]`.
    private var seqCoverageStartByConversation: [String: Int64] = [:]
    private var loadedFromSQLite: Set<String> = []
    private var inFlightLoads: [String: Task<Void, Never>] = [:]
    private var pendingWriteTask: Task<Void, Never>?
    /// LRU order for cached conversations (oldest at index 0, most recently accessed at end).
    private var lruOrder: [String] = []
    private var activeConversationKey: String?
    /// Cached hot-zone `countEffectiveTurns` state keyed by conversation key so send frames avoid rescanning 400 nodes.
    private var effectiveTurnCountCache: [String: EffectiveTurnCacheEntry] = [:]
    /// Monotonically incremented whenever any Episode is sealed, hydrated, updated, or deleted so cached prompt indices invalidate cheaply.
    private(set) var mutationRevision: UInt64 = 0

    internal var cachedConversationCount: Int { cache.count }
    internal var cachedConversationKeys: Set<String> { Set(cache.keys) }

#if DEBUG
    private(set) var seqRangeQueriesForTesting: Int = 0
    private(set) var effectiveTurnFullScansForTesting: Int = 0
#endif

    init(
        storage: SqliteConversationStorage? = nil,
        baseDirectoryURL: URL? = nil,
        maxCachedNonActiveConversations: Int = ChatEpisodeStore.maxCachedNonActiveConversations
    ) {
        self.maxCachedNonActiveConversations = max(0, maxCachedNonActiveConversations)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if let baseDirectoryURL {
            self.legacySidecarDirectoryURL = baseDirectoryURL
            self.defaultStorage = storage
        } else {
            self.legacySidecarDirectoryURL = documents.appendingPathComponent("conversation-episodes", isDirectory: true)
            if let storage {
                self.defaultStorage = storage
            } else {
                let conversationsDir = documents.appendingPathComponent("conversations", isDirectory: true)
                try? FileManager.default.createDirectory(at: conversationsDir, withIntermediateDirectories: true)
                self.defaultStorage = SqliteConversationStorage(baseDir: ConversationFile(path: conversationsDir.path))
            }
        }
    }

    /// Marks the currently focused conversation so LRU & memory-pressure eviction always retain it.
    func setActiveConversation(_ conversationId: String?) {
        let key = normalizedKey(conversationId)
        activeConversationKey = key
        if let key, cache[key] != nil {
            touchLRU(key)
        }
        evictOverflowIfNeeded()
    }

    /// Evicts cached ledgers, timestamp maps, seq maps, and turn-count caches for non-active conversations
    /// under memory pressure. Evicted entries rehydrate transparently from SQLite on next access.
    func handleMemoryWarning(preservingConversationId: String? = nil) {
        let preserved = normalizedKey(preservingConversationId) ?? activeConversationKey
        let evictable = Array(cache.keys).filter { key in
            key != preserved && inFlightLoads[key] == nil && resolvedStorage(for: key) != nil
        }
        for key in evictable {
            evictInMemoryEntry(for: key)
        }
        if let preserved {
            effectiveTurnCountCache = effectiveTurnCountCache.filter { $0.key == preserved }
        } else {
            effectiveTurnCountCache.removeAll()
        }
    }

    /// Associates a specific `SqliteConversationStorage` instance with `conversationId`
    /// (ensures isolated test stores write to their own SQLite DB rather than the default app DB).
    func bindStorage(_ storage: SqliteConversationStorage, for conversationId: String?) {
        guard let key = normalizedKey(conversationId) else { return }
        if storageByConversation[key] !== storage {
            storageByConversation[key] = storage
            inFlightLoads.removeValue(forKey: key)?.cancel()
            loadedFromSQLite.remove(key)
            seqCoverageStartByConversation.removeValue(forKey: key)
        }
    }

    // MARK: - SQLite Hydration & One-Time Sidecar Migration (§3.1)

    /// Loads episodes, timestamps, and hot-window message seqs from SQLite for `conversationId`.
    /// If SQLite has no episodes yet and a legacy `conversation-episodes/{id}.json` sidecar exists,
    /// performs a one-time idempotent import into SQLite and renames the sidecar to `.imported` (never deletes it).
    func loadIfNeeded(
        conversationId: String?,
        storage overrideStorage: SqliteConversationStorage? = nil,
        windowStartSeq: Int64? = nil
    ) async {
        guard let key = normalizedKey(conversationId),
              let uuid = parseUuid(key) else { return }
        if let overrideStorage {
            bindStorage(overrideStorage, for: key)
        }
        guard let targetStorage = resolvedStorage(for: key) else { return }

        if let existingTask = inFlightLoads[key] {
            await existingTask.value
            guard !existingTask.isCancelled, !Task.isCancelled else { return }
        }
        if loadedFromSQLite.contains(key) {
            touchLRU(key)
            if let windowStartSeq,
               windowStartSeq != Int64.min,
               !(cache[key]?.episodes.isEmpty ?? true) {
                let effectiveStart = max(0, windowStartSeq)
                let alreadyCovered = seqCoverageStartByConversation[key].map { $0 <= effectiveStart } ?? false
                if !alreadyCovered {
                    await refreshMessageSeqs(
                        for: key,
                        uuid: uuid,
                        storage: targetStorage,
                        fromSeq: effectiveStart
                    )
                }
            }
            return
        }

        let sidecarDirectory = legacySidecarDirectoryURL
        let loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.inFlightLoads[key] = nil
                    self.evictOverflowIfNeeded()
                }
            }
            await self.performSQLiteLoad(
                key: key,
                uuid: uuid,
                storage: targetStorage,
                sidecarDirectory: sidecarDirectory,
                windowStartSeq: windowStartSeq
            )
        }
        inFlightLoads[key] = loadTask
        await loadTask.value
    }

    /// Refreshes cached `messageId -> seq` entries for `conversationId` from SQLite (e.g., after persisting or reloading a window).
    func syncMessageSeqs(
        for conversationId: String?,
        storage overrideStorage: SqliteConversationStorage? = nil,
        fromSeq: Int64 = 0
    ) async {
        guard let key = normalizedKey(conversationId),
              let uuid = parseUuid(key) else { return }
        if let overrideStorage {
            bindStorage(overrideStorage, for: key)
        }
        guard let targetStorage = resolvedStorage(for: key) else { return }
        await refreshMessageSeqs(for: key, uuid: uuid, storage: targetStorage, fromSeq: max(0, fromSeq))
    }

    // MARK: - Querying Episodes & Active Window Boundaries

    func episodes(for conversationId: String?) -> [ChatEpisodeRecord] {
        guard let key = normalizedKey(conversationId) else { return [] }
        scheduleBackgroundHydrationIfNeeded(for: key)
        return ledger(for: key).episodes
    }

    func episode(id episodeId: String, in conversationId: String?) -> ChatEpisodeRecord? {
        let target = episodeId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        return episodes(for: conversationId).first { $0.id.lowercased() == target }
    }

    /// Resolves the anchor message ID of the latest sealed Episode in `messages` using `seq > end_seq` (§3.1).
    /// Even if the exact boundary message (`afterMessageId` / `endMessageId`) was deleted and `messageIds` is empty,
    /// any surviving message with `seq <= lastEpisode.endSeq` keeps the hot zone boundary intact.
    func activeBoundaryMessageId(for conversationId: String?, in messages: [UIMessage]) -> String? {
        guard let key = normalizedKey(conversationId), !messages.isEmpty else { return nil }
        let nonSystem = messages.filter {
            $0.role != MessageRole.system && !IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage($0)
        }
        guard let anchorIndex = activeBoundaryIndex(for: key, in: nonSystem) else { return nil }
        return ChatMessageProjector.messageId(for: nonSystem[anchorIndex])
    }

    /// Returns non-system messages strictly after the latest valid Episode boundary (`seq > end_seq`).
    func unsealedNonSystemMessages(for conversationId: String?, in messages: [UIMessage]) -> [UIMessage] {
        let nonSystem = messages.filter {
            $0.role != MessageRole.system && !IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage($0)
        }
        guard !nonSystem.isEmpty else { return [] }
        guard let key = normalizedKey(conversationId),
              let anchorIndex = activeBoundaryIndex(for: key, in: nonSystem) else {
            return nonSystem
        }
        let nextIndex = nonSystem.index(after: anchorIndex)
        guard nextIndex < nonSystem.endIndex else { return [] }
        return Array(nonSystem[nextIndex...])
    }

    /// True when there are no unsealed visible conversation messages after the latest Episode boundary.
    /// Prevents `✦ 新话题` from inserting duplicate dividers when tapped repeatedly on an empty boundary.
    func isAtEmptyBoundary(conversationId: String?, messages: [UIMessage]) -> Bool {
        let unsealedVisible = unsealedNonSystemMessages(for: conversationId, in: messages)
            .filter(ChatMessageProjector.isVisibleInTimeline)
        return unsealedVisible.isEmpty
    }

    // MARK: - Timestamp Tracking (No 600-entry Cap, Backed by SQLite `message_timestamps`)

    func recordMessageTimestamp(
        conversationId: String?,
        messageId: String,
        timestampMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) {
        guard let key = normalizedKey(conversationId), !messageId.isEmpty, timestampMillis > 0 else { return }
        var current = ledger(for: key)
        guard current.messageTimestampsMillis[messageId] != timestampMillis else { return }
        current.messageTimestampsMillis[messageId] = timestampMillis
        cache[key] = current

        guard let targetStorage = resolvedStorage(for: key),
              let uuid = parseUuid(key) else { return }
        enqueueWrite {
            try? await targetStorage.recordMessageTimestamp(
                conversationId: uuid,
                messageId: messageId,
                timestampMillis: timestampMillis
            )
        }
    }

    func resolvedTimestampMillis(for message: UIMessage, conversationId: String?) -> Int64? {
        let msgId = ChatMessageProjector.messageId(for: message)
        if let key = normalizedKey(conversationId),
           let recorded = ledger(for: key).messageTimestampsMillis[msgId],
           recorded > 0 {
            return recorded
        }
        if let finishedAt = message.finishedAt,
           let millis = ChatEpisodeTextNormalizer.epochMillis(from: finishedAt) {
            return millis
        }
        return ChatEpisodeTextNormalizer.epochMillis(from: message.createdAt)
    }

    // MARK: - Auto-Seal Rule Evaluation (§3.2)

    /// Evaluates automatic seal conditions for an incoming turn in priority order:
    /// 1. `crossDay` (ordinary conversations only: local date changed AND elapsed gap >= 30m)
    /// 2. `idleTimeout` (ordinary conversations only: elapsed gap > 3h)
    /// 3. During active discussion, only seal near the compaction trigger.
    /// 4. Otherwise check effective turns and the normal model-scaled token threshold.
    func evaluateAutoSealReason(
        conversationId: String?,
        existingMessages: [UIMessage],
        incomingMillis: Int64,
        exemptFromTimeSplits: Bool,
        tokenThreshold: Int?,
        compactionTrigger: Int? = nil,
        calendar: Calendar = .current
    ) -> ChatEpisodeSealReason? {
        guard let key = normalizedKey(conversationId) else { return nil }
        let activeSlice = unsealedNonSystemMessages(for: key, in: existingMessages)
        guard let last = activeSlice.last, let lastVisible = activeSlice.last(where: ChatMessageProjector.isVisibleInTimeline),
              lastVisible.role != .user else {
            return nil
        }
        let lastTimestamp = resolvedTimestampMillis(for: last, conversationId: key)
        if !exemptFromTimeSplits,
           let lastMillis = last === lastVisible ? lastTimestamp : resolvedTimestampMillis(for: lastVisible, conversationId: key) {
            let elapsedMillis = incomingMillis - lastMillis
            if elapsedMillis >= ChatEpisodeConstants.crossDayMinGapMillis {
                let lastDate = Date(timeIntervalSince1970: Double(lastMillis) / 1_000.0)
                let incomingDate = Date(timeIntervalSince1970: Double(incomingMillis) / 1_000.0)
                if !calendar.isDate(lastDate, inSameDayAs: incomingDate) {
                    return .crossDay
                }
            }
            if elapsedMillis > ChatEpisodeConstants.idleTimeoutMillis {
                return .idleTimeout
            }
        }

        if let lastMillis = lastTimestamp,
           (0..<ChatEpisodeConstants.activeDiscussionGapMillis).contains(incomingMillis - lastMillis) {
            let pressureLimit = compactionTrigger.map {
                max(1, Int(Double($0) * ChatEpisodeConstants.activeTokenCompactionRatio))
            } ?? tokenThreshold
            guard let pressureLimit, pressureLimit > 0,
                  IOSContextCompactionCoordinator.estimatedTokensForRequest(activeSlice) >= pressureLimit else { return nil }
            return .tokenThreshold
        }

        if cachedEffectiveTurns(for: key, in: activeSlice) >= ChatEpisodeConstants.turnThreshold {
            return .turnThreshold
        }

        if let tokenThreshold,
           tokenThreshold > 0,
           IOSContextCompactionCoordinator.estimatedTokensForRequest(activeSlice) >= tokenThreshold {
            return .tokenThreshold
        }

        return nil
    }

    /// Checks whether the incoming user message arrives strictly more than 3 hours (`> 10800s`) after
    /// the last message in the current active Episode; if so, seals the prior active Episode first.
    @discardableResult
    func sealIfIdleTimeoutExceeded(
        conversationId: String?,
        existingMessages: [UIMessage],
        incomingMessageTimestampMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) -> ChatEpisodeRecord? {
        guard let key = normalizedKey(conversationId) else { return nil }
        let unsealed = unsealedNonSystemMessages(for: key, in: existingMessages)
            .filter(ChatMessageProjector.isVisibleInTimeline)
        guard let lastActiveMessage = unsealed.last, lastActiveMessage.role != .user,
              let lastMillis = resolvedTimestampMillis(for: lastActiveMessage, conversationId: key) else {
            return nil
        }
        let elapsedMillis = incomingMessageTimestampMillis - lastMillis
        guard elapsedMillis > ChatEpisodeConstants.idleTimeoutMillis else {
            return nil
        }
        return sealCurrentEpisodeIfNeeded(
            conversationId: key,
            messages: existingMessages,
            reason: .idleTimeout,
            nowMillis: incomingMessageTimestampMillis
        )
    }

    // MARK: - Sealing & Updating Episodes

    /// Seals all currently active (unsealed) messages into a new `ChatEpisodeRecord`.
    /// Returns `nil` if the conversation is empty or already at an empty Episode boundary (idempotent).
    @discardableResult
    func sealCurrentEpisodeIfNeeded(
        conversationId: String?,
        messages: [UIMessage],
        reason: ChatEpisodeSealReason,
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0),
        isExecutionLine: Bool = false,
        storage overrideStorage: SqliteConversationStorage? = nil
    ) -> ChatEpisodeRecord? {
        guard let key = normalizedKey(conversationId) else { return nil }
        if let overrideStorage {
            bindStorage(overrideStorage, for: key)
        }
        let activeSlice = unsealedNonSystemMessages(for: key, in: messages)
        return sealSlice(
            conversationKey: key,
            allMessages: messages,
            slice: activeSlice,
            reason: reason,
            nowMillis: nowMillis,
            isExecutionLine: isExecutionLine
        )
    }

    /// One-shot silent legacy backfill for in-memory hot zones with `> 400` unsealed nodes (§3.2).
    /// Archives everything strictly before the last 40 effective turns into a single deterministic Episode
    /// with `distillationStatus = .skippedShort`. Never triggers more than once per conversation.
    @discardableResult
    func sealLegacyBackfillIfNeeded(
        conversationId: String?,
        messages: [UIMessage],
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0),
        storage overrideStorage: SqliteConversationStorage? = nil
    ) -> ChatEpisodeRecord? {
        guard let key = normalizedKey(conversationId) else { return nil }
        if let overrideStorage {
            bindStorage(overrideStorage, for: key)
        }
        let current = ledger(for: key)
        guard !current.episodes.contains(where: { $0.sealReason == .legacyBackfill }) else {
            return nil
        }
        let activeSlice = unsealedNonSystemMessages(for: key, in: messages)
        guard activeSlice.count > ChatEpisodeConstants.legacyBackfillNodeThreshold,
              let splitIndex = Self.legacyBackfillSplitIndex(
                in: activeSlice,
                keepRecentTurns: ChatEpisodeConstants.legacyBackfillKeepRecentTurns
              ) else {
            return nil
        }
        let prefixSlice = Array(activeSlice[..<splitIndex])
        return sealSlice(
            conversationKey: key,
            allMessages: messages,
            slice: prefixSlice,
            reason: .legacyBackfill,
            nowMillis: nowMillis,
            isExecutionLine: false
        )
    }

    /// SQLite-aware one-shot silent legacy backfill when opening a large legacy conversation whose
    /// in-memory hot window was capped at 400 nodes by `loadHotWindow` (`hasOlder == true`).
    @discardableResult
    func sealLegacyBackfillFromStorageIfNeeded(
        conversationId: String?,
        hotWindowMessages: [UIMessage],
        windowStartSeq: Int64,
        hasOlder: Bool,
        storage overrideStorage: SqliteConversationStorage? = nil,
        nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1_000.0)
    ) async -> ChatEpisodeRecord? {
        guard let key = normalizedKey(conversationId),
              let uuid = parseUuid(key) else { return nil }
        if let overrideStorage {
            bindStorage(overrideStorage, for: key)
        }
        await loadIfNeeded(conversationId: key, storage: overrideStorage, windowStartSeq: windowStartSeq)
        let current = ledger(for: key)
        guard !current.episodes.contains(where: { $0.sealReason == .legacyBackfill }) else {
            return nil
        }

        // Case 1: In-memory active slice itself already exceeds 400 nodes.
        let activeInMemory = unsealedNonSystemMessages(for: key, in: hotWindowMessages)
        if activeInMemory.count > ChatEpisodeConstants.legacyBackfillNodeThreshold {
            return sealLegacyBackfillIfNeeded(
                conversationId: key,
                messages: hotWindowMessages,
                nowMillis: nowMillis,
                storage: overrideStorage
            )
        }

        // Case 2: Hot window was capped at <= 400 nodes (e.g. `loadHotWindow` default `minTail = 80`),
        // yet unsealed nodes extend before `windowStartSeq`. Verify total unsealed count strictly exceeds 400.
        let lastEndSeq = current.episodes.last?.endSeq
        let hasUnsealedBeforeWindow = hasOlder && (
            lastEndSeq == nil
                || lastEndSeq == Int64.min
                || (windowStartSeq != Int64.min && windowStartSeq > lastEndSeq!)
        )
        guard hasUnsealedBeforeWindow,
              windowStartSeq != Int64.min,
              let targetStorage = resolvedStorage(for: key) else {
            return nil
        }

        let minUnsealedSeq: Int64 = (lastEndSeq != nil && lastEndSeq != Int64.min) ? (lastEndSeq! + 1) : 0
        guard minUnsealedSeq < windowStartSeq else { return nil }

        // Confirm total unsealed nodes (before-window + in-window) strictly exceeds `legacyBackfillNodeThreshold` (400)
        // via Opt-1 covering-index count+min(seq), decoding only the single earliest node instead of 321 nodes.
        let neededBeforeWindow = max(1, ChatEpisodeConstants.legacyBackfillNodeThreshold + 1 - activeInMemory.count)
        guard let countAndFirst = try? await targetStorage.countAndFirstSeqInRange(
            id: uuid,
            fromSeq: minUnsealedSeq,
            toSeq: windowStartSeq - 1
        ),
              let beforeCount = countAndFirst.first?.int64Value,
              beforeCount >= Int64(neededBeforeWindow),
              let firstSeq = countAndFirst.second?.int64Value else {
            return nil
        }
        let firstPairs = (try? await targetStorage.nodesInSeqRange(
            id: uuid,
            fromSeq: firstSeq,
            toSeq: firstSeq,
            limit: 1
        )) ?? []
        guard let firstNode = firstPairs.first?.second,
              let firstMsg = Self.selectedMessage(from: firstNode) else {
            return nil
        }

        // Determine the exact cut message right before the trailing 40 effective turns.
        let lastVisible: UIMessage
        let tailSampleForDigest: [UIMessage]
        let observedPrefixTurns: Int
        if let splitIndex = Self.legacyBackfillSplitIndex(
            in: activeInMemory,
            keepRecentTurns: ChatEpisodeConstants.legacyBackfillKeepRecentTurns
        ),
           let cutVisible = activeInMemory[..<splitIndex].filter(ChatMessageProjector.isVisibleInTimeline).last {
            lastVisible = cutVisible
            tailSampleForDigest = Array(activeInMemory[..<splitIndex].filter(ChatMessageProjector.isVisibleInTimeline).suffix(24))
            observedPrefixTurns = Self.countEffectiveTurns(in: Array(activeInMemory[..<splitIndex]))
        } else {
            // `activeInMemory` holds <= 40 trailing turns (e.g. `minTail = 80` nodes == 40 turns).
            // Pull a bounded slice just before `windowStartSeq` to either cut right at `windowStartSeq - 1`
            // or find the exact 40-turn boundary if `activeInMemory` had < 40 effective turns.
            let activeTurns = Self.countEffectiveTurns(in: activeInMemory)
            let olderPageLimit: Int32 = activeTurns >= ChatEpisodeConstants.legacyBackfillKeepRecentTurns ? 24 : 160
            let olderPage = try? await targetStorage.loadOlderNodes(
                id: uuid,
                beforeSeq: windowStartSeq,
                limit: olderPageLimit
            )
            let olderMessages = (olderPage?.nodes ?? []).compactMap(Self.selectedMessage(from:)).filter {
                $0.role != MessageRole.system && !IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage($0)
            }
            let olderVisible = olderMessages.filter(ChatMessageProjector.isVisibleInTimeline)
            if activeTurns >= ChatEpisodeConstants.legacyBackfillKeepRecentTurns,
               let boundaryMsg = olderVisible.last {
                lastVisible = boundaryMsg
                tailSampleForDigest = Array(olderVisible.suffix(24))
                observedPrefixTurns = max(Self.countEffectiveTurns(in: olderMessages), 1)
            } else {
                let combinedTail = olderMessages + activeInMemory
                if let combinedSplit = Self.legacyBackfillSplitIndex(
                    in: combinedTail,
                    keepRecentTurns: ChatEpisodeConstants.legacyBackfillKeepRecentTurns
                ),
                   let boundaryMsg = combinedTail[..<combinedSplit].filter(ChatMessageProjector.isVisibleInTimeline).last {
                    lastVisible = boundaryMsg
                    tailSampleForDigest = Array(combinedTail[..<combinedSplit].filter(ChatMessageProjector.isVisibleInTimeline).suffix(24))
                    observedPrefixTurns = max(Self.countEffectiveTurns(in: Array(combinedTail[..<combinedSplit])), 1)
                } else if let boundaryMsg = olderVisible.last {
                    lastVisible = boundaryMsg
                    tailSampleForDigest = Array(olderVisible.suffix(24))
                    observedPrefixTurns = max(Self.countEffectiveTurns(in: olderMessages), 1)
                } else {
                    return nil
                }
            }
        }

        let endMessageId = ChatMessageProjector.messageId(for: lastVisible)
        let endPairs = (try? await targetStorage.fetchNodesByMessageId(id: uuid, messageIds: [endMessageId])) ?? []
        guard let endPair = endPairs.first,
              let endNode = endPair.second,
              let endSeq = endPair.first?.int64Value,
              endSeq >= firstSeq else {
            return nil
        }

        // Re-check idempotency after async awaits.
        var latestLedger = ledger(for: key)
        guard !latestLedger.episodes.contains(where: { $0.sealReason == .legacyBackfill }) else {
            return nil
        }

        let ordinal = max(latestLedger.nextOrdinal, (latestLedger.episodes.map(\.ordinal).max() ?? 0) + 1)
        let episodeId = ChatEpisodeRecord.formatEpisodeId(ordinal: ordinal)
        let digestSample = [firstMsg] + tailSampleForDigest
        let digest = ChatEpisodeSummarizer.buildDeterministicDigest(from: digestSample)
        let startedAt = resolvedTimestampMillis(for: firstMsg, conversationId: key) ?? nowMillis
        let lastMessageTime = resolvedTimestampMillis(for: lastVisible, conversationId: key) ?? nowMillis
        let sealedAt = max(lastMessageTime, nowMillis)
        let startMessageId = ChatMessageProjector.messageId(for: firstMsg)

        let record = ChatEpisodeRecord(
            id: episodeId,
            conversationId: key,
            ordinal: ordinal,
            afterMessageId: endMessageId,
            startNodeId: firstNode.id.toHexDashString().lowercased(),
            endNodeId: endNode.id.toHexDashString().lowercased(),
            startSeq: firstSeq,
            endSeq: endSeq,
            startMessageId: startMessageId,
            endMessageId: endMessageId,
            messageIds: [],
            turnCount: max(observedPrefixTurns, 1),
            startedAtMillis: startedAt,
            sealedAtMillis: sealedAt,
            sealReason: .legacyBackfill,
            title: digest.title,
            summary: digest.summary,
            distillationStatus: .skippedShort
        )

        latestLedger.nextOrdinal = ordinal + 1
        latestLedger.episodes.append(record)
        cache[key] = latestLedger
        effectiveTurnCountCache.removeValue(forKey: key)
        touchLRU(key)
        evictOverflowIfNeeded()
        var seqMap = messageSeqByConversation[key] ?? [:]
        seqMap[startMessageId] = firstSeq
        seqMap[endMessageId] = endSeq
        messageSeqByConversation[key] = seqMap
        await refreshMessageSeqs(for: key, uuid: uuid, storage: targetStorage, fromSeq: max(0, windowStartSeq))
        mutationRevision &+= 1

        if let row = record.toEpisodeRow(conversationUuid: uuid) {
            enqueueWrite {
                try? await targetStorage.insertEpisode(row: row)
            }
        }
        return record
    }

    func updateEpisodeDigest(
        conversationId: String?,
        episodeId: String,
        title: String?,
        summary: String?,
        status: ChatEpisodeDistillationStatus
    ) {
        guard let key = normalizedKey(conversationId) else { return }
        var current = ledger(for: key)
        guard let index = current.episodes.firstIndex(where: { $0.id == episodeId }) else { return }

        var updated = current.episodes[index]
        if let title {
            let cleanedTitle = ChatEpisodeTextNormalizer.singleLine(title, maxChars: ChatEpisodeConstants.maxTitleChars)
            if !cleanedTitle.isEmpty {
                updated.title = cleanedTitle
            }
        }
        if let summary {
            let cleanedSummary = ChatEpisodeTextNormalizer.singleLine(summary, maxChars: 72)
            if !cleanedSummary.isEmpty {
                updated.summary = cleanedSummary
            }
        }
        updated.distillationStatus = status
        guard updated != current.episodes[index] else { return }
        current.episodes[index] = updated
        cache[key] = current
        mutationRevision &+= 1

        guard let targetStorage = resolvedStorage(for: key),
              let uuid = parseUuid(key) else { return }
        let finalTitle = updated.title
        let finalSummary = updated.summary
        let finalStatus = updated.distillationStatus.rawValue
        enqueueWrite {
            try? await targetStorage.updateEpisodeDigest(
                conversationId: uuid,
                episodeId: episodeId,
                title: finalTitle,
                summary: finalSummary,
                distillationStatus: finalStatus
            )
        }
    }

    // MARK: - Timeline Boundary Projection (§3.1 & §3.4)

    func timelineBoundaries(conversationId: KotlinUuid?, messages: [UIMessage]) -> [ChatContextCompactBoundary] {
        timelineBoundaries(conversationId: conversationId?.toHexDashString(), messages: messages)
    }

    func timelineBoundaries(
        conversationId: String?,
        messages: [UIMessage],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [ChatContextCompactBoundary] {
        guard let key = normalizedKey(conversationId), !messages.isEmpty else { return [] }
        scheduleBackgroundHydrationIfNeeded(for: key)
        let stored = ledger(for: key).episodes
        guard !stored.isEmpty else { return [] }

        let seqMap = messageSeqByConversation[key] ?? [:]
        let windowIds = messages.map(ChatMessageProjector.messageId(for:))
        var upperBound = windowIds.endIndex
        var boundaries: [ChatContextCompactBoundary] = []

        // Older episodes must end before every newer visible boundary, even during partial seq hydration.
        for episode in stored.reversed() {
            guard let index = resolveWindowAnchorIndex(
                for: episode,
                in: windowIds[..<upperBound],
                seqMap: seqMap
            ) else { continue }
            upperBound = index
            boundaries.append(
                ChatContextCompactBoundary(
                    id: "episode-\(episode.id)",
                    afterMessageId: windowIds[index],
                    coveredMessageIds: [],
                    state: ChatContextCompactState(
                        status: .completed,
                        summary: episode.summary,
                        updatedAt: Date(timeIntervalSince1970: Double(episode.sealedAtMillis) / 1_000.0),
                        customCompletedTitle: episode.sealReason.timelineDividerTitle(
                            sealedAtMillis: episode.sealedAtMillis,
                            now: now,
                            calendar: calendar
                        )
                    ),
                    isEpisodeBoundary: true
                )
            )
        }
        return boundaries.reversed()
    }

    // MARK: - Proactive Insight Signal Notification

    /// Emits `.amberEpisodeSealedForProactive` with typed `ProactiveFollowupCandidate` items
    /// for normal conversations when a non-`legacyBackfill`, non-execution-line Episode seals.
    func postProactiveEpisodeSealedNotificationIfNeeded(
        episode: ChatEpisodeRecord,
        isExecutionLine: Bool,
        notificationCenter: NotificationCenter = .default
    ) {
        guard !isExecutionLine, episode.sealReason != .legacyBackfill else { return }
        let safeConvPrefix = String(episode.conversationId.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.prefix(16))
        let candidateId = String("fu_ep_\(safeConvPrefix)_\(episode.id)".prefix(64))
        let windowStartMs = episode.sealedAtMillis > 0
            ? episode.sealedAtMillis
            : Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        let windowEndMs = windowStartMs + ChatEpisodeConstants.proactiveFollowupWindowMillis
        let candidate = ProactiveFollowupCandidate(
            id: candidateId,
            kind: .openQuestion,
            subject: episode.title,
            contextHint: episode.summary,
            windowStartMs: windowStartMs,
            windowEndMs: windowEndMs,
            needsWebCheck: false,
            sourceEpisodeId: episode.id
        )
        if notificationCenter === NotificationCenter.default {
            ProactiveInsightSignalBridge.shared.startObserving()
        }
        notificationCenter.post(
            name: .amberEpisodeSealedForProactive,
            object: nil,
            userInfo: [
                "conversationId": episode.conversationId,
                "episodeId": episode.id,
                "title": episode.title,
                "summary": episode.summary,
                "sealReason": episode.sealReason.rawValue,
                "turnCount": episode.turnCount,
                "startedAtMillis": episode.startedAtMillis,
                "sealedAtMillis": episode.sealedAtMillis,
                ProactiveInsightSignalBridge.candidatesUserInfoKey: [candidate]
            ]
        )
    }

    // MARK: - Cleanup & Testing Hooks

    func remove(conversationIds: [String]) {
        let keys = conversationIds.compactMap(normalizedKey)
        guard !keys.isEmpty else { return }
        var deletions: [(SqliteConversationStorage, KotlinUuid)] = []
        for key in keys {
            let targetStorage = resolvedStorage(for: key)
            cache[key] = nil
            messageSeqByConversation[key] = nil
            seqCoverageStartByConversation[key] = nil
            effectiveTurnCountCache[key] = nil
            loadedFromSQLite.remove(key)
            lruOrder.removeAll { $0 == key }
            if activeConversationKey == key {
                activeConversationKey = nil
            }
            inFlightLoads[key]?.cancel()
            inFlightLoads[key] = nil
            storageByConversation[key] = nil
            if let targetStorage, let uuid = parseUuid(key) {
                deletions.append((targetStorage, uuid))
            }
        }
        mutationRevision &+= 1

        guard !deletions.isEmpty else { return }
        enqueueWrite {
            for (storage, uuid) in deletions {
                try? await storage.deleteEpisodes(id: uuid)
            }
        }
    }

    /// Waits for any pending async SQLite writes and loads to complete (used in deterministic unit tests).
    func flushPendingWritesForTesting() async {
        while true {
            let loads = Array(inFlightLoads.values)
            let write = pendingWriteTask
            if loads.isEmpty && write == nil {
                break
            }
            for task in loads {
                await task.value
            }
            if let write {
                await write.value
                if pendingWriteTask == write {
                    pendingWriteTask = nil
                }
            }
            if inFlightLoads.isEmpty && pendingWriteTask == nil {
                break
            }
        }
    }

    // MARK: - Effective Q&A Turn Counting & Legacy Backfill Split

    /// Counts substantive user -> assistant exchanges within an Episode slice.
    static func countEffectiveTurns(in messages: [UIMessage]) -> Int {
        computeEffectiveTurnState(in: messages[...]).completedTurns
    }

    /// Cached hot-zone turn counter keyed by `(conversationKey, count, firstId, lastId, lastRef)`,
    /// with an O(delta) append fast path so send frames do not rescan 400 messages.
    private func cachedEffectiveTurns(for key: String, in messages: [UIMessage]) -> Int {
        guard !messages.isEmpty else {
            effectiveTurnCountCache.removeValue(forKey: key)
            return 0
        }
        let firstId = ChatMessageProjector.messageId(for: messages[0])
        let lastMsg = messages[messages.count - 1]
        let lastId = ChatMessageProjector.messageId(for: lastMsg)
        let lastRef = ObjectIdentifier(lastMsg)

        if let cached = effectiveTurnCountCache[key] {
            if cached.count == messages.count,
               cached.firstMessageId == firstId,
               cached.lastMessageId == lastId,
               cached.lastMessageRef == lastRef {
                return cached.completedTurns
            }
            if messages.count > cached.count,
               cached.count > 0,
               cached.firstMessageId == firstId {
                let prevTail = messages[cached.count - 1]
                if ChatMessageProjector.messageId(for: prevTail) == cached.lastMessageId,
                   ObjectIdentifier(prevTail) == cached.lastMessageRef {
                    let delta = Self.computeEffectiveTurnState(
                        in: messages[cached.count...],
                        initialAwaiting: cached.awaitingAssistant,
                        initialTurns: cached.completedTurns
                    )
                    effectiveTurnCountCache[key] = EffectiveTurnCacheEntry(
                        count: messages.count,
                        firstMessageId: firstId,
                        lastMessageId: lastId,
                        lastMessageRef: lastRef,
                        awaitingAssistant: delta.awaitingAssistant,
                        completedTurns: delta.completedTurns
                    )
                    return delta.completedTurns
                }
            }
        }

#if DEBUG
        effectiveTurnFullScansForTesting &+= 1
#endif
        let state = Self.computeEffectiveTurnState(in: messages[...])
        effectiveTurnCountCache[key] = EffectiveTurnCacheEntry(
            count: messages.count,
            firstMessageId: firstId,
            lastMessageId: lastId,
            lastMessageRef: lastRef,
            awaitingAssistant: state.awaitingAssistant,
            completedTurns: state.completedTurns
        )
        return state.completedTurns
    }

    private static func computeEffectiveTurnState(
        in messages: ArraySlice<UIMessage>,
        initialAwaiting: Bool = false,
        initialTurns: Int = 0
    ) -> (awaitingAssistant: Bool, completedTurns: Int) {
        var awaitingAssistantForTurn = initialAwaiting
        var completedTurns = initialTurns

        for message in messages {
            if message.role == MessageRole.system
                || IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage(message) {
                continue
            }
            if message.role == MessageRole.user {
                if ChatMessageProjector.isSubAgentResult(message) {
                    continue
                }
                let kind = IosMailboxMessageBridge.shared.kind(message: message)
                if kind == "MESSAGE" {
                    continue
                }
                if hasMeaningfulUserContent(message) {
                    awaitingAssistantForTurn = true
                }
            } else if message.role == MessageRole.assistant, awaitingAssistantForTurn {
                if hasMeaningfulAssistantContent(message) {
                    completedTurns += 1
                    awaitingAssistantForTurn = false
                }
            }
        }
        return (awaitingAssistantForTurn, completedTurns)
    }

    /// Finds the index separating the archived legacy prefix from the trailing `keepRecentTurns` effective turns.
    static func legacyBackfillSplitIndex(
        in nonSystemMessages: [UIMessage],
        keepRecentTurns: Int = ChatEpisodeConstants.legacyBackfillKeepRecentTurns
    ) -> Int? {
        guard nonSystemMessages.count > 1 else { return nil }
        var currentTurnStartIndex: Int?
        var completedTurnStarts: [Int] = []

        for (idx, message) in nonSystemMessages.enumerated() {
            if message.role == MessageRole.system
                || IOSOrchestrationConfigurationCodec.isOrchestrationConfigurationMessage(message) {
                continue
            }
            if message.role == MessageRole.user {
                if ChatMessageProjector.isSubAgentResult(message) { continue }
                if IosMailboxMessageBridge.shared.kind(message: message) == "MESSAGE" { continue }
                if hasMeaningfulUserContent(message), currentTurnStartIndex == nil {
                    currentTurnStartIndex = idx
                }
            } else if message.role == MessageRole.assistant, let turnStart = currentTurnStartIndex {
                if hasMeaningfulAssistantContent(message) {
                    completedTurnStarts.append(turnStart)
                    currentTurnStartIndex = nil
                }
            }
        }

        if completedTurnStarts.count > keepRecentTurns {
            let cutIndex = completedTurnStarts[completedTurnStarts.count - keepRecentTurns]
            return cutIndex > 0 ? cutIndex : nil
        }

        // Fallback for >400-node streams with fewer than `keepRecentTurns` formal Q&A pairs.
        if nonSystemMessages.count > ChatEpisodeConstants.legacyBackfillFallbackKeepNodes {
            return nonSystemMessages.count - ChatEpisodeConstants.legacyBackfillFallbackKeepNodes
        }
        return nil
    }

    private static func hasMeaningfulUserContent(_ message: UIMessage) -> Bool {
        if !message.toText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return message.parts.contains {
            $0 is UIMessagePart.Image || $0 is UIMessagePart.Audio
                || $0 is UIMessagePart.Video || $0 is UIMessagePart.Document
        }
    }

    private static func hasMeaningfulAssistantContent(_ message: UIMessage) -> Bool {
        for part in message.parts {
            if let text = part as? UIMessagePart.Text,
               !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let tool = part as? UIMessagePart.Tool, !tool.output.isEmpty {
                return true
            }
            if part is UIMessagePart.Image {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Sealing, Boundary & SQLite Helpers

    private func sealSlice(
        conversationKey key: String,
        allMessages: [UIMessage],
        slice: [UIMessage],
        reason: ChatEpisodeSealReason,
        nowMillis: Int64,
        isExecutionLine: Bool
    ) -> ChatEpisodeRecord? {
        let visibleSlice = slice.filter(ChatMessageProjector.isVisibleInTimeline)
        guard let firstVisible = visibleSlice.first,
              let lastVisible = visibleSlice.last else {
            return nil
        }

        var current = ledger(for: key)
        let startMessageId = ChatMessageProjector.messageId(for: firstVisible)
        let afterId = ChatMessageProjector.messageId(for: lastVisible)
        if current.episodes.last?.afterMessageId == afterId {
            return nil
        }

        // Ensure every message in `allMessages` has a monotonic seq in memory so subsequent
        // seq-based boundary checks work immediately even before SQLite round-trips finish.
        ensureMonotonicInMemorySeqs(for: key, messages: allMessages)
        let seqMap = messageSeqByConversation[key] ?? [:]
        let startSeq = seqMap[startMessageId] ?? 0
        let endSeq = max(startSeq, seqMap[afterId] ?? startSeq)

        let ordinal = max(current.nextOrdinal, (current.episodes.map(\.ordinal).max() ?? 0) + 1)
        let episodeId = ChatEpisodeRecord.formatEpisodeId(ordinal: ordinal)
        let messageIds = slice.map(ChatMessageProjector.messageId(for:))
        let turns = Self.countEffectiveTurns(in: slice)
        let startedAt = resolvedTimestampMillis(for: firstVisible, conversationId: key) ?? nowMillis
        let lastMessageTime = resolvedTimestampMillis(for: lastVisible, conversationId: key) ?? nowMillis
        let sealedAt = max(lastMessageTime, nowMillis)
        let digest = ChatEpisodeSummarizer.buildDeterministicDigest(from: slice)
        let eligibleForDistillation = !isExecutionLine
            && reason.allowsBackgroundDistillation
            && turns >= ChatEpisodeConstants.minTurnsForBackgroundDistillation
        let status: ChatEpisodeDistillationStatus = eligibleForDistillation ? .pending : .skippedShort

        let record = ChatEpisodeRecord(
            id: episodeId,
            conversationId: key,
            ordinal: ordinal,
            afterMessageId: afterId,
            startNodeId: startMessageId.lowercased(),
            endNodeId: afterId.lowercased(),
            startSeq: startSeq,
            endSeq: endSeq,
            startMessageId: startMessageId,
            endMessageId: afterId,
            messageIds: messageIds,
            turnCount: turns,
            startedAtMillis: startedAt,
            sealedAtMillis: sealedAt,
            sealReason: reason,
            title: digest.title,
            summary: digest.summary,
            distillationStatus: status
        )

        current.nextOrdinal = ordinal + 1
        current.episodes.append(record)
        cache[key] = current
        effectiveTurnCountCache.removeValue(forKey: key)
        touchLRU(key)
        evictOverflowIfNeeded()
        mutationRevision &+= 1

        if let targetStorage = resolvedStorage(for: key),
           let uuid = parseUuid(key) {
            enqueueWrite { [weak self] in
                await self?.persistSealedEpisodeToSQLite(
                    record: record,
                    isExecutionLine: isExecutionLine,
                    conversationKey: key,
                    conversationUuid: uuid,
                    storage: targetStorage
                )
            }
        }
        return record
    }

    private func persistSealedEpisodeToSQLite(
        record: ChatEpisodeRecord,
        isExecutionLine: Bool,
        conversationKey key: String,
        conversationUuid uuid: KotlinUuid,
        storage: SqliteConversationStorage
    ) async {
        var resolvedRecord = record
        // Resolve authoritative SQLite node IDs and seqs when messages are already persisted.
        if let fetched = try? await storage.fetchNodesByMessageId(
            id: uuid,
            messageIds: [record.startMessageId, record.endMessageId]
        ), !fetched.isEmpty {
            let lookup = Self.nodeLookupByMessageId(from: fetched)
            let startHit = lookup[record.startMessageId.lowercased()]
            let endHit = lookup[record.endMessageId.lowercased()]
            if let startHit {
                resolvedRecord.startNodeId = startHit.nodeId.toHexDashString().lowercased()
                resolvedRecord.startSeq = startHit.seq
            }
            if let endHit {
                resolvedRecord.endNodeId = endHit.nodeId.toHexDashString().lowercased()
                resolvedRecord.endSeq = endHit.seq
            }
            if resolvedRecord.startSeq != Int64.min && resolvedRecord.endSeq != Int64.min
                && resolvedRecord.endSeq < resolvedRecord.startSeq {
                resolvedRecord.startSeq = resolvedRecord.endSeq
            }

            // Sync authoritative seqs back into `@MainActor` cache.
            if var current = cache[key],
               let idx = current.episodes.firstIndex(where: { $0.id == record.id }) {
                current.episodes[idx].startNodeId = resolvedRecord.startNodeId
                current.episodes[idx].endNodeId = resolvedRecord.endNodeId
                current.episodes[idx].startSeq = resolvedRecord.startSeq
                current.episodes[idx].endSeq = resolvedRecord.endSeq
                cache[key] = current
            }
            var seqMap = messageSeqByConversation[key] ?? [:]
            for pair in fetched {
                guard let seq = pair.first?.int64Value, let node = pair.second else { continue }
                for msg in node.messages {
                    seqMap[ChatMessageProjector.messageId(for: msg)] = seq
                }
            }
            messageSeqByConversation[key] = seqMap
        }

        guard let row = resolvedRecord.toEpisodeRow(conversationUuid: uuid) else { return }
        do {
            try await storage.insertEpisode(row: row)
            if self === ChatEpisodeStore.shared, !isExecutionLine, record.sealReason != .legacyBackfill {
                IOSWakeScheduler.shared.pluginArchived(conversationId: key, episodeId: record.id, messageCount: record.messageIds.count)
            }
        } catch {
            NSLog("[AmberEpisode] Failed to persist episode %@ for %@: %@", record.id, key, error.localizedDescription)
        }
    }

    private func performSQLiteLoad(
        key: String,
        uuid: KotlinUuid,
        storage: SqliteConversationStorage,
        sidecarDirectory: URL,
        windowStartSeq: Int64?
    ) async {
        await pendingWriteTask?.value
        guard !Task.isCancelled else { return }
        var dbRows = (try? await storage.episodes(id: uuid)) ?? []
        guard !Task.isCancelled else { return }

        // One-time idempotent legacy sidecar import (§3.1):
        // Only runs when SQLite has no episodes for this conversation and the legacy JSON exists.
        if dbRows.isEmpty {
            let sidecarURL = Self.fileURL(for: key, in: sidecarDirectory)
            if FileManager.default.fileExists(atPath: sidecarURL.path) {
                let importedAny = await importLegacySidecarIfPresent(
                    key: key,
                    uuid: uuid,
                    sidecarURL: sidecarURL,
                    storage: storage
                )
                if importedAny {
                    dbRows = (try? await storage.episodes(id: uuid)) ?? []
                }
            }
        }

        let loadedRecords = dbRows.map(ChatEpisodeRecord.init(row:))
        let hotStartSeq: Int64
        if let windowStartSeq, windowStartSeq != Int64.min {
            hotStartSeq = max(0, windowStartSeq)
        } else if let lastEp = loadedRecords.last, lastEp.endSeq != Int64.min {
            let tailMargin = Int64(40) * ChatEpisodeConstants.seqStride
            hotStartSeq = max(0, lastEp.endSeq - tailMargin)
        } else {
            hotStartSeq = 0
        }
        let dbTimestamps = (try? await storage.timestampsInSeqRange(id: uuid, fromSeq: hotStartSeq)) ?? [:]
        guard !Task.isCancelled else { return }

        var merged = cache[key] ?? ChatEpisodeLedger(conversationId: key)
        let previousEpisodes = merged.episodes
        let previousTimestamps = merged.messageTimestampsMillis

        // Preserve any transient in-memory `messageIds` or newly-sealed records not yet flushed.
        let inMemoryById = Dictionary(uniqueKeysWithValues: merged.episodes.map { ($0.id, $0) })
        var combinedById: [String: ChatEpisodeRecord] = [:]
        for var rec in loadedRecords {
            if let existing = inMemoryById[rec.id], !existing.messageIds.isEmpty {
                rec.messageIds = existing.messageIds
            }
            combinedById[rec.id] = rec
        }
        for (id, rec) in inMemoryById where combinedById[id] == nil {
            combinedById[id] = rec
        }

        let sortedEpisodes = combinedById.values.sorted { lhs, rhs in
            if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
            return lhs.endSeq < rhs.endSeq
        }
        merged.episodes = sortedEpisodes
        merged.nextOrdinal = max(merged.nextOrdinal, (sortedEpisodes.map(\.ordinal).max() ?? 0) + 1)

        for (msgId, boxedTs) in dbTimestamps {
            let ts = boxedTs.int64Value
            if merged.messageTimestampsMillis[msgId] == nil, ts > 0 {
                merged.messageTimestampsMillis[msgId] = ts
            }
        }

        cache[key] = merged
        loadedFromSQLite.insert(key)
        touchLRU(key)

        // Hydrate window message seqs via zero-decode index lookup so seq-based boundary checks work
        // even when boundary messages were deleted.
        if !sortedEpisodes.isEmpty {
            await refreshMessageSeqs(for: key, uuid: uuid, storage: storage, fromSeq: hotStartSeq)
        }

        if !Task.isCancelled && (merged.episodes != previousEpisodes || merged.messageTimestampsMillis != previousTimestamps) {
            mutationRevision &+= 1
        }
    }

    private func importLegacySidecarIfPresent(
        key: String,
        uuid: KotlinUuid,
        sidecarURL: URL,
        storage: SqliteConversationStorage
    ) async -> Bool {
        guard let data = try? Data(contentsOf: sidecarURL),
              let legacy = try? JSONDecoder().decode(ChatEpisodeLedger.self, from: data) else {
            return false
        }

        var lookupIds = Set<String>()
        for ep in legacy.episodes {
            if !ep.startMessageId.isEmpty { lookupIds.insert(ep.startMessageId) }
            if !ep.endMessageId.isEmpty { lookupIds.insert(ep.endMessageId) }
            if !ep.afterMessageId.isEmpty { lookupIds.insert(ep.afterMessageId) }
            if let first = ep.messageIds.first, !first.isEmpty { lookupIds.insert(first) }
            if let last = ep.messageIds.last, !last.isEmpty { lookupIds.insert(last) }
        }

        guard !storage.isReadOnlyLegacyFallback,
              let fetchedPairs = try? await storage.fetchNodesByMessageId(id: uuid, messageIds: Array(lookupIds)),
              !Task.isCancelled else {
            return false
        }
        let lookup = Self.nodeLookupByMessageId(from: fetchedPairs)

        let rows = legacy.episodes.compactMap { ep -> ConversationEpisodeRow? in
            let endHit = lookup[ep.afterMessageId.lowercased()]
                ?? lookup[ep.endMessageId.lowercased()]
                ?? ep.messageIds.reversed().compactMap({ lookup[$0.lowercased()] }).first
            let startHit = lookup[ep.startMessageId.lowercased()]
                ?? ep.messageIds.compactMap({ lookup[$0.lowercased()] }).first
                ?? endHit

            // §3.1: Drop any legacy episode whose boundary messages no longer map in `message_ids`.
            guard let startHit, let endHit else { return nil }
            let startSeq = min(startHit.seq, endHit.seq)
            let endSeq = max(startHit.seq, endHit.seq)
            let endMsgId = ep.afterMessageId.isEmpty ? ep.endMessageId : ep.afterMessageId
            return ConversationEpisodeRow(
                conversationId: uuid,
                episodeId: ep.id,
                ordinal: Int32(ep.ordinal),
                startNodeId: startHit.nodeId,
                endNodeId: endHit.nodeId,
                startSeq: startSeq,
                endSeq: endSeq,
                startMessageId: ep.startMessageId,
                endMessageId: endMsgId,
                turnCount: Int32(ep.turnCount),
                startedAt: ep.startedAtMillis,
                sealedAt: ep.sealedAtMillis,
                sealReason: ep.sealReason.rawValue,
                title: ep.title,
                summary: ep.summary,
                distillationStatus: ep.distillationStatus.rawValue
            )
        }
        let timestamps = legacy.messageTimestampsMillis.mapValues { KotlinLong(value: $0) }
        do {
            try await storage.importEpisodeLedger(conversationId: uuid, episodes: rows, timestamps: timestamps)
        } catch {
            NSLog("[AmberEpisode] Failed to import legacy ledger for %@: %@", key, error.localizedDescription)
            return false
        }

        // Rename legacy sidecar to `.imported` (NEVER delete, §3.1).
        let importedURL = URL(fileURLWithPath: sidecarURL.path + ".imported")
        if !FileManager.default.fileExists(atPath: importedURL.path) {
            try? FileManager.default.moveItem(at: sidecarURL, to: importedURL)
        }
        return true
    }

    private func refreshMessageSeqs(
        for key: String,
        uuid: KotlinUuid,
        storage: SqliteConversationStorage,
        fromSeq: Int64
    ) async {
        let effectiveStart = max(0, fromSeq)
#if DEBUG
        seqRangeQueriesForTesting &+= 1
#endif
        guard let fetched = try? await storage.messageSeqsInRange(
            id: uuid,
            fromSeq: effectiveStart,
            limit: 600
        ), !Task.isCancelled else {
            return
        }
        if !fetched.isEmpty {
            var seqMap = messageSeqByConversation[key] ?? [:]
            for (msgId, boxedSeq) in fetched {
                seqMap[msgId] = boxedSeq.int64Value
            }
            messageSeqByConversation[key] = seqMap
        }
        if let existing = seqCoverageStartByConversation[key] {
            seqCoverageStartByConversation[key] = min(existing, effectiveStart)
        } else {
            seqCoverageStartByConversation[key] = effectiveStart
        }
    }

    private func activeBoundaryIndex(for key: String, in nonSystemMessages: [UIMessage]) -> Int? {
        let storedEpisodes = ledger(for: key).episodes
        guard let latest = storedEpisodes.last, !nonSystemMessages.isEmpty else { return nil }

        // Primary path (§3.1): seq-based boundary (`seq <= latest.endSeq` is sealed; `seq > latest.endSeq` is active).
        if latest.endSeq != Int64.min, let seqMap = messageSeqByConversation[key], !seqMap.isEmpty {
            var boundary: Int?
            for (index, message) in nonSystemMessages.enumerated() {
                let id = ChatMessageProjector.messageId(for: message)
                guard let seq = seqMap[id] else { continue }
                // Once the active suffix starts, a delayed old ID cannot extend the sealed prefix.
                if seq > latest.endSeq { return boundary }
                if seq == latest.endSeq { return index }
                boundary = index
            }
            if let boundary { return boundary }
        }

        // Fallback when seq map has not yet been populated for these in-memory messages.
        var lastIndexById: [String: Int] = [:]
        lastIndexById.reserveCapacity(nonSystemMessages.count)
        for (idx, msg) in nonSystemMessages.enumerated() {
            lastIndexById[ChatMessageProjector.messageId(for: msg)] = idx
        }
        for episode in storedEpisodes.reversed() {
            if let idx = lastIndexById[episode.afterMessageId] {
                return idx
            }
            if let idx = lastIndexById[episode.endMessageId] {
                return idx
            }
            if !episode.messageIds.isEmpty,
               let fallbackId = episode.messageIds.reversed().first(where: { lastIndexById[$0] != nil }),
               let idx = lastIndexById[fallbackId] {
                return idx
            }
        }
        return nil
    }

    private func resolveWindowAnchorIndex(
        for episode: ChatEpisodeRecord,
        in windowIds: ArraySlice<String>,
        seqMap: [String: Int64]
    ) -> Int? {
        var anchor: Int?
        for index in windowIds.indices {
            let id = windowIds[index]
            if episode.hasValidSeqRange, let seq = seqMap[id] {
                if seq > episode.endSeq { break }
                if seq == episode.endSeq { return index }
                if seq >= episode.startSeq { anchor = index }
            } else if id == episode.afterMessageId || id == episode.endMessageId ||
                        (!episode.hasValidSeqRange && episode.messageIds.contains(id)) {
                anchor = index
            }
        }
        return anchor
    }

    private func ensureMonotonicInMemorySeqs(for key: String, messages: [UIMessage]) {
        var seqMap = messageSeqByConversation[key] ?? [:]
        var nextSeq: Int64 = (seqMap.values.max().map { $0 + ChatEpisodeConstants.seqStride }) ?? 0
        for message in messages {
            let msgId = ChatMessageProjector.messageId(for: message)
            if let existing = seqMap[msgId] {
                nextSeq = max(nextSeq, existing + ChatEpisodeConstants.seqStride)
            } else {
                seqMap[msgId] = nextSeq
                nextSeq += ChatEpisodeConstants.seqStride
            }
        }
        messageSeqByConversation[key] = seqMap
    }

    private func scheduleBackgroundHydrationIfNeeded(for key: String) {
        guard !loadedFromSQLite.contains(key),
              inFlightLoads[key] == nil,
              resolvedStorage(for: key) != nil,
              parseUuid(key) != nil else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.loadIfNeeded(conversationId: key)
        }
    }

    private func enqueueWrite(_ operation: @escaping @MainActor () async -> Void) {
        let previous = pendingWriteTask
        let nextTask = Task { @MainActor in
            if let previous {
                await previous.value
            }
            await operation()
        }
        pendingWriteTask = nextTask
    }

    private func resolvedStorage(for key: String) -> SqliteConversationStorage? {
        storageByConversation[key] ?? defaultStorage
    }

    private func normalizedKey(_ conversationId: String?) -> String? {
        guard let raw = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private func parseUuid(_ key: String) -> KotlinUuid? {
        guard UUID(uuidString: key) != nil else { return nil }
        return KotlinUuid.companion.parse(uuidString: key)
    }

    private func ledger(for key: String) -> ChatEpisodeLedger {
        if let cached = cache[key] {
            touchLRU(key)
            return cached
        }
        let fresh = ChatEpisodeLedger(conversationId: key)
        cache[key] = fresh
        touchLRU(key)
        evictOverflowIfNeeded()
        return fresh
    }

    private func touchLRU(_ key: String) {
        if let existingIndex = lruOrder.firstIndex(of: key) {
            if existingIndex != lruOrder.count - 1 {
                lruOrder.remove(at: existingIndex)
                lruOrder.append(key)
            }
        } else {
            lruOrder.append(key)
        }
    }

    private func evictOverflowIfNeeded() {
        let nonActiveCount = cache.keys.reduce(into: 0) { count, key in
            if key != activeConversationKey {
                count += 1
            }
        }
        let excess = nonActiveCount - maxCachedNonActiveConversations
        guard excess > 0 else { return }
        let evictable = lruOrder.filter { key in
            key != activeConversationKey
                && cache[key] != nil
                && inFlightLoads[key] == nil
                && resolvedStorage(for: key) != nil
        }
        for key in evictable.prefix(excess) {
            evictInMemoryEntry(for: key)
        }
    }

    private func evictInMemoryEntry(for key: String) {
        cache.removeValue(forKey: key)
        messageSeqByConversation.removeValue(forKey: key)
        seqCoverageStartByConversation.removeValue(forKey: key)
        effectiveTurnCountCache.removeValue(forKey: key)
        loadedFromSQLite.remove(key)
        lruOrder.removeAll { $0 == key }
    }

    private static func nodeLookupByMessageId(
        from pairs: [KotlinPair<KotlinLong, MessageNode>]
    ) -> [String: (seq: Int64, nodeId: KotlinUuid)] {
        var lookup: [String: (seq: Int64, nodeId: KotlinUuid)] = [:]
        for pair in pairs {
            guard let seq = pair.first?.int64Value, let node = pair.second else { continue }
            for msg in node.messages {
                lookup[ChatMessageProjector.messageId(for: msg).lowercased()] = (seq, node.id)
            }
        }
        return lookup
    }

    private static func selectedMessage(from node: MessageNode) -> UIMessage? {
        let idx = Int(node.selectIndex)
        guard idx >= 0, idx < node.messages.count else { return node.messages.first }
        return node.messages[idx]
    }

    nonisolated static func fileURL(for key: String, in directory: URL) -> URL {
        let safeName = key.replacingOccurrences(
            of: #"[^a-zA-Z0-9_-]"#,
            with: "_",
            options: .regularExpression
        )
        return directory.appendingPathComponent("\(safeName).json", isDirectory: false)
    }
}
