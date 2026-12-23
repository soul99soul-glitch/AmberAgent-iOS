import SwiftUI
import Shared

/// Reference callbacks stay current when an unchanged history chunk skips body.
@MainActor
final class ChatTimelineChunkCallbacks: Equatable {
    nonisolated static func == (lhs: ChatTimelineChunkCallbacks, rhs: ChatTimelineChunkCallbacks) -> Bool {
        lhs === rhs
    }

    var boundary: (String, CGFloat?, CGFloat?) -> Void = { _, _, _ in }
    var openLoadedReply: (MacGatewayCloudDialogueReplyTo) -> Bool = { _ in false }
    var action: (ChatListAction) -> Void = { _ in }
}

struct ChatTimelineChunkView<EntryContent: View, DelegatedContent: View>: View, @MainActor Equatable {
    let chunk: NativeTimelineChunk
    let presentationSignature: Int
    let firstEntryID: String?
    let historyLoadTriggerID: String?
    let tracksInitialHistoryPosition: Bool
    let historyBoundaryIDs: Set<String>
    let activity: ChatTimelineActivity?
    let activityStructuralKey: ChatTimelineActivityStructuralKey?
    let activitySource: ChatTimelineActivityBox?
    let activityCarrier: ChatTimelineChunkActivityCarrier?
    let hasActivityAnchor: Bool
    let contextCompactState: ChatContextCompactState
    let callbacks: ChatTimelineChunkCallbacks
    let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    let delegatedRowView: (UnifiedDelegatedTimelineRow) -> DelegatedContent
    let entryView: (NativeTimelineEntry) -> EntryContent

