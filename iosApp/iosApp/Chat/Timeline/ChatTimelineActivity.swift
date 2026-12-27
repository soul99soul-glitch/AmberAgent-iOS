import SwiftUI
import Shared

/// Isolated observable carrier for the single timeline activity row so high-frequency
/// `runActivityRevision` / `liveSummaryState` updates never invalidate `ChatTimelineSignalHost`
/// or `NativeChatTimelineView.body`.
@MainActor
@Observable
final class ChatTimelineActivityBox {
    /// Changes only when the anchor message ID changes (at most once per turn),
    /// keeping `NativeChatTimelineView.body` quiet across status/tool ticks.
    private(set) var anchorMessageID: String?
    /// Structural layout key observed by `ChatTimelineActiveChunkHost` (excludes
    /// high-frequency `presentation.title` / `tool?.toolCallId` / `liveReasoningSummary`).
    private(set) var structuralKey: ChatTimelineActivityStructuralKey?
    /// Observed only by the narrow 1-line `ChatTimelineLiveActivityRowLeaf`.
    private(set) var activity: ChatTimelineActivity?

    func update(_ next: ChatTimelineActivity?) {
        if anchorMessageID != next?.anchorMessageID {
            anchorMessageID = next?.anchorMessageID
        }
        let nextKey = next?.structuralKey
        if structuralKey != nextKey {
            structuralKey = nextKey
        }
        if activity != next {
            activity = next
        }
    }
}

struct ChatTimelineActivityObserver: View {
    let activityBox: ChatTimelineActivityBox
    let resolveActivity: () -> ChatTimelineActivity?

    var body: some View {
        let next = resolveActivity()
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: next, initial: true) { _, updated in
                activityBox.update(updated)
            }
    }
}

/// Layout-structural identity of a timeline activity slot. Excludes high-frequency
/// single-line text/tool mutations (`presentation.title`, `presentation.detail`,
/// `liveReasoningSummary`, `tool?.toolCallId`) so updating the status label never
/// busts `ChatTimelineChunkView` equality or `ChatTimelineChunkLayout` height caches.
struct ChatTimelineActivityStructuralKey: Equatable, Hashable {
    let anchorMessageID: String
    let isGeneratingKind: Bool
    let currentRoundAssistantMessageID: String?
    let needsStatusAfterVoice: Bool

    @MainActor
    func shouldDisplayBelow(_ entry: NativeTimelineEntry) -> Bool {
        if entry.role == .user { return true }
        // The final audio snapshot can arrive before the tool/turn status clears.
        if entry.hasSettledVoiceReply {
            return needsStatusAfterVoice || entry.assistantTurn?.progress?.hasPendingToolCall == true
        }
        // In segmented mode even a visible bubble has a hidden, unfinished tail.
        // The activity owner removes this single slot when the turn settles.
        if IOSChatRenderPreferences.shared.isSegmentedReplyDelivery || !entry.hasVisibleBodyText { return true }
        guard isGeneratingKind else { return true }
        return currentRoundAssistantMessageID.map { $0 != entry.messageId } ?? false
    }
}

/// Fine-grained observable carrier owned per chunk host so only the 1-line
/// `ChatTimelineLiveActivityRowLeaf` re-renders when tool titles or thinking summaries tick.
@MainActor
@Observable
final class ChatTimelineChunkActivityCarrier: Equatable {
    nonisolated static func == (
        lhs: ChatTimelineChunkActivityCarrier,
        rhs: ChatTimelineChunkActivityCarrier
    ) -> Bool {
        lhs === rhs
    }

    var activity: ChatTimelineActivity?

    init(activity: ChatTimelineActivity? = nil) {
        self.activity = activity
    }

    func update(_ next: ChatTimelineActivity?) {
        if activity != next {
            activity = next
        }
    }
}

