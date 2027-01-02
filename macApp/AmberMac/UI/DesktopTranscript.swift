import AppKit
import SwiftUI
import os

struct DesktopTranscriptFocus: Equatable {
    let id = UUID()
    let conversationID: UUID
    let messageID: UUID
}

enum DesktopFinalBubbles {
    static func visible(_ text: String, streaming: Bool) -> [String] {
        guard text.contains("<") else { return streaming ? [] : splitExplicitAssistantBubbles(text: text) }
        // Keep the final segment nonempty even after a trailing separator.
        // Parse identically at completion so a dangling heading never folds
        // back into a bubble that was already displayed.
        var bubbles = splitExplicitAssistantBubbles(text: text + "\n…")
        guard let tail = bubbles.popLast() else { return [] }
        if !streaming {
            let final = tail.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
            if !final.isEmpty { bubbles.append(final) }
        }
        return bubbles
    }
}

@MainActor
final class DesktopTranscriptScrollBox {
    var followsBottom = true
    var userScrolling = false
    var visibleRect = CGRect.zero
    var geometry: DesktopScrollFollower.Geometry?
    var lastScroll: ContinuousClock.Instant?
    var loadingOlderInFlight = false
    let follower = DesktopScrollFollower()
    private var pendingJump: UUID?

    func jumpAfterSend(enabled: Bool, scroll: @escaping @MainActor () -> Void) {
        // The new rows may already have changed geometry. Preserve the pre-send follow
        // intent and any correction the follower has scheduled for that growth.
        guard !enabled || !followsBottom else { return }
        jumpAfterLayout(enabled: enabled, scroll: scroll)
    }

    func jumpAfterLayout(enabled: Bool, scroll: @escaping @MainActor () -> Void) {
        pause()
        let token = UUID()
        pendingJump = token
        // Let SwiftUI measure the rows and composer before resolving the bottom anchor.
        DispatchQueue.main.async { [weak self] in
            guard let self, pendingJump == token else { return }
            pendingJump = nil
            scroll()
            followsBottom = enabled
        }
    }

    func stopScrolling() {
        pendingJump = nil
        follower.stop()
    }

    func pause() {
        followsBottom = false
        stopScrolling()
    }

    func phaseChanged(_ phase: ScrollPhase, enabled: Bool) {
        switch phase {
        case .tracking, .interacting, .decelerating:
            userScrolling = true
            pause()
        case .idle:
            guard userScrolling else { return }
            userScrolling = false
            // A small upward drag is still an explicit request to read history.
            if let geometry, geometry.atBottom, !loadingOlderInFlight {
                followsBottom = enabled
            }
        default: break
        }
    }

    func showsReturnButton(previous: Bool) -> Bool {
        guard !followsBottom, let geometry else { return false }
        return geometry.bottom - geometry.offset > (previous ? 32 : 80)
    }
}

/// Keep position writes and per-frame geometry outside the transcript body.
struct DesktopTranscriptScrollPositionModifier: ViewModifier {
    let box: DesktopTranscriptScrollBox
    let enabled: Bool
    var scopeID: UUID? = nil
    var onUserScroll: (Bool) -> Void = { _ in }
    var onApproachTop: () -> Void = {}
    @Environment(\.desktopWindowVisible) private var windowVisible
    @Environment(\.desktopWindowRefreshRate) private var refreshRate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition()
    @State private var showsReturn = false
    // Local and cloud lists can recreate a bubble when scrolling or retiring its entrance ticket.
    @State private var expandedVoiceClips: Set<URL> = []

    private func update() {
        let show = box.showsReturnButton(previous: showsReturn)
        if showsReturn != show { showsReturn = show }
        guard let geometry = box.geometry else { return }
        box.follower.update(target: geometry.bottom, actual: geometry.offset,
            following: enabled && windowVisible && box.followsBottom && !box.userScrolling,
            reduceMotion: reduceMotion, refreshRate: refreshRate) { [position = $position] y in
                withTransaction(Transaction(animation: nil)) { position.wrappedValue.scrollTo(y: y) }
            }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.desktopVoiceCaptions, $expandedVoiceClips)
            .onChange(of: scopeID) { expandedVoiceClips.removeAll() }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .onScrollGeometryChange(for: DesktopScrollFollower.Geometry.self) { geometry in
                .measure(geometry)
            } action: { previous, value in
                if previous.offset != value.offset { box.lastScroll = .now }
                box.geometry = value
                update()
                if value.offset < 120, value.bottom > 80, box.userScrolling, !box.loadingOlderInFlight {
                    onApproachTop()
                }
            }
            .onScrollPhaseChange { _, phase in
                let wasScrolling = box.userScrolling
                box.phaseChanged(phase, enabled: enabled)
                guard wasScrolling != box.userScrolling else { return }
                onUserScroll(box.userScrolling)
                update()
            }
            .onChange(of: enabled) { _, enabled in
                box.followsBottom = enabled && !box.userScrolling && (box.geometry?.atBottom ?? true)
                update()
            }
            .onChange(of: windowVisible) { update() }
            .onChange(of: reduceMotion) { update() }
            .onDisappear {
                box.stopScrolling()
                box.userScrolling = false
                onUserScroll(false)
            }
            .overlay(alignment: .bottomTrailing) {
                if showsReturn {
                    Button {
                        box.follower.stop()
                        box.followsBottom = enabled
                        showsReturn = false
                        if enabled { update() }
                        else if let geometry = box.geometry { position.scrollTo(y: geometry.bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .frame(width: 32, height: 32)
                            .background(DesktopTheme.card.opacity(0.94), in: Circle())
                            .overlay(Circle().strokeBorder(DesktopTheme.hairlineStrong))
                            .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                    }
                    .buttonStyle(DesktopPressButtonStyle())
                    .help("回到最新消息")
                    .accessibilityLabel("回到最新消息")
                    .padding(.trailing, 20)
                    .padding(.bottom, 14)
                    .transition(.opacity)
                }
            }
    }
}

private struct DesktopTranscriptRows: RandomAccessCollection {
    typealias Element = (offset: Int, element: DesktopMessage, timestampLabel: String?, turnChanged: Bool)
    var prefix: [Element] = []
    var tail: Element?
    var followups: [Element] = []

    var startIndex: Int { 0 }
    private var historyCount: Int { prefix.count + (tail == nil ? 0 : 1) }
    var endIndex: Int { historyCount + followups.count }
    subscript(index: Int) -> Element {
        if index >= historyCount { return followups[index - historyCount] }
        return index == prefix.count ? tail! : prefix[index]
    }
}

@MainActor
private final class DesktopVisibleRowsCache {
    private var owner: UUID?
    private var revision: UInt64?
    private var hidesToolCalls: Bool?
    private var activeOwnedGroups: [[UUID]]?
    private var activeVoiceCallID: String?
    private var cached = DesktopTranscriptRows()
    private var voiceEntries: [String: [DesktopVoiceCallTranscriptEntry]] = [:]

    func rows(
        owner: UUID,
        messages: [DesktopMessage],
        revision: UInt64,
        tailChange: DesktopWorkspace.TranscriptTailChange?,
        hidesToolCalls: Bool,
        activeOwnedGroups: [[UUID]],
        activeVoiceCallID: String?
    ) -> DesktopTranscriptRows {
        if self.owner == owner, self.hidesToolCalls == hidesToolCalls,
           self.activeOwnedGroups == activeOwnedGroups, self.activeVoiceCallID == activeVoiceCallID {
            if self.revision == revision { return cached }
            if let previous = self.revision, let change = tailChange, change.sinceRevision <= previous,
               let tail = messages.last, let lastRow = cached.tail,
               tail.id == change.messageID, lastRow.element.id == tail.id, lastRow.offset == messages.count - 1 {
                let row = hidesToolCalls ? DesktopTranscriptTurnGrouping.hidingTools(in: tail) : tail
                cached.tail = (lastRow.offset, row, lastRow.timestampLabel, lastRow.turnChanged)
                self.revision = revision
                return cached
            }
        }
        let projected = DesktopTranscriptTurnGrouping.projectRows(messages: messages, hidesToolCalls: hidesToolCalls,
            activeOwnedGroups: activeOwnedGroups, activeVoiceCallID: activeVoiceCallID)
        let now = Date()
        let calendar = Calendar.current
        var previousDate: Date?
        var previousRole: DesktopMessageRole?
        let decorated: [DesktopTranscriptRows.Element] = projected.map { item in
            let currentDate = item.element.effectiveCreatedAt
            let label = DesktopTranscriptTimestampFormatter.shouldShowSeparator(
                previous: previousDate, current: currentDate, calendar: calendar
            ) ? currentDate.map { DesktopTranscriptTimestampFormatter.label(for: $0, now: now, calendar: calendar) } : nil
            let turnChanged = previousRole != nil && previousRole != item.element.role
            if let currentDate { previousDate = currentDate }
            previousRole = item.element.role
            return (item.offset, item.element, label, turnChanged)
        }
        self.owner = owner
        self.revision = revision
        self.hidesToolCalls = hidesToolCalls
        self.activeOwnedGroups = activeOwnedGroups
        self.activeVoiceCallID = activeVoiceCallID
        cached = DesktopTranscriptRows(prefix: Array(decorated.dropLast()), tail: decorated.last)
        voiceEntries.removeAll(keepingCapacity: true)
        return cached
    }

    func entries(for callID: String, in messages: [DesktopMessage]) -> [DesktopVoiceCallTranscriptEntry] {
        if let entries = voiceEntries[callID] { return entries }
        let entries = DesktopVoiceCallCardModel.transcriptEntries(forCallID: callID, in: messages)
        voiceEntries[callID] = entries
        return entries
    }
}

struct DesktopTranscript: View {
    let conversation: DesktopConversation
    @Bindable var workspace: DesktopWorkspace
    let focusRequest: DesktopTranscriptFocus?
    var findRequest = 0
    var showsTopFade = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editingMessage: MessageEditDraft?
    @State private var findPresented = false
    @State private var findQuery = ""
    @State private var find = DesktopConversationFind()
    @State private var earlierFindMatches: [UUID] = []
    @FocusState private var findFocused: Bool
    @State private var confirmation: MessageConfirmation?
    @State private var quoteHighlightedMessageID: UUID?
    @State private var quoteHighlightTask: Task<Void, Never>?
    @State private var selectedVoiceCallSheet: VoiceCallDetailSheetItem?