    init(
        chunk: NativeTimelineChunk,
        presentationSignature: Int,
        firstEntryID: String?,
        historyLoadTriggerID: String?,
        tracksInitialHistoryPosition: Bool,
        historyBoundaryIDs: Set<String>,
        activity: ChatTimelineActivity?,
        activityStructuralKey: ChatTimelineActivityStructuralKey? = nil,
        activitySource: ChatTimelineActivityBox? = nil,
        activityCarrier: ChatTimelineChunkActivityCarrier? = nil,
        hasActivityAnchor: Bool,
        contextCompactState: ChatContextCompactState,
        callbacks: ChatTimelineChunkCallbacks,
        delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]],
        delegatedRowView: @escaping (UnifiedDelegatedTimelineRow) -> DelegatedContent,
        entryView: @escaping (NativeTimelineEntry) -> EntryContent
    ) {
        self.chunk = chunk
        self.presentationSignature = presentationSignature
        self.firstEntryID = firstEntryID
        self.historyLoadTriggerID = historyLoadTriggerID
        self.tracksInitialHistoryPosition = tracksInitialHistoryPosition
        self.historyBoundaryIDs = historyBoundaryIDs
        self.activity = activity
        self.activityStructuralKey = activityStructuralKey ?? activity?.structuralKey
        self.activitySource = activitySource
        self.activityCarrier = activityCarrier
        self.hasActivityAnchor = hasActivityAnchor
        self.contextCompactState = contextCompactState
        self.callbacks = callbacks
        self.delegatedAfterEntry = delegatedAfterEntry
        self.delegatedRowView = delegatedRowView
        self.entryView = entryView
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        ChatRenderProbe.record("chunk-compare", id: lhs.chunk.id)
        let activityMatches: Bool
        if lhs.activityCarrier != nil || rhs.activityCarrier != nil
            || lhs.activitySource != nil || rhs.activitySource != nil {
            activityMatches = lhs.activityCarrier === rhs.activityCarrier
                && lhs.activitySource === rhs.activitySource
                && lhs.activityStructuralKey == rhs.activityStructuralKey
        } else {
            activityMatches = lhs.activity == rhs.activity
        }
        return lhs.presentationSignature == rhs.presentationSignature &&
            lhs.tracksInitialHistoryPosition == rhs.tracksInitialHistoryPosition &&
            activityMatches &&
            lhs.delegatedAfterEntry == rhs.delegatedAfterEntry &&
            lhs.hasActivityAnchor == rhs.hasActivityAnchor &&
            (lhs.chunk.signature == rhs.chunk.signature || sameVisibleToolTurn(lhs.chunk, rhs.chunk))
    }

    // Only suppress the SwiftUI subtree update. The projection, tool sheet and activity
    // owners still receive every receipt, including output-only changes of the same size.
    private static func sameVisibleToolTurn(_ lhs: NativeTimelineChunk, _ rhs: NativeTimelineChunk) -> Bool {
        func hasVisibleTool(_ turn: ChatAssistantTurnRole) -> Bool {
            turn.progress?.tools.contains { tool in
                let facts = NativeTimelineToolFactsCache.facts(for: tool)
                return facts.isMediaBearing || facts.isPendingApproval || facts.isPhoneTool
                    || facts.isAutomationScreenshotTool
            } ?? false
        }
        // Isolated active streaming tail chunk: when an earlier tool message in the same turn
        // receives a non-media tool output, `assistantTurn?.signature` changes even though the
        // streaming reply message itself (`a.message === b.message`) and its media tools did not.
        if lhs.entries.count == 1, rhs.entries.count == 1,
           let a = lhs.entries.first, let b = rhs.entries.first,
           a.id == b.id, a.index == b.index,
           a.kind == .message, b.kind == .message,
           let msgA = a.message, let msgB = b.message, msgA === msgB,
           a.isStreaming == b.isStreaming,
           a.isLastMessage == b.isLastMessage,
           a.hasEverStreamed == b.hasEverStreamed,
           a.isAssistantContinuation == b.isAssistantContinuation,
           a.isGlobalStatusOnly == b.isGlobalStatusOnly,
           a.isCompactedHistory == b.isCompactedHistory,
           a.isTaskLive == b.isTaskLive,
           a.renderState == b.renderState,
           a.canAnimateInsertion == b.canAnimateInsertion,
           a.variantInfo == b.variantInfo,
           a.displayTexts == b.displayTexts,
           a.phoneToolGroup == b.phoneToolGroup,
           a.automationScreenshotGroup == b.automationScreenshotGroup,
           a.executionCard == b.executionCard,
           a.botRelayCard == b.botRelayCard,
           a.crossDeviceCard == b.crossDeviceCard,
           a.voiceCallCard == b.voiceCallCard,
           let left = a.assistantTurn, let right = b.assistantTurn,
           let base = a.baseRenderDigest, base == b.baseRenderDigest,
           left.isCollapsedMember == right.isCollapsedMember,
           left.progress?.isComposingReply == right.progress?.isComposingReply,
           left.progress?.isLive == right.progress?.isLive,
           left.progress?.hasPendingToolCall == right.progress?.hasPendingToolCall,
           !hasVisibleTool(left), !hasVisibleTool(right) {
            return true
        }
        func composingMessage(_ entry: NativeTimelineEntry) -> UIMessage? {
            guard entry.isLastMessage, entry.role == .assistant,
                  let turn = entry.assistantTurn, turn.progress?.isComposingReply == true,
                  !hasVisibleTool(turn),
                  !entry.isStreaming, !entry.isTaskLive, !entry.isCompactedHistory, !entry.isGlobalStatusOnly,
                  !entry.displayTexts.isEmpty, entry.phoneToolGroup == nil, entry.automationScreenshotGroup == nil,
                  entry.executionCard == nil, entry.botRelayCard == nil, entry.crossDeviceCard == nil,
                  entry.voiceCallCard == nil, let message = entry.message, message.role == .assistant,
                  message.finishedAt == nil, message.annotations.isEmpty else { return nil }
            return message
        }
        guard let a = lhs.entries.last, let b = rhs.entries.last, a.id == b.id, a.index == b.index,
              let old = composingMessage(a), let new = composingMessage(b), old !== new,
              a.isAssistantContinuation == b.isAssistantContinuation,
              a.hasEverStreamed == b.hasEverStreamed, a.renderState == b.renderState,
              a.canAnimateInsertion == b.canAnimateInsertion, a.variantInfo == b.variantInfo,
              a.displayTexts == b.displayTexts,
              lhs.entries.dropLast().elementsEqual(rhs.entries.dropLast()) else { return false }
        let before = ChatPreparedMessageIdentityCache.shared.identity(for: old).cachedParts
        let after = ChatPreparedMessageIdentityCache.shared.identity(for: new).cachedParts
        return before.elementsEqual(after) { left, right in
            switch (left, right) {
            case let (x as UIMessagePart.Text, y as UIMessagePart.Text):
                return x.metadata == nil && y.metadata == nil && x.text == y.text
            case let (x as UIMessagePart.Tool, y as UIMessagePart.Tool):
                let first = NativeTimelineToolFactsCache.facts(for: x)
                let last = NativeTimelineToolFactsCache.facts(for: y)
                return !first.isMediaBearing && !last.isMediaBearing &&
                    !first.isPhoneTool && !last.isPhoneTool &&
                    first.toolCallId == last.toolCallId && x.toolName == y.toolName &&
                    first.outputIsEmpty == last.outputIsEmpty &&
                    first.approvalAndMetadataSignature == last.approvalAndMetadataSignature
            default: return false
            }
        }
    }

    private var chunkLayoutSignature: Int {
        var hash = Hasher()
        hash.combine(chunk.layoutSignature)
        hash.combine(presentationSignature)
        hash.combine(hasActivityAnchor)
        // Strip high-frequency `presentation.title` / `tool?.toolCallId` / `liveReasoningSummary`
        // from chunk layout invalidation; live text updates are isolated in `ChatTimelineLiveActivityRowLeaf`.
        if let key = activityStructuralKey {
            hash.combine(true)
            hash.combine(key.anchorMessageID)
            hash.combine(key.isGeneratingKind)
            hash.combine(key.currentRoundAssistantMessageID)
        } else {
            hash.combine(false)
        }
        hash.combine(delegatedAfterEntry.count)
        if !delegatedAfterEntry.isEmpty {
            for entry in chunk.entries {
                guard let rows = delegatedAfterEntry[entry.id] else { continue }
                hash.combine(entry.id)
                hash.combine(rows.count)
                for row in rows {
                    Self.hashDelegatedRow(row, into: &hash)
                }
            }
        }
        return hash.finalize()
    }

    private var trackedRowIDs: [String] {
        var ids = chunk.orderedMessageIDs
        if !delegatedAfterEntry.isEmpty {
            for entry in chunk.entries {
                if let rows = delegatedAfterEntry[entry.id] {
                    for row in rows { ids.append(row.id) }
                }
            }
        }
        if let anchorID = activityStructuralKey?.anchorMessageID, !chunk.messageIDs.contains(anchorID) {
            ids.append(anchorID)
        }
        return ids
    }

    static func hashDelegatedRow(_ row: UnifiedDelegatedTimelineRow, into hasher: inout Hasher) {
        hasher.combine(row.id)
        switch row {
        case let .turn(run, attached, _):
            hasher.combine(run.badge)
            hasher.combine(run.statusLine)
            hasher.combine(run.resultText?.utf16.count ?? -1)
            hasher.combine(run.canStop)
            hasher.combine(run.canFollowup)
            hasher.combine(run.isReceiptUnconfirmed)
            hasher.combine(run.isOutcomeUnknown)
            hasher.combine(run.pendingApproval?.id)
            hasher.combine(run.sourceAnnotations.count)
            hasher.combine(attached.count)
            for event in attached {
                hasher.combine(event.id)
                hasher.combine(event.text.utf16.count)
                hasher.combine(event.outcome)
            }
        case let .event(event, _):
            hasher.combine(event.id)
            hasher.combine(event.text.utf16.count)
            hasher.combine(event.outcome)
        }
    }

    private struct SubAgentResultBatching {
        let batchesByHeadID: [String: [ChatSubAgentResultItem]]
        let collapsedMemberIDs: Set<String>
    }

    private func computeSubAgentResultBatching() -> SubAgentResultBatching {
        let entries = chunk.entries
        guard entries.count >= 2 else {
            return SubAgentResultBatching(batchesByHeadID: [:], collapsedMemberIDs: [])
        }
        var batchesByHeadID: [String: [ChatSubAgentResultItem]] = [:]
        var collapsedMemberIDs: Set<String> = []
        var index = 0
        while index < entries.count {
            guard isBatchableSubAgentResult(entries[index], allowHistoryBoundary: true) else {
                index += 1
                continue
            }
            var end = index + 1
            while end < entries.count,
                  isBatchableSubAgentResult(entries[end], allowHistoryBoundary: false) {
                end += 1
            }
            if end - index >= 2 {
                let items = (index..<end).compactMap { makeSubAgentResultItem(from: entries[$0]) }
                if items.count >= 2 {
                    batchesByHeadID[entries[index].id] = items
                    for collapsedIndex in (index + 1)..<end {
                        collapsedMemberIDs.insert(entries[collapsedIndex].id)
                    }
                }
            }
            index = end
        }
        return SubAgentResultBatching(
            batchesByHeadID: batchesByHeadID,
            collapsedMemberIDs: collapsedMemberIDs
        )
    }

    private func isBatchableSubAgentResult(
        _ entry: NativeTimelineEntry,
        allowHistoryBoundary: Bool
    ) -> Bool {
        guard entry.kind == .message,
              let message = entry.message,
              ChatMessageProjector.isSubAgentResult(message),
              entry.executionCard == nil,
              entry.botRelayCard == nil,
              delegatedAfterEntry[entry.id] == nil else {
            return false
        }
        if let messageId = entry.messageId, messageId == activityStructuralKey?.anchorMessageID {
            return false
        }
        if !allowHistoryBoundary,
           entry.id == historyLoadTriggerID || historyBoundaryIDs.contains(entry.id) {
            return false
        }
        return true
    }

    private func makeSubAgentResultItem(from entry: NativeTimelineEntry) -> ChatSubAgentResultItem? {
        guard let message = entry.message else { return nil }
        let sender = entry.mailboxSender ?? IosMailboxMessageBridge.shared.sender(message: message) ?? "subagent"
        let parts = Array(message.parts)
        let body = parts.enumerated().compactMap { partIndex, part -> String? in
            guard let textPart = part as? UIMessagePart.Text else { return nil }
            let text = entry.displayTexts[partIndex] ?? IOSSubAgentOutputProjection.userFacingMailboxDisplayText(part: textPart)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }.joined(separator: "\n\n")
        return ChatSubAgentResultItem(
            id: entry.id,
            sender: sender,
            nickname: entry.mailboxPixelNickname,
            displayText: body,
            reportReference: entry.mailboxReportReference
        )
    }

    var body: some View {
        let _ = ChatRenderProbe.record("chunk", id: chunk.id)
        let subAgentBatches = computeSubAgentResultBatching()
        ChatTimelineChunkLayout(
            chunkID: chunk.id,
            orderedMessageIDs: trackedRowIDs,
            tracksChunkInvalidation: true,
            layoutSignature: chunkLayoutSignature
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(chunk.entries) { entry in
                    let isCollapsedSubAgentBatchMember = subAgentBatches.collapsedMemberIDs.contains(entry.id)
                    let observesHistoryBoundary = entry.id == historyLoadTriggerID
                    let hasHistoryBoundaryAnchor = observesHistoryBoundary || historyBoundaryIDs.contains(entry.id)
                    let activityHere = entry.messageId != nil && entry.messageId == activityStructuralKey?.anchorMessageID
                    let awaitingSegmentedFirstBlock = entry.isAwaitingSegmentedFirstBlock
                    let statusReplacesEntry = activityHere && entry.isGlobalStatusOnly
                    let isHiddenStatus = isCollapsedSubAgentBatchMember ||
                        (entry.isGlobalStatusOnly && !statusReplacesEntry) ||
                        entry.automationScreenshotGroup?.isCollapsedMember == true ||
                        entry.kind == .pendingAssistant ||
                        entry.kind == .visionRecognition ||
                        (entry.kind == .contextMarker &&
                         (entry.compactState ?? contextCompactState).status != .completed)
                    // Hidden status-only entries must not leave per-task gaps in the timeline.
                    let topSpacing: CGFloat = entry.id == firstEntryID ||
                        isHiddenStatus ? 0 : (
                        entry.isAssistantContinuation ? ChatLayout.assistantPartSpacing : 14
                    )
                    if hasHistoryBoundaryAnchor {
                        Color.clear
                            .frame(height: 0)
                            .id("history-boundary-" + entry.id)
                            .accessibilityHidden(true)
                            .onGeometryChange(for: CGFloat?.self) { [tracksInitialHistoryPosition] proxy in
                                guard observesHistoryBoundary,
                                      let viewport = proxy.bounds(of: .scrollView),
                                      viewport.height > 0 else { return nil }
                                let relativeTop = -viewport.minY / viewport.height
                                if tracksInitialHistoryPosition { return relativeTop }
                                return relativeTop < 0 ? -1 : relativeTop
                            } action: { previous, current in
                                guard observesHistoryBoundary else { return }
                                callbacks.boundary(entry.id, previous, current)
                            }
                            .padding(.top, topSpacing)
                    }
                    if entry.kind == .bottomAnchor, activityStructuralKey != nil, !hasActivityAnchor {
                        activityLeafView(showAgentName: true)
                            .padding(.top, entry.id == firstEntryID ? 0 : 14)
                    }
                    let suppressesEntryTopSpacing = hasHistoryBoundaryAnchor ||
                        (!statusReplacesEntry && awaitingSegmentedFirstBlock)
                    Group {
                        if isCollapsedSubAgentBatchMember {
                            EmptyView()
                        } else if let batchItems = subAgentBatches.batchesByHeadID[entry.id] {
                            ChatSubAgentReturnStackCapsule(items: batchItems)
                                .environment(\.markdownLayoutInvalidationID, entry.messageId ?? entry.id)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(entry.id)
                        } else if activityStructuralKey != nil, statusReplacesEntry {
                            activityLeafView(showAgentName: !entry.isAssistantContinuation)
                                .id(entry.id)
                        } else if entry.kind == .message,
                                  let executionCard = entry.executionCard {
                            ChatExecutionCardView(
                                card: executionCard,
                                conclusionText: entry.executionCardConclusionText ?? entry.message?.plainDisplayText() ?? ""
                            )
                            .id(entry.id)
                        } else if entry.kind == .message,
                                  entry.role == MessageRole.user,
                                  let relayCard = entry.botRelayCard {
                            ChatBotRelayCardView(card: relayCard)
                                .id(entry.id)
                        } else {
                            entryView(entry)
                        }
                    }
                    .padding(.top, suppressesEntryTopSpacing ? 0 : topSpacing)
                    if let key = activityStructuralKey, activityHere, !statusReplacesEntry, shouldDisplayActivityBelow(entry, key: key) {
                        // 仅当当前轮气泡正在吐正文时收起进度行（防流式结束 28pt 下坠）；工具执行与次轮思考仍展示在首轮气泡下方。
                        let isAfterUserMessage = entry.role == MessageRole.user
                        let showHeaderOnActivity = isAfterUserMessage || (awaitingSegmentedFirstBlock && !entry.isAssistantContinuation)
                        let activityTopSpacing: CGFloat = isAfterUserMessage
                            ? 14
                            : (awaitingSegmentedFirstBlock
                                ? (hasHistoryBoundaryAnchor ? 0 : topSpacing)
                                : ChatLayout.assistantPartSpacing)
                        activityLeafView(showAgentName: showHeaderOnActivity)
                            .padding(.top, activityTopSpacing)
                    }
                    if let rows = delegatedAfterEntry[entry.id] {
                        ForEach(rows, content: delegatedRowView)
                    }
                }
            }
            .scrollTargetLayout()
        }
    }

    private func shouldDisplayActivityBelow(
        _ entry: NativeTimelineEntry,
        key: ChatTimelineActivityStructuralKey
    ) -> Bool {
        if entry.role == MessageRole.user || !entry.hasVisibleBodyText || entry.isAwaitingSegmentedFirstBlock {
            return true
        }
        guard key.isGeneratingKind else { return true }
        return key.currentRoundAssistantMessageID.map { $0 != entry.messageId } ?? false
    }

    @ViewBuilder
    private func activityLeafView(showAgentName: Bool) -> some View {
        if activityCarrier != nil || activitySource != nil {
            ChatTimelineLiveActivityRowLeaf(
                activitySource: activitySource,
                carrier: activityCarrier,
                fallbackActivity: activity,
                anchorMessageID: activityStructuralKey?.anchorMessageID,
                showAgentName: showAgentName,
                onAction: { callbacks.action($0) }
            )
        } else if let activity {
            ChatTimelineActivityRowView(
                activity: activity,
                showAgentName: showAgentName,
                onAction: { callbacks.action($0) }
            )
        }
    }
}