/// Narrow observer leaf for the single-line activity card inside a chunk.
/// Observes `activitySource?.activity` (or `carrier?.activity`) directly so high-frequency
/// title/tool ticks never re-evaluate `ChatTimelineActiveChunkHost` or `ChatTimelineChunkView`.
/// Only marks the anchor row dirty when the activity card's measured height actually changes (>0.5pt).
struct ChatTimelineLiveActivityRowLeaf: View {
    let activitySource: ChatTimelineActivityBox?
    let carrier: ChatTimelineChunkActivityCarrier?
    let fallbackActivity: ChatTimelineActivity?
    let anchorMessageID: String?
    let showAgentName: Bool
    let onAction: (ChatListAction) -> Void
    @State private var lastMeasuredHeight: CGFloat = 0

    var body: some View {
        let resolved: ChatTimelineActivity? = {
            if let live = carrier?.activity {
                return live
            }
            if let boxActivity = activitySource?.activity {
                if let anchorMessageID, boxActivity.anchorMessageID == anchorMessageID {
                    return boxActivity
                }
                if anchorMessageID == nil {
                    return boxActivity
                }
            }
            return fallbackActivity
        }()
        if let activity = resolved {
            ChatTimelineActivityRowView(
                activity: activity,
                showAgentName: showAgentName,
                onAction: onAction
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height.isFinite, height > 0 else { return }
                let previous = lastMeasuredHeight
                lastMeasuredHeight = height
                if previous > 0, abs(height - previous) > 0.5 {
                    ChatTimelineRowLayoutInvalidation.markRowDirty(activity.anchorMessageID)
                }
            }
        }
    }
}

struct ChatTimelineActivity: Equatable {
    let anchorMessageID: String
    let hasAssistant: Bool
    let presentation: ChatActivityIslandState
    let tool: UIMessagePart.Tool?
    let taskSlot: ChatAsyncTaskSlot?
    let plannedStages: [String]
    let stagePlanStartedUptime: TimeInterval?
    let liveReasoningSummary: String?
    let tracksTaskLiveness: Bool
    let showsThought: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.anchorMessageID == rhs.anchorMessageID && lhs.hasAssistant == rhs.hasAssistant &&
            lhs.presentation == rhs.presentation && lhs.tool === rhs.tool && lhs.taskSlot === rhs.taskSlot &&
            lhs.plannedStages == rhs.plannedStages && lhs.stagePlanStartedUptime == rhs.stagePlanStartedUptime &&
            lhs.liveReasoningSummary == rhs.liveReasoningSummary &&
            lhs.tracksTaskLiveness == rhs.tracksTaskLiveness && lhs.showsThought == rhs.showsThought
    }

    static func thoughtTitle(stages: [String], start: TimeInterval?, summary: String?, at uptime: TimeInterval) -> String {
        if !stages.isEmpty, let start {
            let index = Int(max(0, uptime - start) / IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS)
            guard index > 0 else { return "正在思考" }
            let stage = stages[min(index - 1, stages.count - 1)]
            let direction = stage.hasPrefix("正在") ? String(stage.dropFirst(2)) : stage
            return "正在思考 · \(direction)"
        }
        if let summary, !summary.isEmpty { return "正在思考 · \(summary)" }
        return "正在思考"
    }

    @MainActor
    func resolvedPresentation(at uptime: TimeInterval) -> ChatActivityIslandState {
        if tracksTaskLiveness, let taskSlot, uptime - taskSlot.lastActivityUptime >= 30 {
            return .activity(kind: .waiting, title: "等待响应", systemImage: "clock", tint: .amber)
        }
        if showsThought, let summary = liveReasoningSummary, !summary.isEmpty {
            return .activity(kind: presentation.kind,
                             title: Self.thoughtTitle(stages: plannedStages, start: stagePlanStartedUptime,
                                                      summary: summary, at: uptime),
                             detail: presentation.detail, systemImage: presentation.systemImage,
                             tint: presentation.tint, toolID: presentation.toolID)
        }
        if let phrase = taskSlot?.personaStatus.phrase, showsThought || presentation.kind == .generating {
            return .activity(kind: .thinking, title: phrase, systemImage: presentation.systemImage, tint: presentation.tint)
        }
        if tracksTaskLiveness, hasAssistant, let taskSlot, IOSChatRenderPreferences.shared.isSegmentedReplyDelivery,
           presentation.kind == .generating || (showsThought && plannedStages.isEmpty && taskSlot.emittedImmediateAckText != nil) {
            let elapsed = uptime - taskSlot.lastUserVisibleProgressUptime
            return .activity(kind: presentation.kind, title: InlineReplyStatus.writing(elapsed: elapsed, thinking: showsThought),
                             systemImage: presentation.systemImage, tint: presentation.tint)
        }
        guard showsThought else { return presentation }
        return .activity(kind: presentation.kind,
                         title: Self.thoughtTitle(stages: plannedStages, start: stagePlanStartedUptime,
                                                  summary: liveReasoningSummary, at: uptime),
                         detail: presentation.detail, systemImage: presentation.systemImage,
                         tint: presentation.tint, toolID: presentation.toolID)
    }

    @MainActor
    var structuralKey: ChatTimelineActivityStructuralKey {
        structuralKey(at: ProcessInfo.processInfo.systemUptime)
    }

    @MainActor
    private func structuralKey(at uptime: TimeInterval) -> ChatTimelineActivityStructuralKey {
        let state = resolvedPresentation(at: uptime)
        let activeTool = taskSlot?.activeToolName ?? tool?.toolName
        return ChatTimelineActivityStructuralKey(
            anchorMessageID: anchorMessageID,
            isGeneratingKind: state.kind == .generating,
            currentRoundAssistantMessageID: taskSlot?.currentRoundAssistantMessageId,
            needsStatusAfterVoice: state.tint == .red || state.kind == .awaitingUser || state.kind == .image ||
                (state.kind == .tool && activeTool != nil && activeTool != VoiceMessageTool.name)
        )
    }

    @MainActor
    func shouldDisplayBelow(_ entry: NativeTimelineEntry, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        structuralKey(at: uptime).shouldDisplayBelow(entry)
    }
}