    private var topFade: some View {
        DesktopTheme.paper.opacity(reduceTransparency ? 1 : 0.82)
            .background {
                if !reduceTransparency { Rectangle().fill(.regularMaterial) }
            }
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.72), location: 0.35),
                    .init(color: .black.opacity(0.20), location: 0.72),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .frame(height: 38)
            .overlay(alignment: .top) {
                // Scroll views extend into the title bar. Keep that part opaque and fade only below it.
                Color.clear
                    .frame(height: 1)
                    .background(DesktopTheme.paper, ignoresSafeAreaEdges: .top)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private struct VoiceCallDetailSheetItem: Identifiable {
        let id: String
        let summary: DesktopVoiceCallSummary
        let assistantDisplayName: String
    }

    private var mutationsDisabled: Bool {
        workspace.isLoading || workspace.isConversationGenerating(conversation.id)
            || workspace.isConversationMutatingBranch(conversation.id)
    }

    private struct MessageEditDraft: Identifiable {
        let id: UUID
        let ownerID: UUID
        let text: String
        let followingCount: Int
    }

    private enum MessageConfirmation: Identifiable {
        case regenerate(UUID, ownerID: UUID, followingCount: Int)
        case delete(UUID, ownerID: UUID, variants: Int)

        var id: UUID {
            switch self { case .regenerate(let id, _, _), .delete(let id, _, _): id }
        }
    }
    /// Non-observable scroll bookkeeping so per-pixel scroll events and 120Hz follower ticks never re-evaluate body.
    @State private var scrollBox = DesktopTranscriptScrollBox()
    /// GenUI still invalidates measured heights. The live transcript uses LazyVStack.
    @State private var rowHeights = DesktopRowHeights()
    @State private var reasoningExpansion = DesktopReasoningExpansion()
    @State private var liveRows: DesktopLiveRows?
    @State private var layoutWidth = 0
    @State private var visibleRowsCache = DesktopVisibleRowsCache()

    var body: some View {
        let rows = visibleRows
        let topicEnds = workspace.insights.topicEnds(conversation.id)
        let isMutationsDisabled = mutationsDisabled
        let specialistBot = workspace.specialistBots.find(conversationID: conversation.id)
        let resolvedAssistantName = specialistBot?.name
            ?? (workspace.agentSoul.isDefault ? workspace.settings.assistantDisplayName : workspace.agentSoul.displayName)
        let isWindowed = false
        let isGeneratingOrMutating = workspace.isConversationGenerating(conversation.id) || workspace.isConversationMutatingBranch(conversation.id)
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
            if findPresented {
                findBar
                    .task(id: findQuery) { await searchEarlierMessages() }
                    .id(conversation.id)
                    .onChange(of: earlierFindMatches) { updateFind() }
                    .onChange(of: conversation.messages) { updateFind() }
                    .onChange(of: workspace.voiceCall.activeCallID) { updateFind() }
            }
            ScrollView {
                DesktopTranscriptStack(eager: isWindowed) {
                    if workspace.hasOlderMessages(for: conversation.id) {
                        olderMessagesHeader(anchorID: rows.first?.element.rowIdentity, proxy: proxy)
                    }
                    ForEach(rows, id: \.element.rowIdentity) { row in
                        let index = row.offset
                        let message = row.element
                        let arrival = workspace.bubbleArrivals[.local(conversation.id, message.rowIdentity)]
                        let highlighted = (findPresented && find.currentMessageID == message.id)
                            || quoteHighlightedMessageID == message.id
                        VStack(alignment: .leading, spacing: 12) {
                        if let label = row.timestampLabel {
                            Text(label)
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary.opacity(0.82))
                                .padding(.top, index == 0 ? 0 : 8)
                                .padding(.bottom, 2)
                                .frame(maxWidth: .infinity)
                                .accessibilityLabel("时间 \(label)")
                        }
                        if let crossDeviceCard = message.crossDeviceCard, crossDeviceCard.kind != .orchestration {
                            DesktopCrossDeviceCardView(
                                card: crossDeviceCard,
                                assistantDisplayName: resolvedAssistantName,
                                highlighted: highlighted,
                                videoPayload: message.crossDeviceScreenVideoPayload,
                                canRefreshScreen: crossDeviceCard.canRefreshScreen(activeCardID: workspace.cloudSelf?.activeRemoteScreenCardID)
                                    && workspace.cloudSelf?.cloudFeatureAvailability.screenPeekSupported == true
                            )
                            .equatable()
                            .modifier(DesktopBubbleEntrance(arrival))
                        } else if let orchestrationCard = message.orchestrationCard {
                            DesktopOrchestrationCardView(
                                card: orchestrationCard,
                                assistantDisplayName: resolvedAssistantName,
                                highlighted: highlighted
                            )
                            .equatable()
                            .modifier(DesktopBubbleEntrance(arrival))
                        } else if let voiceCallSummary = message.voiceCallSummary {
                            DesktopVoiceCallSummaryCard(
                                summary: voiceCallSummary,
                                transcriptEntries: visibleRowsCache.entries(for: voiceCallSummary.callID, in: conversation.messages),
                                userDisplayName: workspace.settings.userDisplayName,
                                assistantDisplayName: resolvedAssistantName,
                                highlighted: highlighted,
                                onSelect: {
                                    selectedVoiceCallSheet = VoiceCallDetailSheetItem(
                                        id: voiceCallSummary.callID,
                                        summary: voiceCallSummary,
                                        assistantDisplayName: resolvedAssistantName
                                    )
                                },
                                retry: { workspace.retryVoiceMinutes(voiceCallSummary.callID, in: conversation.id) }
                            )
                            .equatable()
                        } else {
                        let matchedTask = workspace.activeTask(forMessageID: message.id)
                        let taskToken = matchedTask?.token
                        let isSupplementSelected = taskToken != nil && workspace.selectedSupplementRunID == taskToken
                        let taskStopping = taskToken.map(workspace.isTaskStopping) ?? false
                        let headerStatus = resolvedHeaderStatusPhrase(for: message, matchedTask: matchedTask)
                        let activeTools = resolvedActiveTools(for: message, matchedTask: matchedTask)
                        let hasToolActivity = resolvedHasToolActivity(for: message, matchedTask: matchedTask, activeTools: activeTools)
                        let turnPrompt = resolvedTurnUserPrompt(for: message, at: index)
                        DesktopMessageRow(message: message, conversationID: conversation.id, settings: workspace.settings,
                            speech: workspace.speech, shelf: workspace.artifactShelf, reasoningExpansion: reasoningExpansion,
                            scrollBox: scrollBox,
                            layoutWidth: CGFloat(max(240, layoutWidth)),
                            mutationsDisabled: isMutationsDisabled, highlighted: highlighted, arrival: arrival,
                            activeTaskToken: taskToken,
                            personaPhrase: headerStatus,
                            activeTools: activeTools,
                            hasAnyToolActivity: hasToolActivity,
                            turnUserPrompt: turnPrompt,
                            isSupplementTarget: isSupplementSelected,
                            isTaskStopping: taskStopping,
                            assistantDisplayName: resolvedAssistantName,
                            specialistEmoji: specialistBot?.avatarEmoji, specialistAvatar: specialistBot?.avatarAsset,
                            collaborations: workspace.collaborations,
                            animatedReactionSequences: workspace.animatedReactionSequences[
                                message.resolvedOrigin(in: conversation.id).canonicalKey
                            ] ?? [:],
                            onToggleSupplement: { if let taskToken { workspace.toggleSupplementTarget(taskToken) } },
                            onStopTask: { if let taskToken { workspace.stopTask(taskToken) } else { workspace.stop(message.id) } },
                            onReply: { workspace.startReply(to: message, in: conversation.id) },
                            onToggleReaction: { emoji in workspace.toggleUserReaction(emoji: emoji, on: message.id, in: conversation.id) },
                            onTapQuote: { replyTo in
                                if let target = conversation.messages.first(where: {
                                    $0.resolvedOrigin(in: conversation.id) == replyTo.originRef
                                }) {
                                    scrollBox.pause()
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                        proxy.scrollTo(target.rowIdentity, anchor: .center)
                                    }
                                    quoteHighlightTask?.cancel()
                                    quoteHighlightedMessageID = target.id
                                    quoteHighlightTask = Task { @MainActor in
                                        try? await Task.sleep(for: .seconds(1.6))
                                        if !Task.isCancelled && quoteHighlightedMessageID == target.id {
                                            quoteHighlightedMessageID = nil
                                        }
                                    }
                                    return true
                                }
                                if let targetUUID = UUID(uuidString: replyTo.eventId),
                                   workspace.hasOlderMessages(for: conversation.id) {
                                    let ownerID = conversation.id
                                    let lastSend = workspace.lastLocalSendID
                                    scrollBox.pause()
                                    Task { @MainActor in
                                        if await workspace.ensureMessageLoaded(targetUUID, in: ownerID),
                                           workspace.selectedID == ownerID, lastSend == workspace.lastLocalSendID {
                                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                                proxy.scrollTo(rowID(for: targetUUID), anchor: .center)
                                            }
                                            quoteHighlightTask?.cancel()
                                            quoteHighlightedMessageID = targetUUID
                                            quoteHighlightTask = Task { @MainActor in
                                                try? await Task.sleep(for: .seconds(1.6))
                                                if !Task.isCancelled && quoteHighlightedMessageID == targetUUID {
                                                    quoteHighlightedMessageID = nil
                                                }
                                            }
                                        }
                                    }
                                    return true
                                }
                                return false
                            },
                            onExport: { DesktopFileActions.exportMessage(workspace, messageID: message.id) },
                            onEdit: {
                                guard let following = currentFollowingCount(message.id) else { return }
                                editingMessage = MessageEditDraft(id: message.id, ownerID: conversation.id,
                                    text: message.textForEditing, followingCount: following)
                            },
                            onRegenerate: {
                                guard let following = currentFollowingCount(message.id) else { return }
                                requestRegeneration(message, followingCount: following)
                            },
                            onDelete: { confirmation = .delete(message.id, ownerID: conversation.id, variants: message.variantCount) },
                            onSelectVariant: { workspace.selectVariant(message.id, index: $0) })
                            // Each snapshot rebuilds these closures; without this every history row re-renders per chunk.
                            .equatable()
                            .modifier(DesktopStreamingEdge(active: message.state == .streaming))
                            .environment(\.genUIStreamingBlocks, previewBlocks(message, tools: activeTools, task: matchedTask))
                            .environment(\.genUIInvalidateRow, GenUIRowInvalidation(heights: rowHeights, id: message.rowIdentity))
                            .environment(\.genUITurnImages, turnImages(at: index, message: message))
                        }
                        if topicEnds.contains(message.id) || !topicEnds.isDisjoint(with: message.variantIDs) {
                            HStack(spacing: 12) {
                                Rectangle().frame(height: 0.5)
                                Text("新话题").font(.caption).fixedSize()
                                Rectangle().frame(height: 0.5)
                            }
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .padding(.vertical, 10)
                        }
                        }
                        .padding(.top, row.timestampLabel == nil && row.turnChanged ? 6 : 0)
                    }
                    if !isMutationsDisabled, let last = conversation.messages.last, last.role == .assistant,
                       last.state == .cancelled || last.state == .failed {
                        Button("重新生成", systemImage: "arrow.clockwise") { workspace.retry() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("retry-generation")
                    }
                    Color.clear.frame(height: 1).padding(.bottom, 32).id("conversation-bottom")
                }
                .coordinateSpace(.named(Self.contentSpace))
                .frame(maxWidth: DesktopTheme.contentWidth)
                .padding(.horizontal, 24)
                .padding(.top, showsTopFade ? 48 : 32)
                .frame(maxWidth: .infinity)
                // Streaming text growth is not an animatable event for the list; only explicit withAnimation moves rows.
                .transaction(value: conversation.messages.last?.text.utf8.count) { $0.animation = nil }
                .transaction(value: conversation.messages.last?.reasoning.utf8.count) { $0.animation = nil }
                .transaction(value: conversation.messages.last?.tools.count) { $0.animation = nil }
                .environment(\.desktopIntelligentUIHost, workspace.intelligentUIHost)
                .environment(\.desktopIntelligentUIConversationID, conversation.id.uuidString)
                .environment(\.desktopIntelligentUIBusy, isGeneratingOrMutating)
                .environment(\.desktopIntelligentUIEnabled, workspace.settings.intelligentUIEnabled)
                .environment(\.genUINativeHost, workspace.genUINativeHost)
                .environment(\.genUINativeConversationID, conversation.id.uuidString)
                .environment(\.genUINativeBranchNodeID, conversation.genUINativeBranchID)
                .environment(\.genUINativeBusy, isGeneratingOrMutating)
                .environment(\.genUINativeActionsEnabled, workspace.settings.intelligentUIEnabled)
                .environment(\.genUILiveWidgetsEnabled, workspace.settings.genUILiveWidgetsEnabled)
                .environment(\.desktopGenerativeWidgetActionHandler, workspace.generativeWidgetActionHandler)
            }
            .modifier(DesktopTranscriptScrollPositionModifier(
                box: scrollBox, enabled: workspace.settings.automaticallyFollowGeneration, scopeID: conversation.id,
                onUserScroll: { workspace.transcriptIsUserScrolling = $0 },
                onApproachTop: { triggerLoadOlder(anchorID: rows.first?.element.rowIdentity, proxy: proxy) }
            ))
            .onChange(of: workspace.lastLocalSendID) { _, id in
                guard id != nil else { return }
                scrollBox.jumpAfterSend(enabled: workspace.settings.automaticallyFollowGeneration) {
                    // Target the last row, including its inset. LazyVStack's estimated edge
                    // can move as the newly revealed rows are measured.
                    withTransaction(Transaction(animation: nil)) {
                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                    }
                }
            }
            .onScrollGeometryChange(for: Int.self) { geometry in
                DesktopLiveRows.contentWidth(
                    forContainerWidth: geometry.containerSize.width,
                    maxWidth: DesktopTheme.contentWidth
                )
            } action: { _, width in
                if layoutWidth != width {
                    layoutWidth = width
                }
            }
            .onChange(of: conversation.id, initial: true) {
                if workspace.cloudSelf?.cloudChatSyncEnabled == true {
                    let primary = workspace.resolvedMainConversationID == conversation.id
                    let syncedTail = rows.last?.element.remoteResultID?.hasPrefix("chat.sync:") == true
                    Logger(subsystem: "app.amber.macos", category: "DesktopChatSync")
                        .debug("Transcript opened: primary=\(primary) syncedTail=\(syncedTail)")
                }
                rowHeights = DesktopRowHeights()
                liveRows = nil
                scrollBox.loadingOlderInFlight = false
                if let focusRequest, focusRequest.conversationID == conversation.id {
                    reveal(focusRequest.messageID, proxy: proxy)
                } else {
                    // After long replies reflow, LazyVStack's estimated bottom can be past every row.
                    scrollBox.jumpAfterLayout(enabled: workspace.settings.automaticallyFollowGeneration) {
                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: focusRequest) { _, request in
                guard let request, request.conversationID == conversation.id else { return }
                reveal(request.messageID, proxy: proxy)
            }
            .onChange(of: find.currentMessageID) { _, id in
                if findPresented, let id { reveal(id, proxy: proxy) }
            }
            .overlay(alignment: .top) {
                if showsTopFade && !findPresented {
                    topFade
                }
            }
            }
        }
        .onChange(of: findRequest) {
            findPresented = true
            findFocused = true
        }
        .accessibilityIdentifier("conversation-transcript")
        .sheet(item: $selectedVoiceCallSheet) { item in
            DesktopVoiceCallDetailSheet(
                summary: conversation.messages.last(where: { $0.voiceCallSummary?.callID == item.id })?.voiceCallSummary ?? item.summary,
                entries: visibleRowsCache.entries(for: item.summary.callID, in: conversation.messages),
                retry: { workspace.retryVoiceMinutes(item.id, in: conversation.id) },
                userDisplayName: workspace.settings.userDisplayName,
                assistantDisplayName: item.assistantDisplayName
            )
        }
        .sheet(item: $editingMessage) { draft in
            DesktopMessageEditor(initialText: draft.text, followingCount: draft.followingCount,
                canSubmit: !mutationsDisabled && workspace.selectedID == draft.ownerID) { text in
                    guard workspace.selectedID == draft.ownerID else { return "请回到原会话后重试。" }
                    return await withCheckedContinuation { continuation in
                        workspace.editAndResend(draft.id, text: text) { succeeded in
                            continuation.resume(returning: succeeded ? nil
                                : workspace.conversationError(for: draft.ownerID) ?? "消息修改未保存，请检查配置与磁盘后重试。")
                        }
                    }
                }
        }
        .confirmationDialog(confirmationTitle, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
                if let confirmation {
                    switch confirmation {
                    case .regenerate(let id, let ownerID, _):
                        Button("移除后续消息并重新生成", role: .destructive) { workspace.regenerate(id) }
                            .disabled(mutationsDisabled || workspace.selectedID != ownerID)
                    case .delete(let id, let ownerID, _):
                        Button("删除消息", role: .destructive) { workspace.deleteMessage(id) }
                            .disabled(mutationsDisabled || workspace.selectedID != ownerID)
                    }
                }
                Button("取消", role: .cancel) { confirmation = nil }
            } message: {
                Text(confirmationDetail)
            }
    }

    private var findBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(DesktopTheme.inkTertiary)
            TextField("在会话中查找", text: $findQuery)
                .textFieldStyle(.plain)
                .focused($findFocused)
                .onKeyPress(keys: [.return]) { press in
                    find.step(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                .onExitCommand(perform: closeFind)
                .accessibilityIdentifier("conversation-find")
            if !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(find.label).monospacedDigit().foregroundStyle(DesktopTheme.inkTertiary)
                    .accessibilityLabel(find.matches.isEmpty ? "没有匹配的消息" : "第 \(find.label) 条匹配消息")
            }
            Button { find.step(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(find.matches.isEmpty)
                .help("上一个 ⇧Return")
                .accessibilityLabel("上一个匹配")
            Button { find.step(1) } label: { Image(systemName: "chevron.down") }
                .disabled(find.matches.isEmpty)
                .help("下一个 Return")
                .accessibilityLabel("下一个匹配")
            Button(action: closeFind) { Image(systemName: "xmark.circle.fill") }
                .help("关闭查找 Esc")
                .accessibilityLabel("关闭查找")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 13))
        .foregroundStyle(DesktopTheme.inkSecondary)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(DesktopTheme.field, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(findFocused ? DesktopTheme.accent : DesktopTheme.hairlineStrong))
        .animation(.easeOut(duration: 0.15), value: findFocused)
        .frame(maxWidth: DesktopTheme.contentWidth)
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    private func rowLayout(_ message: DesktopMessage) -> DesktopRowHeights.Layout {
        let settings = workspace.settings
        return .init(message: message, width: layoutWidth, fontFamily: settings.messageFontFamily, fontSize: settings.messageFontSize,
            reasoningExpanded: reasoningExpansion[message.id], autoExpandThinking: settings.autoExpandThinking,
            reasoningExpandedByDefault: settings.reasoningExpandedByDefault, hidesToolCalls: settings.hidesToolCalls,
            expandedTools: message.tools.filter { reasoningExpansion[tool: message.id, $0.id] }.map(\.id),
            thinkingDisplayMode: settings.thinkingDisplayMode)
    }

    /// Rows keep their index in `conversation.messages`; multi-step assistant tool rounds coalesce into one row
    /// so progress updates in-place instead of emitting a separate row or card per tool round.
    private var visibleRows: DesktopTranscriptRows {
        var rows = visibleRowsCache.rows(
            owner: conversation.id,
            messages: conversation.messages,
            revision: workspace.transcriptRevision,
            tailChange: workspace.transcriptTailChange,
            hidesToolCalls: workspace.settings.hidesToolCalls,
            activeOwnedGroups: workspace.activeOwnedMessageGroups(in: conversation.id),
            activeVoiceCallID: workspace.voiceCall.isActive ? workspace.voiceCall.activeCallID : nil
        )
        rows.followups = workspace.pendingFollowupBubbles(in: conversation.id).enumerated().map { index, message in
            (conversation.messages.count + index, message, nil, index == 0)
        }
        return rows
    }

    /// Re-picks the live rows only once the viewport nears the edge of the current window, so scrolling within it
    /// never re-evaluates the transcript.
    private func updateLiveRows(_ visible: CGRect) {
        guard windowed else { if liveRows != nil { liveRows = nil }; return }
        if let liveRows, liveRows.covers(visible) { return }
        let next = DesktopLiveRows(visible: visible, rowIDs: visibleRows.map(\.element.rowIdentity), heights: rowHeights)
        if next != liveRows { liveRows = next }
    }

    private func repickLiveRows() {
        guard windowed, scrollBox.visibleRect.height > 0 else { return }
        let next = DesktopLiveRows(visible: scrollBox.visibleRect, rowIDs: visibleRows.map(\.element.rowIdentity), heights: rowHeights)
        if next != liveRows { liveRows = next }
    }

    /// Normal conversations use the eager stack (exact heights, stable bottom) plus windowing; long ones stay lazy.
    private var windowed: Bool { conversation.messages.count <= 120 }
    nonisolated private static let contentSpace = "desktop-transcript-content"

    private func searchEarlierMessages() async {
        let query = findQuery
        let owner = conversation.id
        earlierFindMatches = []
        updateFind()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              workspace.hasOlderMessages(for: owner) else { return }
        do {
            try await Task.sleep(for: .milliseconds(180))
            let matches = try await workspace.earlierFindMatches(query, in: owner)
            guard !Task.isCancelled, workspace.selectedID == owner, findQuery == query else { return }
            earlierFindMatches = matches
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            workspace.recordError("未能查找更早的消息，请重试。", owner: owner)
        }
    }

    private func updateFind() {
        if !earlierFindMatches.isEmpty {
            let loaded = Set(conversation.messages.map(\.id))
            earlierFindMatches.removeAll { loaded.contains($0) }
        }
        find.update(findQuery, messages: visibleRows.map(\.element), earlierMatches: earlierFindMatches)
    }

    private func closeFind() {
        findPresented = false
        findFocused = false
    }

    private func olderMessagesHeader(anchorID: UUID?, proxy: ScrollViewProxy) -> some View {
        let isLoadingOlder = workspace.isLoadingOlderMessages(for: conversation.id)
        return HStack(spacing: 6) {
            if isLoadingOlder {
                ProgressView()
                    .controlSize(.small)
                Text("正在加载更早消息…")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            } else {
                Button {
                    triggerLoadOlder(anchorID: anchorID, proxy: proxy)
                } label: {
                    Label("加载更早消息", systemImage: "arrow.up.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(DesktopTheme.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(DesktopTheme.hairline))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("load-older-messages")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    private func triggerLoadOlder(anchorID: UUID?, proxy: ScrollViewProxy) {
        guard !scrollBox.loadingOlderInFlight, workspace.hasOlderMessages(for: conversation.id) else { return }
        let ownerID = conversation.id
        scrollBox.loadingOlderInFlight = true
        scrollBox.pause()
        let lastSend = workspace.lastLocalSendID
        Task { @MainActor in
            let added = await workspace.loadOlderMessages(for: ownerID)
            if added > 0, workspace.selectedID == ownerID, lastSend == workspace.lastLocalSendID, let anchorID {
                proxy.scrollTo(anchorID, anchor: .top)
            }
            scrollBox.loadingOlderInFlight = false
        }
    }

    private func resolvedHeaderStatusPhrase(
        for message: DesktopMessage,
        matchedTask: DesktopWorkspace.ActiveGeneration?
    ) -> String? {
        guard message.state == .streaming else { return nil }
        let status = matchedTask?.personaStatus ?? workspace.dialoguePersonaStatus[conversation.id]
        if let phrase = DesktopHumanStatusPhrase.sanitizedPersonaPhrase(status?.phrase) {
            return phrase
        }
        return nil
    }

    private func previewBlocks(_ message: DesktopMessage, tools: [DesktopToolCall],
                               task: DesktopWorkspace.ActiveGeneration?) -> [DesktopMessageDisplayBlock]? {
        guard message.state == .streaming, task?.genUIPolicy.semanticGeneration == true,
              workspace.settings.intelligentUIEnabled, message.text.contains("genui")
                || tools.contains(where: { $0.name == GenUINativeSurface.renderNativeToolName }) else { return nil }
        return message.streamingGenUIBlocks(message.orderedDisplayBlocks(streaming: true), active: tools)
    }

    private func turnImages(at index: Int, message: DesktopMessage) -> [DesktopMessageImage] {
        guard message.role == .assistant, conversation.messages.indices.contains(index),
              message.text.contains("genui") || message.parts.contains(where: { $0.genUiSurfaceJSON != nil || $0.tool?.genUiSurfaceJSON != nil })
                || message.tools.contains(where: { $0.genUiSurfaceJSON != nil || $0.name == GenUINativeSurface.renderNativeToolName })
        else { return [] }
        let user = conversation.messages[...index].last { $0.role == .user }
        return (user?.images ?? []) + message.images + message.tools.flatMap(\.images)
    }

    private func resolvedActiveTools(
        for message: DesktopMessage,
        matchedTask: DesktopWorkspace.ActiveGeneration?
    ) -> [DesktopToolCall] {
        if !message.tools.isEmpty { return message.tools }
        guard message.state == .streaming else { return [] }
        if let ownedIDs = matchedTask?.ownedMessageIDs, !ownedIDs.isEmpty {
            let ownedSet = Set(ownedIDs)
            return conversation.messages
                .filter { ownedSet.contains($0.id) }
                .flatMap(\.tools)
        }
        return conversation.messages.first(where: { $0.id == message.id })?.tools ?? []
    }

    private func resolvedHasToolActivity(
        for message: DesktopMessage,
        matchedTask: DesktopWorkspace.ActiveGeneration?,
        activeTools: [DesktopToolCall]
    ) -> Bool {
        if !activeTools.isEmpty { return true }
        let status = matchedTask?.personaStatus ?? workspace.dialoguePersonaStatus[conversation.id]
        if status?.toolActive == true { return true }
        if let taskToken = matchedTask?.token, workspace.activeToolHeadlines[taskToken] != nil {
            return true
        }
        return false
    }

    private func resolvedTurnUserPrompt(for message: DesktopMessage, at index: Int) -> String? {
        guard message.role == .assistant else { return nil }
        return conversation.messages.prefix(index)
            .last(where: { $0.role == .user && !$0.isHiddenFromTimeline })?
            .text
    }

    private func rowID(for messageID: UUID) -> UUID {
        conversation.messages.first { $0.id == messageID }?.rowIdentity ?? messageID
    }

    private func reveal(_ messageID: UUID, proxy: ScrollViewProxy) {
        scrollBox.pause()
        if conversation.messages.contains(where: { $0.id == messageID }) {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo(rowID(for: messageID), anchor: .center) }
            return
        }
        guard workspace.hasOlderMessages(for: conversation.id) else { return }
        let ownerID = conversation.id
        let lastSend = workspace.lastLocalSendID
        Task { @MainActor in
            let found = await workspace.ensureMessageLoaded(messageID, in: ownerID)
            if found, workspace.selectedID == ownerID, lastSend == workspace.lastLocalSendID,
               let target = workspace.selectedConversation?.messages.first(where: { $0.id == messageID }) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo(target.rowIdentity, anchor: .center) }
            }
        }
    }

    private func currentFollowingCount(_ id: UUID) -> Int? {
        guard let current = workspace.selectedConversation, current.id == conversation.id,
              let index = current.messages.firstIndex(where: { $0.id == id }) else { return nil }
        return current.messages.count - index - 1
    }

    private func requestRegeneration(_ message: DesktopMessage, followingCount count: Int) {
        if count > 0 { confirmation = .regenerate(message.id, ownerID: conversation.id, followingCount: count) }
        else { workspace.regenerate(message.id) }
    }

    private var confirmationTitle: String {
        switch confirmation {
        case .regenerate: "重新生成这条回复？"
        case .delete: "删除这条消息？"
        case nil: ""
        }
    }

    private var confirmationDetail: String {
        switch confirmation {
        case .regenerate(_, _, let count):
            "这条回复之后的 \(count) 条消息将被移除。当前回复会保留为另一个版本。"
        case .delete(_, _, let variants):
            variants > 1 ? "这条消息的全部 \(variants) 个版本将被删除，其他消息会保留。" : "这条消息将被删除，其他消息会保留。"
        case nil: ""
        }
    }
}

/// Only the label ticks. A past reasoning block or completed tool is not live activity.
private struct DesktopReplyStatusLabel: View {
    let placement: DesktopHumanStatusPhrase.Placement
    let stopping: Bool
    let text: String
    let reasoning: String
    @State private var lastActivity = ProcessInfo.processInfo.systemUptime
    @State private var thinking = false
    @State private var writingTitle = InlineReplyStatus.writing(elapsed: 0)

    private var title: String {
        if case .header(let phrase) = placement { return phrase }
        return writingTitle
    }

    var body: some View {
        DesktopPacedInlineStatusText(active: !stopping, rawStatus: title, inactiveText: "正在停止…")
            .onChange(of: reasoning) { _, _ in
                lastActivity = ProcessInfo.processInfo.systemUptime
                if !thinking && !reasoning.isEmpty {
                    thinking = true
                    writingTitle = InlineReplyStatus.writing(elapsed: 0, thinking: true)
                }
            }
            .onChange(of: text) { _, _ in
                if thinking {
                    thinking = false
                    writingTitle = InlineReplyStatus.writing(elapsed: 0)
                }
                lastActivity = ProcessInfo.processInfo.systemUptime
            }
            .task(id: placement == .writing) {
                guard placement == .writing else { return }
                let start = ProcessInfo.processInfo.systemUptime
                lastActivity = start
                thinking = false
                writingTitle = InlineReplyStatus.writing(elapsed: 0)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(DESKTOP_INLINE_STATUS_MIN_UPDATE_INTERVAL_SECONDS))
                    guard !Task.isCancelled else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    let next = InlineReplyStatus.writing(elapsed: now - start, silence: now - lastActivity, thinking: thinking)
                    if next != writingTitle { writingTitle = next }
                }
            }
    }
}

