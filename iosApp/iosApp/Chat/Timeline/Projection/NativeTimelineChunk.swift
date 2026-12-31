import Foundation

/// Absolute message indices shifted by `originOffset` keep every row in the same
/// block across SQLite history prepends. Markers after a message belong to that
/// message's block; the bottom anchor remains in its own stable block instead of
/// moving as the history grows.
struct NativeTimelineChunk: Identifiable {
    let id: String
    let blockIndex: Int?
    let entries: [NativeTimelineEntry]
    let orderedMessageIDs: [String]
    let messageIDs: Set<String>
    let observesGenerationState: Bool
    let observesIndependentTaskMode: Bool
    let hasResultCrossDeviceCard: Bool
    let signature: Int
    /// Height-affecting signature excluding `renderDigest.presentation` (index-only action routing),
    /// so `ChatTimelineChunkLayout` preserves cached chunk measurements across prepend index shifts.
    let layoutSignature: Int

    static func floorDiv(_ value: Int, _ divisor: Int) -> Int {
        precondition(divisor > 0)
        let quotient = value / divisor
        let remainder = value % divisor
        return remainder < 0 ? quotient - 1 : quotient
    }

    static func blockIndex(for messageIndex: Int, originOffset: Int) -> Int {
        floorDiv(messageIndex + originOffset, 10)
    }

    private static func isIsolatedStreamingEntry(_ entry: NativeTimelineEntry) -> Bool {
        entry.kind == .message
            && entry.role == .assistant
            && !entry.isGlobalStatusOnly
            && (entry.isStreaming || entry.hasEverStreamed)
    }