/// The clock belongs to the one visible status row, not the timeline or chat screen.
struct ChatTimelineActivityRowView: View {
    let activity: ChatTimelineActivity
    let showAgentName: Bool
    let onAction: (ChatListAction) -> Void
    @State private var now = ProcessInfo.processInfo.systemUptime

    var body: some View {
        let _ = ChatRenderProbe.record("progress")
        let state = activity.resolvedPresentation(at: now)
        let rollup: ChatTaskRollupState = state.kind == .awaitingUser ? .approvalPending(count: 1)
            : (state.tint == .red ? .needsAttention(failedCount: 1, totalCount: 1, failedToolTitle: state.title, reason: nil)
               : .working(currentStepTitle: state.title))
        let displayName = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let segment = ChatTaskRunSegment(
            id: "global-status-\(activity.anchorMessageID)", messageID: activity.anchorMessageID,
            taskId: activity.anchorMessageID, agentDisplayName: displayName.isEmpty ? AgentSoulStore.defaultDisplayName : displayName, subAgentIdentity: nil,
            headline: state.title, subtitle: nil, rollupState: rollup,
            tools: activity.tool.map { [$0] } ?? [], steps: [], reasonings: [], mediaBearingTools: [],
            hidesCompletedStandaloneReasoning: false, deferToolDetails: true
        )
        let card = ChatTaskInlineCardView(segment: segment, onTapToolDetail: { onAction(.openToolDetail(tool: $0)) },
                                          onOpenSubagentConversation: { onAction(.openSubagentConversation(id: $0)) })
        Group {
            if showAgentName { ChatAssistantStack { ChatAgentName(); card } } else { card }
        }
        .task(id: activity.tracksTaskLiveness) {
            guard activity.tracksTaskLiveness else { return }
            now = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(IOS_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS))
                guard !Task.isCancelled else { return }
                now = ProcessInfo.processInfo.systemUptime
            }
        }
    }
}