// Moving the pointer across the transcript only invalidates the action slot, not the Markdown body.
@MainActor @Observable private final class DesktopRowHover {
    var active = false
    @ObservationIgnored private var pending: Task<Void, Never>?

    func update(_ inside: Bool, scrollBox: DesktopTranscriptScrollBox) {
        pending?.cancel()
        pending = nil
        // Don't construct a menu for every message passing under a stationary pointer.
        // Deliberate pointer movement over a stationary transcript stays immediate.
        let settle = Duration.milliseconds(75)
        guard inside, let last = scrollBox.lastScroll, last + settle > .now else {
            active = inside
            return
        }
        pending = Task { [weak self] in
            while let last = scrollBox.lastScroll, last + settle > .now {
                do { try await Task.sleep(until: last + settle, clock: .continuous) }
                catch { return }
            }
            self?.active = true
        }
    }
}

private struct DesktopRowActions<Content: View>: View {
    let hover: DesktopRowHover
    let keepVisible: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if keepVisible || hover.active { content() }
    }
}

/// Presentation-only grouping for a single user message (`role == .user`).
/// Keeps images from the same send together on top in original order and merges all text parts
/// below into one bubble by direct verbatim concatenation (no added or removed characters).
/// Never merges distinct sends and never mutates storage, `parts`, or model input order.
struct DesktopUserMessagePresentation: Equatable, Sendable {
    let images: [DesktopMessageImage]
    let videos: [DesktopVideoMedia]
    let audios: [DesktopAudioMedia]
    let text: String?