/// Narrow observer leaf for an active chunk (or history section when anchored there)
/// so reading `activitySource.structuralKey` never invalidates `NativeChatTimelineView.body`
/// or triggers `ChatTimelineChunkView` rebuilds when tool titles/summaries tick.
struct ChatTimelineActiveChunkHost<EntryContent: View, DelegatedContent: View>: View {
    let chunk: NativeTimelineChunk
    let staticActivity: ChatTimelineActivity?
    let activitySource: ChatTimelineActivityBox?
    let hasActivityAnchor: Bool
    let basePresentationSignature: Int
    let firstEntryID: String?
    let historyLoadTriggerID: String?
    let tracksInitialHistoryPosition: Bool
    let historyBoundaryIDs: Set<String>
    let contextCompactState: ChatContextCompactState
    let callbacks: ChatTimelineChunkCallbacks
    let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    let delegatedRowView: (UnifiedDelegatedTimelineRow) -> DelegatedContent
    let entryView: (NativeTimelineEntry) -> EntryContent
    @State private var staticActivityCarrier = ChatTimelineChunkActivityCarrier()

    private func belongsToChunk(anchorMessageID: String) -> Bool {
        chunk.messageIDs.contains(anchorMessageID) ||
            (!hasActivityAnchor && chunk.entries.contains { $0.kind == .bottomAnchor })
    }