    static func group(
        _ entries: [NativeTimelineEntry],
        reusing previousChunks: [Self]? = nil,
        originOffset: Int = 0
    ) -> [Self] {
        var groups: [(id: String, blockIndex: Int?, entries: [NativeTimelineEntry])] = []
        var previousMessageBlock: (id: String, blockIndex: Int)?
        var blockEnteredStreamTail: Set<Int> = []
        for entry in entries {
            let blockID: String
            let blockIndex: Int?
            if let index = entry.index {
                let b = Self.blockIndex(for: index, originOffset: originOffset)
                blockIndex = b
                if Self.isIsolatedStreamingEntry(entry) || blockEnteredStreamTail.contains(b) {
                    // Split a 10-message block at most once at its first streamed assistant
                    // reply into `"chunk-\(b)"` (preceding settled/tool entries) and
                    // `"stream-tail-\(b)"` (live tail). This isolates streaming invalidation
                    // from sibling history/tool rows while preserving chunk identity across
                    // completion/next-send and keeping `activeChunks` count O(1) across turns.
                    blockEnteredStreamTail.insert(b)
                    blockID = "stream-tail-\(b)"
                    previousMessageBlock = (blockID, b)
                } else {
                    blockID = "chunk-\(b)"
                    previousMessageBlock = (blockID, b)
                }
            } else if entry.kind == .contextMarker, let previousMessageBlock,
                      // A marker cannot split one stream-tail ID into two sibling groups.
                      groups.last?.id == previousMessageBlock.id {
                blockID = previousMessageBlock.id
                blockIndex = previousMessageBlock.blockIndex
            } else {
                blockID = "decoration-\(entry.id)"
                blockIndex = nil
            }
            if groups.last?.id == blockID {
                groups[groups.count - 1].entries.append(entry)
            } else {
                groups.append((blockID, blockIndex, [entry]))
            }
        }
        var previousByID: [String: Self] = [:]
        if let previousChunks, !previousChunks.isEmpty {
            previousByID.reserveCapacity(previousChunks.count)
            for chunk in previousChunks {
                previousByID[chunk.id] = chunk
            }
        }
        return groups.map { id, blockIndex, chunkEntries in
            if let previous = previousByID[id],
               Self.entriesMatch(previous.entries, chunkEntries) {
                return previous
            }
            var hash = Hasher()
            var layoutHash = Hasher()
            var orderedIDs: [String] = []
            orderedIDs.reserveCapacity(chunkEntries.count)
            var observesGen = false
            var observesIndep = false
            var hasResultCard = false
            for entry in chunkEntries {
                if let messageId = entry.messageId {
                    orderedIDs.append(messageId)
                }
                if entry.observesGenerationState { observesGen = true }
                if entry.observesIndependentTaskMode { observesIndep = true }
                if entry.crossDeviceCard?.kind == .result { hasResultCard = true }
                hash.combine(entry.id); hash.combine(entry.renderDigest)
                layoutHash.combine(entry.id); layoutHash.combine(entry.renderDigest?.layout)
                if entry.assistantTurn != nil {
                    hash.combine(entry.baseRenderDigest)
                    layoutHash.combine(entry.baseRenderDigest?.layout)
                }
                hash.combine(entry.renderToken); hash.combine(String(describing: entry.kind))
                layoutHash.combine(entry.renderToken); layoutHash.combine(String(describing: entry.kind))
                if entry.isGenerating && entry.isLastMessage {
                    hash.combine(true)
                    layoutHash.combine(true)
                }
                hash.combine(entry.isStreaming)
                layoutHash.combine(entry.isStreaming)
                hash.combine(entry.hasEverStreamed); hash.combine(entry.canAnimateInsertion)
                layoutHash.combine(entry.hasEverStreamed); layoutHash.combine(entry.canAnimateInsertion)
                hash.combine(entry.isAssistantContinuation); hash.combine(entry.isGlobalStatusOnly)
                layoutHash.combine(entry.isAssistantContinuation); layoutHash.combine(entry.isGlobalStatusOnly)
                hash.combine(entry.isCompactedHistory); hash.combine(entry.isTaskLive)
                layoutHash.combine(entry.isCompactedHistory); layoutHash.combine(entry.isTaskLive)
                hash.combine(entry.variantInfo?.variantCount); hash.combine(entry.variantInfo?.selectedIndex)
                layoutHash.combine(entry.variantInfo?.variantCount); layoutHash.combine(entry.variantInfo?.selectedIndex)
                hash.combine(entry.phoneToolGroup?.signature); hash.combine(entry.assistantTurn?.signature); hash.combine(entry.automationScreenshotGroup?.signature)
                layoutHash.combine(entry.phoneToolGroup?.signature); layoutHash.combine(entry.assistantTurn?.signature); layoutHash.combine(entry.automationScreenshotGroup?.signature)
                hash.combine(entry.renderState?.rendererMode.rawValue)
                hash.combine(entry.renderState?.liveRenderingEnabled)
                hash.combine(entry.renderState?.hasEverStreamed)
                layoutHash.combine(entry.renderState?.rendererMode.rawValue)
                layoutHash.combine(entry.renderState?.liveRenderingEnabled)
                layoutHash.combine(entry.renderState?.hasEverStreamed)
                if let card = entry.executionCard {
                    hash.combine(entry.executionSnapshot?.digest)
                    layoutHash.combine(entry.executionSnapshot?.digest)
                    hash.combine(card.taskId); hash.combine(card.runId); hash.combine(card.status); hash.combine(card.title)
                    layoutHash.combine(card.taskId); layoutHash.combine(card.runId); layoutHash.combine(card.status); layoutHash.combine(card.title)
                }
                if let relay = entry.botRelayCard {
                    hash.combine(relay.senderId); hash.combine(relay.senderName); hash.combine(relay.body.utf16.count)
                    layoutHash.combine(relay.senderId); layoutHash.combine(relay.senderName); layoutHash.combine(relay.body.utf16.count)
                }
                // A frozen snapshot changes only with its render-state revision,
                // which is already included in renderDigest. Do not rehash prose.
                if let state = entry.compactState {
                    hash.combine(String(describing: state.status)); hash.combine(state.summary)
                    hash.combine(state.updatedAt); hash.combine(state.customCompletedTitle)
                    layoutHash.combine(String(describing: state.status)); layoutHash.combine(state.summary)
                    layoutHash.combine(state.updatedAt); layoutHash.combine(state.customCompletedTitle)
                }
            }
            return Self(
                id: id,
                blockIndex: blockIndex,
                entries: chunkEntries,
                orderedMessageIDs: orderedIDs,
                messageIDs: Set(orderedIDs),
                observesGenerationState: observesGen,
                observesIndependentTaskMode: observesIndep,
                hasResultCrossDeviceCard: hasResultCard,
                signature: hash.finalize(),
                layoutSignature: layoutHash.finalize()
            )
        }
    }