    var isEmpty: Bool {
        images.isEmpty && videos.isEmpty && audios.isEmpty && text == nil
    }

    static func from(_ message: DesktopMessage, streaming: Bool = false) -> DesktopUserMessagePresentation {
        var images: [DesktopMessageImage] = []
        var videos: [DesktopVideoMedia] = []
        var audios: [DesktopAudioMedia] = []
        var textSegments: [String] = []

        for part in message.orderedContentParts {
            switch part.kind {
            case .reasoning, .tool:
                break
            case .image:
                if let image = part.image {
                    images.append(image)
                }
            case .video:
                if let video = part.video {
                    videos.append(video)
                }
            case .audio:
                if let audio = part.audio {
                    audios.append(audio)
                }
            case .text:
                guard let raw = part.text, !raw.isEmpty else { continue }
                if raw.contains("![") || raw.contains("](") {
                    let parsed = DesktopMarkdownParser.splitParagraphMedia(raw, streaming: streaming)
                    let hasExtractedMedia = parsed.contains { item in
                        switch item {
                        case .images, .video, .audio: return true
                        default: return false
                        }
                    }
                    if hasExtractedMedia {
                        for item in parsed {
                            switch item {
                            case .paragraph(let segment):
                                if !segment.isEmpty { textSegments.append(segment) }
                            case .images(let imgs):
                                images.append(contentsOf: imgs)
                            case .video(let vid):
                                videos.append(vid)
                            case .audio(let aud):
                                audios.append(aud)
                            default:
                                textSegments.append(raw)
                            }
                        }
                    } else {
                        textSegments.append(raw)
                    }
                } else {
                    textSegments.append(raw)
                }
            }
        }

        let combined = textSegments.joined()
        let visibleText: String? = combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : combined
        return DesktopUserMessagePresentation(
            images: images,
            videos: videos,
            audios: audios,
            text: visibleText
        )
    }
}