    var body: some View {
        let resolvedStatic = staticActivity.flatMap { belongsToChunk(anchorMessageID: $0.anchorMessageID) ? $0 : nil }
        // Dynamic Observation: only read `activitySource?.structuralKey` (never `.activity`),
        // so high-frequency title/tool ticks bypass `ChatTimelineActiveChunkHost` completely.
        let structuralKey: ChatTimelineActivityStructuralKey? = {
            if let resolvedStatic {
                return resolvedStatic.structuralKey
            }
            if staticActivity == nil, let key = activitySource?.structuralKey, belongsToChunk(anchorMessageID: key.anchorMessageID) {
                return key
            }
            return nil
        }()
        let effectivePresentationSignature: Int = {
            guard let structuralKey else { return basePresentationSignature }
            var hasher = Hasher()
            hasher.combine(basePresentationSignature)
            hasher.combine(structuralKey.currentRoundAssistantMessageID)
            return hasher.finalize()
        }()
        let chunkHasBottomAnchor = chunk.entries.contains { $0.kind == .bottomAnchor }
        let usesLiveSource = staticActivity == nil && structuralKey != nil
        let usesStaticCarrier = resolvedStatic != nil
        ChatTimelineChunkView(
            chunk: chunk,
            presentationSignature: effectivePresentationSignature,
            firstEntryID: firstEntryID,
            historyLoadTriggerID: historyLoadTriggerID,
            tracksInitialHistoryPosition: tracksInitialHistoryPosition,
            historyBoundaryIDs: historyBoundaryIDs,
            activity: resolvedStatic,
            activityStructuralKey: structuralKey,
            activitySource: usesLiveSource ? activitySource : nil,
            activityCarrier: usesStaticCarrier ? staticActivityCarrier : nil,
            hasActivityAnchor: chunkHasBottomAnchor ? hasActivityAnchor : true,
            contextCompactState: contextCompactState,
            callbacks: callbacks,
            delegatedAfterEntry: delegatedAfterEntry,
            delegatedRowView: delegatedRowView,
            entryView: entryView
        ).equatable()
        .onChange(of: resolvedStatic, initial: true) { _, next in
            staticActivityCarrier.update(next)
        }
    }
}

