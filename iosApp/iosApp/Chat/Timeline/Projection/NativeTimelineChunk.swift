import Foundation

/// Absolute message indices keep every row in the same block across prepends.
/// Markers after a message belong to that message's block; the bottom anchor
/// remains in its own stable block instead of moving as the history grows.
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

    static func group(_ entries: [NativeTimelineEntry], reusing previousChunks: [Self]? = nil) -> [Self] {
        var groups: [(id: String, blockIndex: Int?, entries: [NativeTimelineEntry])] = []
        var previousMessageBlock: (id: String, blockIndex: Int)?
        for entry in entries {
            let blockID: String
            let blockIndex: Int?
            if let index = entry.index {
                let b = index / 10
                blockID = "chunk-\(b)"
                blockIndex = b
                previousMessageBlock = (blockID, b)
            } else if entry.kind == .contextMarker, let previousMessageBlock,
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
                hash.combine(entry.renderToken); hash.combine(String(describing: entry.kind))
                if entry.isGenerating && entry.isLastMessage { hash.combine(true) }
                hash.combine(entry.isStreaming)
                hash.combine(entry.hasEverStreamed); hash.combine(entry.canAnimateInsertion)
                hash.combine(entry.isAssistantContinuation); hash.combine(entry.isGlobalStatusOnly)
                hash.combine(entry.isCompactedHistory); hash.combine(entry.isTaskLive)
                hash.combine(entry.variantInfo?.variantCount); hash.combine(entry.variantInfo?.selectedIndex)
                hash.combine(entry.phoneToolGroup?.signature); hash.combine(entry.assistantTurn?.signature); hash.combine(entry.automationScreenshotGroup?.signature)
                hash.combine(entry.renderState?.rendererMode.rawValue)
                hash.combine(entry.renderState?.liveRenderingEnabled)
                hash.combine(entry.renderState?.hasEverStreamed)
                // A frozen snapshot changes only with its render-state revision,
                // which is already included in renderDigest. Do not rehash prose.
                if let state = entry.compactState {
                    hash.combine(String(describing: state.status)); hash.combine(state.summary)
                    hash.combine(state.updatedAt); hash.combine(state.customCompletedTitle)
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
                signature: hash.finalize()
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

    init(entries: [NativeTimelineEntry], sortedRows: [UnifiedDelegatedTimelineRow], after hiddenThrough: Date?) {
        guard !sortedRows.isEmpty else { return }
        var remaining = sortedRows[...]
        if let hiddenThrough {
            remaining = remaining.drop { ($0.date ?? .distantPast) <= hiddenThrough }
        }
        var preceding: String?
        func place(_ rows: ArraySlice<UnifiedDelegatedTimelineRow>) {
            guard !rows.isEmpty else { return }
            if let preceding { afterEntry[preceding, default: []].append(contentsOf: rows) }
            else { leading.append(contentsOf: rows) }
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