/// Reserve the controls even while hidden, so hovering never reflows the last block.
struct DesktopUserBubbleRow<Actions: View, Bubble: View>: View {
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let bubble: () -> Bubble

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Color.clear.frame(width: 50, height: 24)
                .overlay(alignment: .trailing) { actions() }
            bubble()
        }
    }
}

/// Equatable over the values the row renders and its actions read; the closures are rebuilt from the same values,
/// so a row whose inputs are unchanged keeps its previous closures. Observable settings/shelf/speech track themselves.
private struct DesktopMessageRow: View, Equatable {
    let message: DesktopMessage
    let conversationID: UUID
    let settings: DesktopSettings
    let speech: DesktopSpeechPlayer
    let shelf: DesktopArtifactShelf
    let reasoningExpansion: DesktopReasoningExpansion
    let scrollBox: DesktopTranscriptScrollBox
    let layoutWidth: CGFloat
    let mutationsDisabled: Bool
    let highlighted: Bool
    let arrival: DesktopBubbleArrivals.Ticket?
    let activeTaskToken: UUID?
    let personaPhrase: String?
    let activeTools: [DesktopToolCall]
    let hasAnyToolActivity: Bool
    let turnUserPrompt: String?
    let isSupplementTarget: Bool
    let isTaskStopping: Bool
    let assistantDisplayName: String
    let specialistEmoji: String?
    let specialistAvatar: DesktopAvatarAsset?
    let collaborations: DesktopCollaborations?
    let animatedReactionSequences: [String: Int64]
    let onToggleSupplement: () -> Void
    let onStopTask: () -> Void
    let onReply: () -> Void
    let onToggleReaction: (String) -> Void
    let onTapQuote: (DesktopReplyTo) -> Bool
    let onExport: () -> Void
    let onEdit: () -> Void
    let onRegenerate: () -> Void
    let onDelete: () -> Void
    let onSelectVariant: (Int) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = DesktopRowHover()
    @State private var menuOpen = false
    @State private var copied = false
    @State private var speechError: String?
    @State private var shareAnchor = DesktopShareAnchor()
    @State private var quotePreviewExpanded = false