    private static func entriesMatch(_ lhs: [NativeTimelineEntry], _ rhs: [NativeTimelineEntry]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            let a = lhs[index]
            let b = rhs[index]
            if a.id != b.id ||
                a.renderDigest != b.renderDigest ||
                a.baseRenderDigest != b.baseRenderDigest ||
                a.renderToken != b.renderToken ||
                a.kind != b.kind ||
                a.isLastMessage != b.isLastMessage ||
                a.isStreaming != b.isStreaming ||
                a.hasEverStreamed != b.hasEverStreamed ||
                a.canAnimateInsertion != b.canAnimateInsertion ||
                a.isAssistantContinuation != b.isAssistantContinuation ||
                a.isGlobalStatusOnly != b.isGlobalStatusOnly ||
                a.isCompactedHistory != b.isCompactedHistory ||
                a.isTaskLive != b.isTaskLive ||
                a.variantInfo != b.variantInfo ||
                a.phoneToolGroup != b.phoneToolGroup ||
                a.assistantTurn != b.assistantTurn ||
                a.automationScreenshotGroup != b.automationScreenshotGroup ||
                a.renderState != b.renderState ||
                a.compactState != b.compactState ||
                a.executionCard != b.executionCard || a.executionSnapshot != b.executionSnapshot ||
                a.botRelayCard != b.botRelayCard ||
                a.message !== b.message ||
                a.observesGenerationState != b.observesGenerationState {
                return false
            }
        }
        return true
    }
}

/// Keep every local row in its original chunk. A remote turn occupies the gap
/// after the preceding visible message, including when another local turn is appended.
struct NativeTimelineDelegatedPlacement {
    var leading: [UnifiedDelegatedTimelineRow] = []
    var afterEntry: [String: [UnifiedDelegatedTimelineRow]] = [:]
    private(set) var approvalIDs = Set<String>()

    init(entries: [NativeTimelineEntry], sortedRows: [UnifiedDelegatedTimelineRow],
         after hiddenThrough: Date?, startingAt pageStart: Date? = nil) {
        guard !sortedRows.isEmpty else { return }
        var preceding: String?
        func place(_ rows: ArraySlice<UnifiedDelegatedTimelineRow>) {
            guard !rows.isEmpty else { return }
            // Only turns actually placed on this page replace a standalone banner.
            for case let .turn(run, _, _) in rows {
                if let approval = run.pendingApproval { approvalIDs.insert(approval.id) }
            }
            if let preceding { afterEntry[preceding, default: []].append(contentsOf: rows) }
            else { leading.append(contentsOf: rows) }
        }
        var remaining = sortedRows[...]
        // A completed continuation can already be in this page as a locally persisted
        // task_result. Keep the remote row until that exact work item is visible.
        if sortedRows.contains(where: { $0.continuationResultKey != nil }) {
            let local = Set(entries.compactMap { $0.remoteResultKey ?? $0.crossDeviceCard?.cardId })
            remaining = sortedRows.filter { row in
                guard let key = row.continuationResultKey else { return true }
                return !local.contains(key)
            }[...]
        }
        // The previous hidden message is exclusive. The first loaded message is inclusive.
        if let boundary = hiddenThrough ?? pageStart {
            while let row = remaining.first {
                let date = row.date ?? .distantPast
                guard date < boundary || (hiddenThrough != nil && date == boundary) else { break }
                if row.date == nil && row.requiresLivePlacement { place(remaining.prefix(1)) }
                remaining = remaining.dropFirst()
            }
        }
        for entry in entries {
            if let message = entry.message {
                if let boundary = entry.createdAtDate ?? ChatContextSnapshot.date(from: message.createdAt) {
                    let older = remaining.prefix { ($0.date ?? .distantPast) <= boundary }
                    place(older)
                    remaining = remaining.dropFirst(older.count)
                }
                preceding = entry.id
            } else if entry.kind == .contextMarker {
                preceding = entry.id
            }
            if remaining.isEmpty { break }
        }
        place(remaining)
    }

    func rows(in chunk: NativeTimelineChunk) -> [String: [UnifiedDelegatedTimelineRow]] {
        guard !afterEntry.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: chunk.entries.compactMap { entry in
            afterEntry[entry.id].map { (entry.id, $0) }
        })
    }
}