/// Narrow observer wrapper used only when the active status anchor targets a historical chunk.
struct ChatTimelineHistorySectionActivityHost<EntryContent: View, DelegatedContent: View>: View {
    let chunks: [NativeTimelineChunk]
    let orderedMessageIDs: [String]
    let baseSectionSignature: Int
    let tracksSectionInvalidation: Bool
    let staticActivity: ChatTimelineActivity?
    let activitySource: ChatTimelineActivityBox?
    let observesActivitySource: Bool
    let firstEntryID: String?
    let historyLoadTriggerID: String?
    let tracksInitialHistoryPosition: Bool
    let historyBoundaryIDs: Set<String>
    let hasActivityAnchor: Bool
    let contextCompactState: ChatContextCompactState
    let callbacks: ChatTimelineChunkCallbacks
    let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    let presentationSignatureForChunk: (NativeTimelineChunk, ChatTimelineActivity?) -> Int
    let delegatedRowView: (UnifiedDelegatedTimelineRow) -> DelegatedContent
    let entryView: (NativeTimelineEntry) -> EntryContent

    var body: some View {
        // Dynamic Observation tracking: when `observesActivitySource == false`, `activitySource?.activity`
        // is not read at all so the history section keeps zero activity subscriptions while preserving
        // a single stable structural view identity across active -> idle transitions.
        let resolvedActivity = staticActivity ?? (observesActivitySource ? activitySource?.activity : nil)
        let historyActivity = resolvedActivity.flatMap { value in
            chunks.contains(where: { $0.messageIDs.contains(value.anchorMessageID) }) ? value : nil
        }
        let sectionSignature: Int = {
            guard let historyActivity else { return baseSectionSignature }
            var hasher = Hasher()
            hasher.combine(baseSectionSignature)
            hasher.combine(historyActivity.taskSlot?.currentRoundAssistantMessageId)
            return hasher.finalize()
        }()
        ChatTimelineHistorySectionView(
            chunks: chunks,
            orderedMessageIDs: orderedMessageIDs,
            sectionSignature: sectionSignature,
            tracksSectionInvalidation: tracksSectionInvalidation,
            firstEntryID: firstEntryID,
            historyLoadTriggerID: historyLoadTriggerID,
            tracksInitialHistoryPosition: tracksInitialHistoryPosition,
            historyBoundaryIDs: historyBoundaryIDs,
            activity: historyActivity,
            hasActivityAnchor: hasActivityAnchor,
            contextCompactState: contextCompactState,
            callbacks: callbacks,
            delegatedAfterEntry: delegatedAfterEntry,
            presentationSignatureForChunk: { chunk in
                presentationSignatureForChunk(chunk, historyActivity)
            },
            delegatedRowView: delegatedRowView,
            entryView: entryView
        ).equatable()
    }
}