    init(message: DesktopMessage, conversationID: UUID, settings: DesktopSettings, speech: DesktopSpeechPlayer,
         shelf: DesktopArtifactShelf, reasoningExpansion: DesktopReasoningExpansion, scrollBox: DesktopTranscriptScrollBox,
         layoutWidth: CGFloat = 680,
         mutationsDisabled: Bool, highlighted: Bool, arrival: DesktopBubbleArrivals.Ticket?,
         activeTaskToken: UUID? = nil, personaPhrase: String? = nil,
         activeTools: [DesktopToolCall] = [], hasAnyToolActivity: Bool = false,
         turnUserPrompt: String? = nil,
         isSupplementTarget: Bool = false, isTaskStopping: Bool = false,
         assistantDisplayName: String? = nil, specialistEmoji: String? = nil, specialistAvatar: DesktopAvatarAsset? = nil,
         collaborations: DesktopCollaborations? = nil, animatedReactionSequences: [String: Int64] = [:],
         onToggleSupplement: @escaping () -> Void = {}, onStopTask: @escaping () -> Void = {},
         onReply: @escaping () -> Void = {},
         onToggleReaction: @escaping (String) -> Void = { _ in },
         onTapQuote: @escaping (DesktopReplyTo) -> Bool = { _ in false },
         onExport: @escaping () -> Void,
         onEdit: @escaping () -> Void, onRegenerate: @escaping () -> Void,
         onDelete: @escaping () -> Void, onSelectVariant: @escaping (Int) -> Void) {
        self.message = message; self.conversationID = conversationID; self.settings = settings; self.speech = speech
        self.shelf = shelf; self.reasoningExpansion = reasoningExpansion
        self.scrollBox = scrollBox
        self.layoutWidth = layoutWidth
        self.mutationsDisabled = mutationsDisabled; self.highlighted = highlighted
        self.arrival = arrival
        self.personaPhrase = personaPhrase
        self.activeTools = activeTools
        self.hasAnyToolActivity = hasAnyToolActivity
        self.turnUserPrompt = turnUserPrompt
        self.activeTaskToken = activeTaskToken
        self.isSupplementTarget = isSupplementTarget
        self.isTaskStopping = isTaskStopping
        self.assistantDisplayName = assistantDisplayName ?? settings.assistantDisplayName
        self.specialistEmoji = specialistEmoji
        self.specialistAvatar = specialistAvatar
        self.collaborations = collaborations
        self.animatedReactionSequences = animatedReactionSequences
        self.onToggleSupplement = onToggleSupplement
        self.onStopTask = onStopTask
        self.onReply = onReply
        self.onToggleReaction = onToggleReaction
        self.onTapQuote = onTapQuote
        self.onExport = onExport
        self.onEdit = onEdit; self.onRegenerate = onRegenerate; self.onDelete = onDelete
        self.onSelectVariant = onSelectVariant
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.message == rhs.message && lhs.conversationID == rhs.conversationID
                && lhs.layoutWidth == rhs.layoutWidth && lhs.scrollBox === rhs.scrollBox
                && lhs.mutationsDisabled == rhs.mutationsDisabled && lhs.highlighted == rhs.highlighted
                && lhs.arrival === rhs.arrival
                && lhs.personaPhrase == rhs.personaPhrase
                && lhs.activeTools == rhs.activeTools
                && lhs.hasAnyToolActivity == rhs.hasAnyToolActivity
                && lhs.turnUserPrompt == rhs.turnUserPrompt
                && lhs.activeTaskToken == rhs.activeTaskToken
                && lhs.isSupplementTarget == rhs.isSupplementTarget
                && lhs.isTaskStopping == rhs.isTaskStopping
                && lhs.assistantDisplayName == rhs.assistantDisplayName
                && lhs.specialistEmoji == rhs.specialistEmoji
                && lhs.specialistAvatar == rhs.specialistAvatar
                && lhs.collaborations === rhs.collaborations
                && lhs.animatedReactionSequences == rhs.animatedReactionSequences
                && lhs.settings === rhs.settings && lhs.speech === rhs.speech && lhs.shelf === rhs.shelf
                && lhs.reasoningExpansion === rhs.reasoningExpansion
        }
    }

    private var roleTitle: String {
        switch message.role {
        case .user: return settings.userDisplayName
        case .assistant:
            if let source = message.remoteSourceLabel, !source.isEmpty {
                return "\(assistantDisplayName) · \(source)"
            }
            return assistantDisplayName
        case .system: return "系统"
        case .tool: return "工具"
        }
    }

    @Environment(\.genUIStreamingBlocks) private var previewBlocks
    private var orderedBlocks: [DesktopMessageDisplayBlock] {
        previewBlocks ?? message.orderedDisplayBlocks(streaming: message.state == .streaming)
    }

    private var isSegmentedMode: Bool {
        message.role == .assistant && settings.replyDeliveryMode == .segmentedBlocks
    }

    private var hasActiveToolCall: Bool {
        activeTools.contains { $0.status == .running || $0.status == .pending }
            || message.tools.contains { $0.status == .running || $0.status == .pending }
    }

    private func segmentedBubbles(_ segment: String, at index: Int, count: Int) -> [String] {
        let open = DesktopSegmentedMarkdownCommitPolicy.isOpenTextBlock(
            in: message, blockIndex: index, totalBlockCount: count)
        let text = settings.intelligentUIEnabled ? segment
            : GenUISegmentedFenceFilter.displayText(segment, streaming: open)
        return DesktopFinalBubbles.visible(text, streaming: open)
    }

    private var hasVisibleAssistantText: Bool {
        guard isSegmentedMode && message.state == .streaming else {
            return !message.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let blocks = orderedBlocks
        return blocks.enumerated().contains { index, block in
            if case .text(let segment) = block {
                return !segmentedBubbles(segment, at: index, count: blocks.count).isEmpty
            }
            return false
        }
    }

    private var inlineStatusPlacement: DesktopHumanStatusPhrase.Placement {
        guard message.state == .streaming else { return .none }
        if !isTaskStopping, let tool = activeTools.last(where: { $0.status == .running }),
           tool.name == "watch_video", let phrase = DesktopVideoWatchProgress.shared.phrases[tool.id] {
            return .header(phrase)
        }
        let bufferingFirstSegment = isSegmentedMode
            && !hasVisibleAssistantText
            && !message.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return DesktopHumanStatusPhrase.resolvePlacement(
            isStreaming: message.state == .streaming,
            isTaskStopping: isTaskStopping,
            hidesToolCalls: settings.hidesToolCalls,
            hasVisibleTools: !message.tools.isEmpty,
            hasAnyToolActivity: hasAnyToolActivity,
            activeTools: activeTools,
            personaPhrase: personaPhrase,
            hasReasoning: !message.reasoning.isEmpty,
            hasVisibleReplyText: hasVisibleAssistantText,
            isBufferingFirstSegment: bufferingFirstSegment,
            isSegmented: isSegmentedMode
        )
    }

    var body: some View {
        let blocks = orderedBlocks
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 10) {
            if message.role != .user {
                HStack(alignment: .center, spacing: 8) {
                    if message.role == .assistant, let specialistEmoji {
                        DesktopBotAvatar(emoji: specialistEmoji, asset: specialistAvatar, size: 21)
                    }
                    Text(roleTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .help(roleTitle)
                    if message.state == .streaming && isSupplementTarget && !isTaskStopping {
                        Text("· 补充中")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesktopTheme.accent)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    let isReadingThisMessage = speech.isSpeaking && speech.currentMessageID == message.id
                    DesktopRowActions(hover: hover, keepVisible: menuOpen || isReadingThisMessage) {
                        actionButtons
                    }
                }
                .frame(height: 24)
            }
            if let replyTo = message.replyTo {
                let isUnavailable = replyTo.unavailable || replyTo.preview.isEmpty
                Button {
                    guard !isUnavailable else { return }
                    if !onTapQuote(replyTo) {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            quotePreviewExpanded.toggle()
                        }
                    }
                } label: {
                    DesktopReplyPreview(replyTo: replyTo, expanded: quotePreviewExpanded)
                }
                .buttonStyle(.plain)
                .help(isUnavailable ? "原消息已不可用" : "点击定位原消息，未载入时展开预览")
            }
            if settings.thinkingDisplayMode != .hidden, !message.reasoning.isEmpty {
                DesktopReasoningCard(reasoning: message.reasoning,
                    thinking: message.state == .streaming && message.text.isEmpty,
                    streaming: message.state == .streaming,
                    autoExpand: settings.thinkingDisplayMode == .collapsed && settings.autoExpandThinking,
                    defaultExpanded: settings.thinkingDisplayMode == .expanded,
                    font: settings.messageFontFamily.swiftUIFont(size: max(12, settings.messageFontSize - 2)),
                    expanded: Binding(get: { reasoningExpansion[message.id] }, set: { reasoningExpansion[message.id] = $0 }))
            }
            if message.role == .user {
                let userGroup = DesktopUserMessagePresentation.from(message, streaming: message.state == .streaming)
                let userContentMaxWidth = min(500, max(200, min(layoutWidth - 58, layoutWidth * 0.74)))
                if let source = message.remoteSourceLabel, !source.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.left.circle")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("来自 \(source)")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .padding(.trailing, 4)
                    .accessibilityIdentifier("incoming-remote-source-\(message.id.uuidString)")
                }
                if !userGroup.isEmpty {
                    let hasText = userGroup.text != nil
                    let hasAudios = !userGroup.audios.isEmpty
                    let hasVideos = !userGroup.videos.isEmpty
                    VStack(alignment: .trailing, spacing: 10) {
                        if !userGroup.images.isEmpty {
                            let imagesAreBottom = !hasText && !hasAudios && !hasVideos
                            if imagesAreBottom {
                                DesktopUserBubbleRow {
                                    DesktopRowActions(hover: hover, keepVisible: menuOpen) { actionButtons }
                                } bubble: {
                                    DesktopUserImageGroupView(
                                        images: userGroup.images,
                                        maxWidth: userContentMaxWidth,
                                        alignment: .trailing
                                    )
                                }
                            } else {
                                DesktopUserImageGroupView(
                                    images: userGroup.images,
                                    maxWidth: userContentMaxWidth,
                                    alignment: .trailing
                                )
                            }
                        }
                        ForEach(Array(userGroup.videos.enumerated()), id: \.offset) { index, video in
                            let isBottom = !hasText && !hasAudios && index == userGroup.videos.count - 1
                            if isBottom {
                                DesktopUserBubbleRow {
                                    DesktopRowActions(hover: hover, keepVisible: menuOpen) { actionButtons }
                                } bubble: {
                                    DesktopVideoCard(video: video, maxWidth: min(420, userContentMaxWidth))
                                }
                            } else {
                                DesktopVideoCard(video: video, maxWidth: min(420, userContentMaxWidth))
                            }
                        }
                        ForEach(Array(userGroup.audios.enumerated()), id: \.offset) { index, audio in
                            let isBottom = !hasText && index == userGroup.audios.count - 1
                            if isBottom {
                                DesktopUserBubbleRow {
                                    DesktopRowActions(hover: hover, keepVisible: menuOpen) { actionButtons }
                                } bubble: {
                                    DesktopAudioCard(audio: audio, maxWidth: min(380, userContentMaxWidth))
                                }
                            } else {
                                DesktopAudioCard(audio: audio, maxWidth: min(380, userContentMaxWidth))
                            }
                        }
                        if let text = userGroup.text {
                            DesktopUserBubbleRow {
                                DesktopRowActions(hover: hover, keepVisible: menuOpen) { actionButtons }
                            } bubble: {
                                userTextBubble(text, maxWidth: userContentMaxWidth)
                            }
                        }
                    }
                    .frame(maxWidth: userContentMaxWidth + 58, alignment: .trailing)
                    .modifier(DesktopBubbleEntrance(arrival))
                }
            } else {
                let placement = inlineStatusPlacement
                if !settings.hidesToolCalls,
                   let progress = DesktopTurnToolProgress(
                       tools: message.tools,
                       isStreaming: message.state == .streaming,
                       hasReplyText: hasVisibleAssistantText
                   ) {
                    DesktopTurnToolProgressBar(
                        progress: progress,
                        historyOnly: progress.showsHistoryOnly(placement: placement),
                        conversationID: conversationID, messageID: message.id, collaborations: collaborations,
                        queryContext: DesktopSearchImageCurator.extractQueryContext(
                            from: progress.tools,
                            userPrompt: turnUserPrompt
                        ),
                        maxWidth: max(280, layoutWidth),
                        expanded: Binding(
                            get: { reasoningExpansion[tool: message.id, "__turn_progress__"] },
                            set: { reasoningExpansion[tool: message.id, "__turn_progress__"] = $0 }
                        ),
                        searchImagesExpanded: Binding(
                            get: { reasoningExpansion[searchImages: message.id] },
                            set: { reasoningExpansion[searchImages: message.id] = $0 }
                        )
                    )
                    .equatable()
                }
                ForEach(Array(blocks.enumerated()), id: \.offset) { blockIndex, block in
                    if case .text = block {
                        assistantBlockView(block, blockIndex: blockIndex, blocks: blocks)
                    } else {
                        assistantBlockView(block, blockIndex: blockIndex, blocks: blocks)
                            .modifier(DesktopBubbleEntrance(arrival, part: .media(blockIndex)))
                    }
                }
                if placement != .none && placement != .toolBar {
                    HStack(alignment: .center, spacing: 8) {
                        if !isTaskStopping {
                            DesktopPulse()
                        }
                        DesktopReplyStatusLabel(placement: placement, stopping: isTaskStopping,
                                                text: message.text, reasoning: message.reasoning)
                        .font(.system(size: max(14, settings.messageFontSize - 0.5), weight: .regular))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .modifier(DesktopSoftShimmer(active: !isTaskStopping))
                    }
                    .padding(.top, hasVisibleAssistantText ? 2 : 0)
                    .modifier(DesktopBubbleEntrance(arrival, part: .status))
                }
            }
            if !message.reactions.isEmpty {
                DesktopReactionPillRow(
                    reactions: message.reactions,
                    isUserBubble: message.role == .user,
                    overlappingBubble: message.role == .user && !blocks.isEmpty,
                    agentDisplayName: assistantDisplayName,
                    agentAvatarEmoji: specialistEmoji, agentAvatar: specialistAvatar,
                    animatedReactionSequences: animatedReactionSequences,
                    onToggleUserReaction: onToggleReaction
                )
                .padding(.top, message.role == .user && !blocks.isEmpty ? -20 : -4)
                .zIndex(2)
            }
            if message.unsupportedPartCount > 0 {
                Label("另有 \(message.unsupportedPartCount) 项内容暂未显示，原始数据已保留。", systemImage: "tray.full")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if message.variantCount > 1 {
                HStack(spacing: 6) {
                    Button { onSelectVariant(message.variantIndex - 1) } label: {
                        Image(systemName: "chevron.left").frame(width: 28, height: 28)
                    }
                    .disabled(mutationsDisabled || message.variantIndex == 0)
                    .help("上一个版本，保留其他消息")
                    .accessibilityLabel("上一个消息版本")
                    Text("\(message.variantIndex + 1) / \(message.variantCount)")
                        .monospacedDigit().font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                        .contentTransition(.numericText())
                        .accessibilityLabel("第 \(message.variantIndex + 1) 个版本，共 \(message.variantCount) 个")
                    Button { onSelectVariant(message.variantIndex + 1) } label: {
                        Image(systemName: "chevron.right").frame(width: 28, height: 28)
                    }
                    .disabled(mutationsDisabled || message.variantIndex + 1 >= message.variantCount)
                    .help("下一个版本，保留其他消息")
                    .accessibilityLabel("下一个消息版本")
                }
                .buttonStyle(.borderless)
                .frame(height: 28)
            }
            if message.state == .cancelled || message.state == .failed {
                let hasContent = !message.text.isEmpty || !message.reasoning.isEmpty || !message.images.isEmpty
                    || !message.videos.isEmpty || !message.audios.isEmpty || message.unsupportedPartCount > 0
                    || !message.tools.isEmpty
                Label(message.state == .cancelled ? (hasContent ? "已停止，已保留生成内容" : "已停止，可重新生成") : "生成未完成，可重试", systemImage: message.state == .cancelled ? "stop.circle" : "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
        .background(highlighted && message.role != .user ? DesktopTheme.honeySoft : .clear,
            in: RoundedRectangle(cornerRadius: 10).inset(by: -10))
        .animation(.easeOut(duration: 0.18), value: highlighted)
        .contentShape(Rectangle())
        .onHover { hover.update($0, scrollBox: scrollBox) }
        .onChange(of: message.text) { copied = false }
        .onDisappear { hover.update(false, scrollBox: scrollBox) }
        .contextMenu { messageActions }
        .alert("无法朗读", isPresented: Binding(get: { speechError != nil }, set: { if !$0 { speechError = nil } })) {
            Button("好", role: .cancel) { speechError = nil }
        } message: { Text(speechError ?? "") }
    }

    private func userTextBubble(_ segment: String, maxWidth: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return Text(segment)
            .font(settings.messageFontFamily.swiftUIFont(size: settings.messageFontSize + 0.5))
            .foregroundStyle(DesktopTheme.ink)
            .lineSpacing(4.5)
            .textSelection(.enabled)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background {
                shape.fill(DesktopTheme.paperDeep)
                    .overlay(shape.fill(DesktopTheme.honeySoft.opacity(scheme == .dark ? 0.52 : 0.42)))
            }
            .overlay(shape.strokeBorder(highlighted ? DesktopTheme.honeyEdge : DesktopTheme.hairlineStrong.opacity(0.72), lineWidth: 0.75))
            .shadow(color: .black.opacity(scheme == .dark ? 0.2 : 0.028), radius: 8, y: 2)
            .frame(maxWidth: maxWidth, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("amber.chat.userTextBubble")
    }

    @ViewBuilder
    private func assistantBlockView(_ block: DesktopMessageDisplayBlock, blockIndex: Int, blocks: [DesktopMessageDisplayBlock]) -> some View {
        switch block {
        case .text(let segment):
            let totalBlockCount = blocks.count
            let textPartIndex = blocks.prefix(blockIndex).reduce(into: 0) { count, item in
                if case .text = item { count += 1 }
            }
            let isTrailingBlock = blockIndex + 1 >= totalBlockCount && !hasActiveToolCall
            let bubbles = message.role != .assistant ? [segment] : isSegmentedMode
                ? segmentedBubbles(segment, at: blockIndex, count: totalBlockCount)
                : splitExplicitAssistantBubbles(text: segment,
                    stripIncompleteStreamingTail: message.state == .streaming && isTrailingBlock)
            if !bubbles.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(bubbles.enumerated()), id: \.offset) { bubbleIndex, bubbleText in
                        assistantTextBubble(
                            bubbleText,
                            streaming: !isSegmentedMode && message.state == .streaming && isTrailingBlock
                                && bubbleIndex == bubbles.count - 1,
                            textPartIndex: textPartIndex
                        )
                        .environment(\.desktopIntelligentUIEnabled, settings.intelligentUIEnabled && !message.hasScheduledCard)
                        .modifier(DesktopBubbleEntrance(arrival, part: .text(textPartIndex, bubbleIndex)))
                    }
                }
            }
        case .images(let images):
            if images.count == 1, let first = images.first {
                DesktopMessageImageView(
                    source: first,
                    maxWidth: min(420, max(240, layoutWidth * 0.68)),
                    maxHeight: 280,
                    alignment: .leading
                )
            } else if !images.isEmpty {
                DesktopMessageImageGallery(
                    images: images,
                    maxWidth: min(520, max(260, layoutWidth * 0.82)),
                    alignment: .leading
                )
            }
        case .video(let video):
            DesktopVideoCard(video: video, maxWidth: min(480, max(260, layoutWidth * 0.74)))
        case .audio(let audio):
            if message.role == .assistant, let clip = audio.voice {
                DesktopVoiceBubble(clip: clip) {
                    assistantTextBubble(clip.transcript, streaming: false, textPartIndex: blockIndex)
                }
            } else {
                DesktopAudioCard(audio: audio, maxWidth: min(420, max(240, layoutWidth * 0.65)))
            }
        case .tool: EmptyView()
        case .genUiSurface(let surfaceJSON, let fallback, let toolCallID):
            if message.hasScheduledCard {
                if settings.intelligentUIEnabled, message.state == .complete, let surface = message.scheduledSurface {
                    GenUINativeSurfaceView(surface: surface)
                        .environment(\.genUINativeActionsEnabled, false)
                        .id(surface.surfaceId)
                } else {
                    assistantTextBubble(fallback, streaming: false, textPartIndex: blockIndex)
                        .environment(\.desktopIntelligentUIEnabled, false)
                }
            } else if settings.intelligentUIEnabled,
                      let surface = GenUINativeSurface.decodeValidated(from: surfaceJSON) {
                GenUINativeSurfaceView(
                    surface: surface,
                    isPreview: message.state == .streaming,
                    isSourceMessageComplete: message.state == .complete,
                    sourceMessageID: message.id.uuidString
                )
                .id("mac-surface:\(message.id.uuidString):\(toolCallID ?? "text"):\(surface.surfaceId):\(surface.revision)")
            } else if !fallback.isEmpty {
                assistantTextBubble(
                    fallback,
                    streaming: false,
                    textPartIndex: 0
                )
            }
        }
    }

    private func assistantTextBubble(
        _ text: String,
        streaming: Bool,
        textPartIndex: Int
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return DesktopMarkdown(
            text: text, fontFamily: settings.messageFontFamily, fontSize: settings.messageFontSize,
            streaming: streaming, maxWidth: max(248, layoutWidth - 36),
            messageID: message.id.uuidString, textPartIndex: textPartIndex, isMessageComplete: message.state == .complete
        )
        .environment(\.desktopCodePinning, codePinning)
        .padding(.horizontal, 18).padding(.vertical, 13)
        .frame(maxWidth: max(280, layoutWidth), alignment: .leading)
        .background(DesktopTheme.card.opacity(scheme == .dark ? 0.88 : 0.96), in: shape)
        .overlay(shape.strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(scheme == .dark ? 0.16 : 0.025), radius: 8, y: 2)
    }

    private var actionButtons: some View {
        HStack(spacing: 2) {
            let copyText = message.plainDisplayText
            if message.role == .assistant, !copyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let isReadingThis = speech.isSpeaking && speech.currentMessageID == message.id
                Button {
                    if isReadingThis {
                        speech.stop(messageID: message.id)
                    } else if !speech.speak(text: copyText, messageID: message.id) {
                        speechError = speech.error ?? "无法开始朗读，请检查语音设置。"
                    }
                } label: {
                    Image(systemName: isReadingThis ? "speaker.slash.fill" : "speaker.wave.2")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(isReadingThis ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                }
                .buttonStyle(DesktopQuietButtonStyle())
                .disabled(speech.isReservedForCall)
                .help(isReadingThis ? "停止朗读" : "朗读回复")
                .accessibilityLabel(isReadingThis ? "停止朗读" : "朗读回复")
            }
            if !copyText.isEmpty || !message.images.isEmpty {
                Button(action: copyMessageContent) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 12)).frame(width: 24, height: 24)
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .foregroundStyle(copied ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                }
                .buttonStyle(DesktopQuietButtonStyle())
                .help(copied ? "已复制" : (copyText.isEmpty ? "复制图片" : "复制消息"))
                .accessibilityLabel(copyText.isEmpty ? "复制图片" : "复制消息")
            }
            Menu {
                messageActions
                    .onAppear { menuOpen = true }
                    .onDisappear { menuOpen = false }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12)).frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .foregroundStyle(DesktopTheme.inkTertiary)
            .menuIndicator(.hidden)
            .fixedSize()
            .background(DesktopShareAnchorView(anchor: shareAnchor))
            .help(mutationsDisabled ? "生成或保存完成后可更改消息" : "消息操作")
            .accessibilityLabel("\(roleTitle)的消息操作")
        }
    }

    private var pinnedMessage: DesktopPinnedSnippet? {
        shelf.pinnedSnippet(messageID: message.id, kind: .message, text: message.plainDisplayText, in: conversationID)
    }

    private var codePinning: DesktopCodePinning {
        DesktopCodePinning(
            messageID: message.id,
            conversationID: conversationID,
            shelf: shelf,
            isPinned: { shelf.pinnedSnippet(messageID: message.id, kind: .code, text: $0, in: conversationID) != nil },
            toggle: { code, language in
                if let pin = shelf.pinnedSnippet(messageID: message.id, kind: .code, text: code, in: conversationID) {
                    shelf.unpin(pin.id, in: conversationID)
                } else {
                    shelf.pin(messageID: message.id, kind: .code, text: code, codeLanguage: language, in: conversationID)
                }
            })
    }

    private func copyMessageContent() {
        let copyText = message.plainDisplayText
        if !copyText.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copyText, forType: .string)
            copied = true
        } else if let firstImage = message.images.first {
            Task { copied = await DesktopRemoteImageCache.shared.copyImageToPasteboard(from: firstImage.url) }
        }
    }

    @ViewBuilder private var messageActions: some View {
        DesktopMessageActionItems(message: message, speech: speech, mutationsDisabled: mutationsDisabled,
            isPinned: pinnedMessage != nil,
            onTogglePin: {
                if let pin = pinnedMessage { shelf.unpin(pin.id, in: conversationID) }
                else { shelf.pin(messageID: message.id, kind: .message, text: message.plainDisplayText, in: conversationID) }
            },
            onCopy: copyMessageContent,
            onReply: onReply,
            onToggleReaction: onToggleReaction,
            onExport: onExport,
            onShare: { shareAnchor.share(message.plainDisplayText) },
            onEdit: onEdit, onRegenerate: onRegenerate, onDelete: onDelete,
            onSpeechError: { speechError = $0 })
    }
}

