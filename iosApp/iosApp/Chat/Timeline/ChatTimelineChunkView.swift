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
    let hasActivityAnchor: Bool
    let contextCompactState: ChatContextCompactState
    let callbacks: ChatTimelineChunkCallbacks
    let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    let delegatedRowView: (UnifiedDelegatedTimelineRow) -> DelegatedContent
    let entryView: (NativeTimelineEntry) -> EntryContent

    static func == (lhs: Self, rhs: Self) -> Bool {
        ChatRenderProbe.record("chunk-compare", id: lhs.chunk.id)
        return lhs.chunk.signature == rhs.chunk.signature &&
            lhs.presentationSignature == rhs.presentationSignature &&
            lhs.tracksInitialHistoryPosition == rhs.tracksInitialHistoryPosition &&
            lhs.activity == rhs.activity &&
            lhs.delegatedAfterEntry == rhs.delegatedAfterEntry &&
            lhs.hasActivityAnchor == rhs.hasActivityAnchor
    }

    private var chunkLayoutSignature: Int {
        var hash = Hasher()
        hash.combine(chunk.layoutSignature)
        hash.combine(presentationSignature)
        hash.combine(hasActivityAnchor)
        if let activity {
            hash.combine(true)
            hash.combine(activity.anchorMessageID)
            hash.combine(activity.presentation.kind)
            hash.combine(activity.presentation.title)
            hash.combine(activity.presentation.detail)
            hash.combine(activity.showsThought)
            hash.combine(activity.liveReasoningSummary)
            hash.combine(activity.tool?.toolCallId)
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
        if let anchorID = activity?.anchorMessageID, !chunk.messageIDs.contains(anchorID) {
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
        if let messageId = entry.messageId, messageId == activity?.anchorMessageID {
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
                    let activityHere = entry.messageId != nil && entry.messageId == activity?.anchorMessageID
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
                    if entry.kind == .bottomAnchor, let activity, !hasActivityAnchor {
                        ChatTimelineActivityRowView(activity: activity, showAgentName: true, onAction: { callbacks.action($0) })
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
                        } else if let activity, statusReplacesEntry {
                            ChatTimelineActivityRowView(activity: activity, showAgentName: !entry.isAssistantContinuation, onAction: { callbacks.action($0) })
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
                    if let activity, activityHere, !statusReplacesEntry, activity.shouldDisplayBelow(entry) {
                        // 仅当当前轮气泡正在吐正文时收起进度行（防流式结束 28pt 下坠）；工具执行与次轮思考仍展示在首轮气泡下方。
                        let isAfterUserMessage = entry.role == MessageRole.user
                        let showHeaderOnActivity = isAfterUserMessage || (awaitingSegmentedFirstBlock && !entry.isAssistantContinuation)
                        let activityTopSpacing: CGFloat = isAfterUserMessage
                            ? 14
                            : (awaitingSegmentedFirstBlock
                                ? (hasHistoryBoundaryAnchor ? 0 : topSpacing)
                                : ChatLayout.assistantPartSpacing)
                        ChatTimelineActivityRowView(activity: activity, showAgentName: showHeaderOnActivity, onAction: { callbacks.action($0) })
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
}

/// Narrow observer leaf for an active chunk (or history section when anchored there)
/// so reading `activitySource.activity` never invalidates `NativeChatTimelineView.body`.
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

    var body: some View {
        let resolvedActivity = staticActivity ?? activitySource?.activity
        let chunkActivity = resolvedActivity.flatMap { value in
            chunk.messageIDs.contains(value.anchorMessageID) ||
                (!hasActivityAnchor && chunk.entries.contains { $0.kind == .bottomAnchor }) ? value : nil
        }
        let effectivePresentationSignature: Int = {
            guard let chunkActivity else { return basePresentationSignature }
            var hasher = Hasher()
            hasher.combine(basePresentationSignature)
            hasher.combine(chunkActivity.taskSlot?.currentRoundAssistantMessageId)
            return hasher.finalize()
        }()
        ChatTimelineChunkView(
            chunk: chunk,
            presentationSignature: effectivePresentationSignature,
            firstEntryID: firstEntryID,
            historyLoadTriggerID: historyLoadTriggerID,
            tracksInitialHistoryPosition: tracksInitialHistoryPosition,
            historyBoundaryIDs: historyBoundaryIDs,
            activity: chunkActivity,
            hasActivityAnchor: hasActivityAnchor,
            contextCompactState: contextCompactState,
            callbacks: callbacks,
            delegatedAfterEntry: delegatedAfterEntry,
            delegatedRowView: delegatedRowView,
            entryView: entryView
        ).equatable()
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