/// Equatable container isolating settled historical chunks from active-tail updates.
/// When only the active reply changes, this skips comparing every historical chunk
/// and caches the entire settled history height at the section boundary.
struct ChatTimelineHistorySectionView<EntryContent: View, DelegatedContent: View>: View, @MainActor Equatable {
    let chunks: [NativeTimelineChunk]
    let orderedMessageIDs: [String]
    let sectionSignature: Int
    let tracksSectionInvalidation: Bool
    let firstEntryID: String?
    let historyLoadTriggerID: String?
    let tracksInitialHistoryPosition: Bool
    let historyBoundaryIDs: Set<String>
    let activity: ChatTimelineActivity?
    let hasActivityAnchor: Bool
    let contextCompactState: ChatContextCompactState
    let callbacks: ChatTimelineChunkCallbacks
    let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    let presentationSignatureForChunk: (NativeTimelineChunk) -> Int
    let delegatedRowView: (UnifiedDelegatedTimelineRow) -> DelegatedContent
    let entryView: (NativeTimelineEntry) -> EntryContent

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sectionSignature == rhs.sectionSignature &&
            lhs.tracksInitialHistoryPosition == rhs.tracksInitialHistoryPosition &&
            lhs.activity == rhs.activity &&
            lhs.hasActivityAnchor == rhs.hasActivityAnchor &&
            lhs.delegatedAfterEntry == rhs.delegatedAfterEntry
    }

    var body: some View {
        ChatTimelineChunkLayout(
            chunkID: "history-section",
            orderedMessageIDs: orderedMessageIDs,
            tracksChunkInvalidation: tracksSectionInvalidation && activity == nil,
            layoutSignature: sectionSignature
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(chunks) { chunk in
                    let chunkActivity = activity.flatMap { value in
                        chunk.messageIDs.contains(value.anchorMessageID) ? value : nil
                    }
                    ChatTimelineChunkView(
                        chunk: chunk,
                        presentationSignature: presentationSignatureForChunk(chunk),
                        firstEntryID: firstEntryID,
                        historyLoadTriggerID: historyLoadTriggerID,
                        tracksInitialHistoryPosition: tracksInitialHistoryPosition,
                        historyBoundaryIDs: historyBoundaryIDs,
                        activity: chunkActivity,
                        hasActivityAnchor: hasActivityAnchor,
                        contextCompactState: contextCompactState,
                        callbacks: callbacks,
                        delegatedAfterEntry: Dictionary(uniqueKeysWithValues: chunk.entries.compactMap { entry in
                            delegatedAfterEntry[entry.id].map { (entry.id, $0) }
                        }),
                        delegatedRowView: delegatedRowView,
                        entryView: entryView
                    ).equatable()
                }
            }
            .scrollTargetLayout()
        }
    }
}