/// Lazy stacks estimate unseen rows and correct later, which shows up as the content height briefly jumping while
/// streaming. Normal conversations are laid out eagerly (exact heights, stable bottom); very long ones stay lazy.
private struct DesktopTranscriptStack<Content: View>: View {
    let eager: Bool
    @ViewBuilder let content: Content
    var body: some View {
        if eager { VStack(alignment: .leading, spacing: 18) { content } }
        else { LazyVStack(alignment: .leading, spacing: 18) { content } }
    }
}

extension DesktopMessage {
    /// Only tool calls: nothing else would render once tool cards are hidden.
    var isToolOnly: Bool {
        !tools.isEmpty && text.isEmpty && reasoning.isEmpty && images.isEmpty && videos.isEmpty && audios.isEmpty && unsupportedPartCount == 0
    }

}

/// Per-message thinking-card choice (nil = follow settings), kept outside the row so placeholders don't reset it.
@MainActor @Observable final class DesktopReasoningExpansion {
    private var values: [UUID: Bool] = [:]
    private var tools: Set<String> = []
    private var searchImages: [UUID: Bool] = [:]
    subscript(id: UUID) -> Bool? {
        get { values[id] }
        set { values[id] = newValue }
    }
    /// Tool cards start folded; only opened ones are remembered.
    subscript(tool messageID: UUID, toolID: String) -> Bool {
        get { tools.contains("\(messageID)/\(toolID)") }
        set { if newValue { tools.insert("\(messageID)/\(toolID)") } else { tools.remove("\(messageID)/\(toolID)") } }
    }
    /// Manual expand/collapse choice for search reference images (nil = auto-collapse after search).
    subscript(searchImages messageID: UUID) -> Bool? {
        get { searchImages[messageID] }
        set { searchImages[messageID] = newValue }
    }
}

/// Last exact height of each row, valid only for the inputs it was measured with. Reference type held in @State:
/// recording a measurement must not invalidate the transcript (that would turn layout into a feedback loop).
@MainActor final class DesktopRowHeights {
    struct Layout: Equatable {
        let message: DesktopMessage
        let width: Int
        let fontFamily: DesktopMessageFontFamily
        let fontSize: Double
        let reasoningExpanded: Bool?
        let autoExpandThinking: Bool
        let reasoningExpandedByDefault: Bool
        let hidesToolCalls: Bool
        let expandedTools: [String]
        var thinkingDisplayMode: DesktopThinkingDisplayMode = .collapsed
    }

    struct Measurement: Equatable {
        let layout: Layout
        /// In the transcript content's own coordinate space, so scrolling never changes it.
        let frame: CGRect
    }

    private var values: [UUID: Measurement] = [:]
    private var frames: [UUID: CGRect] = [:]

    /// Returns true when the row's height changed, i.e. everything below it moved.
    @discardableResult
    func record(_ rowID: UUID, _ measurement: Measurement) -> Bool {
        guard measurement.frame.height > 0 else { return false }
        let previous = values[rowID]?.frame.height
        values[rowID] = measurement
        frames[rowID] = measurement.frame
        return previous.map { abs($0 - measurement.frame.height) > 0.5 } ?? true
    }

    /// Placeholders keep reporting where they are, so positions stay real after rows above them change.
    func place(_ rowID: UUID, _ frame: CGRect) { frames[rowID] = frame }

    func invalidate(_ rowID: UUID) { values.removeValue(forKey: rowID) }

    func height(_ rowID: UUID, layout: Layout) -> CGFloat? {
        guard let value = values[rowID], value.layout == layout else { return nil }
        return value.frame.height
    }

    /// Last height regardless of inputs (a streaming reply out of view keeps it until the reader returns).
    func anyHeight(_ rowID: UUID) -> CGFloat? { values[rowID]?.frame.height }

    func frame(_ rowID: UUID) -> CGRect? { frames[rowID] }
}

/// The rows rendered for real: every row whose measured frame lies within 1.5 viewports of what the reader sees,
/// plus any row not laid out yet. The window is re-picked when the viewport nears its edge or a row's height changes.
struct DesktopLiveRows: Equatable {
    struct Viewport: Equatable {
        let visible: CGRect
        let width: Int
    }

    /// Clamps scroll-container width to the centered transcript column width so outer chrome changes (such as
    /// toggling the sidebar or inspector when the column is already at `maxWidth`) do not invalidate row heights.
    static func contentWidth(forContainerWidth containerWidth: CGFloat,
                             maxWidth: CGFloat = DesktopTheme.contentWidth,
                             horizontalPadding: CGFloat = 48) -> Int {
        Int(min(max(0, containerWidth - horizontalPadding), maxWidth).rounded())
    }

    /// The scroll view's content starts with the transcript's 32pt top padding.
    private static let topInset: CGFloat = 32
    private let window: ClosedRange<CGFloat>
    private let rows: Set<Int>

    @MainActor init(visible: CGRect, rowIDs: [UUID], heights: DesktopRowHeights) {
        let margin = max(visible.height, 1) * 1.5
        window = (visible.minY - margin)...(visible.maxY + margin)
        var rows = Set<Int>()
        for (index, id) in rowIDs.enumerated() {
            guard let frame = heights.frame(id) else { rows.insert(index); continue }
            let top = frame.minY + Self.topInset, bottom = frame.maxY + Self.topInset
            if bottom >= window.lowerBound, top <= window.upperBound { rows.insert(index) }
        }
        self.rows = rows
    }

    func contains(_ index: Int) -> Bool { rows.contains(index) }

    func covers(_ visible: CGRect) -> Bool {
        let slack = visible.height * 0.5
        return visible.minY - slack >= window.lowerBound && visible.maxY + slack <= window.upperBound
    }
}

// MARK: - Overlapping Reaction Capsules & Mini Circular Main Avatar

struct DesktopReactionPillGroup: Identifiable, Equatable {
    let emoji: String
    let hasUser: Bool
    let hasAgent: Bool
    let count: Int
    let latestSeq: Int64
    let latestActor: String

    var id: String { emoji }

    static func grouped(from reactions: [String: DesktopMessageReactionState]) -> [DesktopReactionPillGroup] {
        var order: [String] = []
        var byEmoji: [String: (hasUser: Bool, hasAgent: Bool, count: Int, latestSeq: Int64, latestActor: String)] = [:]
        for actor in [DesktopMessageReactionConstants.actorAgent, DesktopMessageReactionConstants.actorUser] {
            guard let state = reactions[actor] else { continue }
            let emoji = state.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !emoji.isEmpty else { continue }
            if var existing = byEmoji[emoji] {
                existing.hasUser = existing.hasUser || (actor == DesktopMessageReactionConstants.actorUser)
                existing.hasAgent = existing.hasAgent || (actor == DesktopMessageReactionConstants.actorAgent)
                existing.count += 1
                if state.seq >= existing.latestSeq {
                    existing.latestSeq = state.seq
                    existing.latestActor = actor
                }
                byEmoji[emoji] = existing
            } else {
                order.append(emoji)
                byEmoji[emoji] = (
                    hasUser: actor == DesktopMessageReactionConstants.actorUser,
                    hasAgent: actor == DesktopMessageReactionConstants.actorAgent,
                    count: 1,
                    latestSeq: state.seq,
                    latestActor: actor
                )
            }
        }
        return order.compactMap { emoji in
            guard let item = byEmoji[emoji] else { return nil }
            return DesktopReactionPillGroup(
                emoji: emoji,
                hasUser: item.hasUser,
                hasAgent: item.hasAgent,
                count: item.count,
                latestSeq: item.latestSeq,
                latestActor: item.latestActor
            )
        }
    }
}

/// Reaction capsules that overlap the bottom edge of the message bubble and attach a mini circular main avatar
/// beside Agent emoji reactions.
struct DesktopReactionPillRow: View {
    let reactions: [String: DesktopMessageReactionState]
    let isUserBubble: Bool
    let overlappingBubble: Bool
    var agentDisplayName: String = DesktopAgentSoulStore.defaultDisplayName
    var agentAvatarEmoji: String? = nil
    var agentAvatar: DesktopAvatarAsset? = nil
    var animatedReactionSequences: [String: Int64] = [:]
    let onToggleUserReaction: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var groups: [DesktopReactionPillGroup] {
        DesktopReactionPillGroup.grouped(from: reactions)
    }

    var body: some View {
        if !groups.isEmpty {
            HStack(spacing: 6) {
                ForEach(groups) { group in
                    let shouldAnimate = animatedReactionSequences[group.latestActor] == group.latestSeq
                    Button {
                        if group.hasUser { onToggleUserReaction(group.emoji) }
                    } label: {
                        HStack(spacing: 4) {
                            Text(group.emoji)
                                .font(.system(size: 12.5))
                            if group.hasAgent {
                                if let agentAvatarEmoji {
                                    DesktopBotAvatar(emoji: agentAvatarEmoji, asset: agentAvatar, size: 16)
                                } else {
                                    DesktopAgentReactionMiniAvatar(size: 16, displayName: agentDisplayName)
                                }
                            }
                            if group.count > 1 {
                                Text("\(group.count)")
                                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(group.hasUser ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                            }
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, (group.hasAgent && group.count <= 1) ? 5 : 7)
                        .padding(.vertical, 2.5)
                        .background(
                            group.hasUser ? DesktopTheme.honeySoft : DesktopTheme.card,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                group.hasUser ? DesktopTheme.accent.opacity(0.48) : DesktopTheme.hairlineStrong,
                                lineWidth: 0.75
                            )
                        )
                        .overlay(
                            Capsule().stroke(DesktopTheme.paper, lineWidth: overlappingBubble ? 1.5 : 0)
                        )
                        .shadow(
                            color: overlappingBubble && colorScheme == .light ? Color.black.opacity(0.08) : .clear,
                            radius: 3,
                            y: 1
                        )
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(group.hasUser)
                    .help(group.hasUser ? "点击撤回你的表情回应" : "\(agentDisplayName) 的回应")
                    .accessibilityLabel(accessibilityText(for: group))
                    .transition(
                        shouldAnimate
                            ? (reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                            : .identity
                    )
                }
            }
            .padding(.trailing, (isUserBubble && overlappingBubble) ? 10 : 0)
            .padding(.leading, (!isUserBubble && overlappingBubble) ? 8 : 0)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.26, dampingFraction: 0.72),
                value: reactions
            )
        }
    }

    private func accessibilityText(for group: DesktopReactionPillGroup) -> String {
        if group.hasUser && group.hasAgent {
            return "你和 \(agentDisplayName) 都对这条消息回应了 \(group.emoji)"
        }
        if group.hasUser {
            return "你对这条消息回应了 \(group.emoji)"
        }
        return "\(agentDisplayName) 对这条消息回应了 \(group.emoji)"
    }
}

/// Circular mini main persona avatar shown inside Agent reaction capsules.
struct DesktopAgentReactionMiniAvatar: View {
    let size: CGFloat
    var displayName: String = DesktopAgentSoulStore.defaultDisplayName
    var emoji: String? = nil
    var avatarStore: DesktopAvatarStore = .shared

    var body: some View {
        ZStack {
            Circle()
                .fill(DesktopTheme.honeySoft)
            if let emoji {
                Text(String(emoji.prefix(1)))
                    .font(.system(size: size * 0.65))
            } else if let asset = avatarStore.asset(for: .idle) {
                DesktopDynamicAvatarView(asset: asset, slot: .idle, size: size, freeze: true)
                    .id(asset.id)
            } else if let nsImage = NSImage(named: "AmberMark") {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Text(String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased().isEmpty ? "A" : String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)))
                    .font(.system(size: max(8, size * 0.56), weight: .semibold))
                    .foregroundStyle(DesktopTheme.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(DesktopTheme.hairlineStrong.opacity(0.75), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }
}

struct DesktopReplyPreview: View {
    let replyTo: DesktopReplyTo
    let expanded: Bool

    var body: some View {
        let isUnavailable = replyTo.unavailable || replyTo.preview.isEmpty
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isUnavailable ? DesktopTheme.inkTertiary.opacity(0.4) : DesktopTheme.accent.opacity(0.75))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(replyTo.role == "user" ? "引用你的原消息" : "引用原回复")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Text(isUnavailable ? "原消息不可用" : replyTo.preview)
                    .font(.system(size: 12))
                    .foregroundStyle(isUnavailable ? DesktopTheme.inkTertiary : DesktopTheme.inkSecondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
    }
}
