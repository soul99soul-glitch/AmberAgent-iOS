import AppKit
import SwiftUI

struct DesktopTranscriptFocus: Equatable {
    let id = UUID()
    let conversationID: UUID
    let messageID: UUID
}

@MainActor
private final class DesktopTranscriptScrollBox {
    var followsBottom = true
    var userScrolling = false
    var visibleRect = CGRect.zero
    var geometry: DesktopScrollFollower.Geometry?
}

@MainActor
private final class DesktopTranscriptScrollPositionController {
    var scrollToY: ((CGFloat) -> Void)?

    func scroll(toY y: CGFloat) {
        scrollToY?(y)
    }
}

private struct DesktopTranscriptScrollPositionModifier: ViewModifier {
    let controller: DesktopTranscriptScrollPositionController
    @State private var position = ScrollPosition(edge: .bottom)

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onAppear {
                controller.scrollToY = { y in
                    position.scrollTo(y: y)
                }
            }
            .onDisappear {
                controller.scrollToY = nil
            }
    }
}

private struct DesktopTranscriptRows: RandomAccessCollection {
    typealias Element = (offset: Int, element: DesktopMessage, timestampLabel: String?, turnChanged: Bool)
    var prefix: [Element] = []
    var tail: Element?

    var startIndex: Int { 0 }
    var endIndex: Int { prefix.count + (tail == nil ? 0 : 1) }
    subscript(index: Int) -> Element { index == prefix.count ? tail! : prefix[index] }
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
                var row = tail
                if hidesToolCalls {
                    row.tools = []
                    row.parts.removeAll { $0.kind == .tool }
                }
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
    @Environment(\.desktopWindowVisible) private var windowVisible
    @Environment(\.desktopWindowRefreshRate) private var refreshRate
    @State private var editingMessage: MessageEditDraft?
    @State private var findPresented = false
    @State private var findQuery = ""
    @State private var find = DesktopConversationFind()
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
    @State private var nearBottom = true
    /// Non-observable scroll bookkeeping so per-pixel scroll events and 120Hz follower ticks never re-evaluate body.
    @State private var scrollBox = DesktopTranscriptScrollBox()
    /// Isolated ScrollPosition writer (iOS「仲裁者」): avoids invalidating DesktopTranscript.body at 120Hz.
    @State private var scrollPositionController = DesktopTranscriptScrollPositionController()
    @State private var follower = DesktopScrollFollower()
    /// Rows far outside the viewport render as fixed-height placeholders using their last exact measurement, so a
    /// streaming snapshot only lays out the rows near the reader (lazy-stack estimates would make the bottom jump).
    @State private var rowHeights = DesktopRowHeights()
    @State private var reasoningExpansion = DesktopReasoningExpansion()
    @State private var liveRows: DesktopLiveRows?
    @State private var layoutWidth = 0
    @State private var visibleRowsCache = DesktopVisibleRowsCache()

    var body: some View {
        let rows = visibleRows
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
                    .onChange(of: conversation.messages) { updateFind() }
                    .onChange(of: workspace.voiceCall.activeCallID) { updateFind() }
            }
            ScrollView {
                DesktopTranscriptStack(eager: isWindowed) {
                    ForEach(rows, id: \.element.rowIdentity) { row in
                        let index = row.offset
                        let message = row.element
                        let following = conversation.messages.count - index - 1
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
                        } else if let orchestrationCard = message.orchestrationCard {
                            DesktopOrchestrationCardView(
                                card: orchestrationCard,
                                assistantDisplayName: resolvedAssistantName,
                                highlighted: highlighted
                            )
                            .equatable()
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
                                }
                            )
                            .equatable()
                        } else {
                        let matchedTask = workspace.activeTask(forMessageID: message.id)
                        let taskToken = matchedTask?.token
                        let isSupplementSelected = taskToken != nil && workspace.selectedSupplementRunID == taskToken
                        let taskStopping = taskToken.map(workspace.isTaskStopping) ?? false
                        let status = message.state == .streaming
                            ? matchedTask?.personaStatus ?? workspace.dialoguePersonaStatus[conversation.id] : nil
                        DesktopMessageRow(message: message, conversationID: conversation.id, settings: workspace.settings,
                            speech: workspace.speech, shelf: workspace.artifactShelf, reasoningExpansion: reasoningExpansion,
                            layoutWidth: CGFloat(max(240, layoutWidth)),
                            mutationsDisabled: isMutationsDisabled, highlighted: highlighted, followingCount: following,
                            activeTaskToken: taskToken,
                            personaPhrase: workspace.settings.hidesToolCalls && status?.toolActive == true
                                ? "正在使用工具…" : status?.phrase,
                            isSupplementTarget: isSupplementSelected,
                            isTaskStopping: taskStopping,
                            assistantDisplayName: resolvedAssistantName,
                            specialistEmoji: specialistBot?.avatarEmoji,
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
                                    withAnimation(.easeInOut(duration: 0.22)) {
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
                                return false
                            },
                            onExport: { DesktopFileActions.exportMessage(workspace, messageID: message.id) },
                            onEdit: { editingMessage = MessageEditDraft(id: message.id, ownerID: conversation.id,
                                text: message.textForEditing, followingCount: following) },
                            onRegenerate: { requestRegeneration(message, followingCount: following) },
                            onDelete: { confirmation = .delete(message.id, ownerID: conversation.id, variants: message.variantCount) },
                            onSelectVariant: { workspace.selectVariant(message.id, index: $0) })
                            // Each snapshot rebuilds these closures; without this every history row re-renders per chunk.
                            .equatable()
                            .modifier(DesktopRiseIn(enabled: message.id == conversation.messages.last?.id
                                && message.state == .streaming && message.text.isEmpty))
                            .modifier(DesktopStreamingEdge(active: message.state == .streaming))
                        }
                        }
                        .padding(.top, row.timestampLabel == nil && row.turnChanged ? 6 : 0)
                        .id(message.rowIdentity)
                    }
                    if !isMutationsDisabled, let last = conversation.messages.last, last.role == .assistant,
                       last.state == .cancelled || last.state == .failed {
                        Button("重新生成", systemImage: "arrow.clockwise") { workspace.retry() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("retry-generation")
                    }
                    Color.clear.frame(height: 1).id("conversation-bottom")
                }
                .coordinateSpace(.named(Self.contentSpace))
                .frame(maxWidth: DesktopTheme.contentWidth)
                .padding(.horizontal, 24)
                .padding(.top, showsTopFade ? 48 : 32)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
                // Streaming text growth is not an animatable event for the list; only explicit withAnimation moves rows.
                .transaction(value: conversation.messages.last?.text.utf8.count) { $0.animation = nil }
                .transaction(value: conversation.messages.last?.reasoning.utf8.count) { $0.animation = nil }
                .transaction(value: conversation.messages.last?.tools.count) { $0.animation = nil }
                .environment(\.desktopIntelligentUIHost, workspace.intelligentUIHost)
                .environment(\.desktopIntelligentUIConversationID, conversation.id.uuidString)
                .environment(\.desktopIntelligentUIBusy, isGeneratingOrMutating)
                .environment(\.desktopIntelligentUIEnabled, workspace.settings.intelligentUIEnabled)
            }
            .modifier(DesktopTranscriptScrollPositionModifier(controller: scrollPositionController))
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // Growth never moves what the reader sees; the follower alone glides the view down.
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .onScrollGeometryChange(for: DesktopScrollFollower.Geometry.self) { geometry in
                .init(offset: geometry.contentOffset.y, bottom: max(0, geometry.contentSize.height - geometry.containerSize.height))
            } action: { _, value in
                let nextNearBottom = value.bottom - value.offset < 80
                if nearBottom != nextNearBottom { nearBottom = nextNearBottom }
                if scrollBox.userScrolling { scrollBox.followsBottom = nextNearBottom && workspace.settings.automaticallyFollowGeneration }
                scrollBox.geometry = value
                updateFollower(value)
            }
            .onChange(of: windowVisible) { _, visible in
                if !visible { follower.stop() }
                else if let geometry = scrollBox.geometry { updateFollower(geometry) }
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
            .onScrollPhaseChange { _, phase in
                let isScrolling = phase == .interacting || phase == .decelerating
                scrollBox.userScrolling = isScrolling
                if workspace.transcriptIsUserScrolling != isScrolling {
                    workspace.transcriptIsUserScrolling = isScrolling
                }
                if phase == .interacting { scrollBox.followsBottom = false; follower.stop() }
                if phase == .idle, nearBottom { scrollBox.followsBottom = workspace.settings.automaticallyFollowGeneration }
            }
            .onChange(of: conversation.messages.count) {
                // Row indices shifted: the window must be re-picked now, not on the next scroll.
                repickLiveRows()
                if scrollBox.followsBottom, workspace.settings.automaticallyFollowGeneration {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("conversation-bottom", anchor: .bottom) }
                }
            }
            .onChange(of: conversation.id, initial: true) {
                rowHeights = DesktopRowHeights()
                liveRows = nil
                if let focusRequest, focusRequest.conversationID == conversation.id {
                    scrollBox.followsBottom = false
                    proxy.scrollTo(rowID(for: focusRequest.messageID), anchor: .center)
                } else {
                    scrollBox.followsBottom = workspace.settings.automaticallyFollowGeneration
                    proxy.scrollTo("conversation-bottom", anchor: .bottom)
                }
            }
            .onChange(of: focusRequest) { _, request in
                guard let request, request.conversationID == conversation.id else { return }
                reveal(request.messageID, proxy: proxy)
            }
            .onChange(of: find.currentMessageID) { _, id in
                if findPresented, let id { reveal(id, proxy: proxy) }
            }
            .onChange(of: workspace.settings.automaticallyFollowGeneration) { _, enabled in
                scrollBox.followsBottom = enabled && nearBottom
            }
            .overlay(alignment: .top) {
                if showsTopFade && !findPresented {
                    topFade
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !nearBottom {
                    Button {
                        scrollBox.followsBottom = workspace.settings.automaticallyFollowGeneration
                        // Render everything for the jump: a placeholder streaming reply would end the scroll mid-reply.
                        liveRows = nil
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("conversation-bottom", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .frame(width: 32, height: 32)
                            .background(DesktopTheme.card, in: Circle())
                            .overlay(Circle().strokeBorder(DesktopTheme.hairlineStrong))
                            .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                    }
                    .buttonStyle(DesktopPressButtonStyle())
                    .help("回到最新消息")
                    .accessibilityLabel("回到最新消息")
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                }
            }
            }
        }
        .onChange(of: findRequest) {
            findPresented = true
            findFocused = true
        }
        .onChange(of: findQuery) { updateFind() }
        .onDisappear { workspace.transcriptIsUserScrolling = false; follower.stop() }
        .accessibilityIdentifier("conversation-transcript")
        .sheet(item: $selectedVoiceCallSheet) { item in
            DesktopVoiceCallDetailSheet(
                summary: item.summary,
                entries: visibleRowsCache.entries(for: item.summary.callID, in: conversation.messages),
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
            expandedTools: message.tools.filter { reasoningExpansion[tool: message.id, $0.id] }.map(\.id))
    }

    /// Rows keep their index in `conversation.messages`; multi-step assistant tool rounds coalesce into one row
    /// so progress updates in-place instead of emitting a separate row or card per tool round.
    private var visibleRows: DesktopTranscriptRows {
        visibleRowsCache.rows(
            owner: conversation.id,
            messages: conversation.messages,
            revision: workspace.transcriptRevision,
            tailChange: workspace.transcriptTailChange,
            hidesToolCalls: workspace.settings.hidesToolCalls,
            activeOwnedGroups: workspace.activeOwnedMessageGroups(in: conversation.id),
            activeVoiceCallID: workspace.voiceCall.isActive ? workspace.voiceCall.activeCallID : nil
        )
    }

    private func updateFollower(_ geometry: DesktopScrollFollower.Geometry) {
        follower.update(target: geometry.bottom, actual: geometry.offset,
            following: windowVisible && scrollBox.followsBottom && workspace.settings.automaticallyFollowGeneration && !scrollBox.userScrolling,
            streaming: workspace.isSelectedConversationGenerating, refreshRate: refreshRate) {
                scrollPositionController.scroll(toY: $0)
            }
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

    private func updateFind() { find.update(findQuery, messages: visibleRows.map(\.element)) }

    private func closeFind() {
        findPresented = false
        findFocused = false
    }

    private func rowID(for messageID: UUID) -> UUID {
        conversation.messages.first { $0.id == messageID }?.rowIdentity ?? messageID
    }

    private func reveal(_ messageID: UUID, proxy: ScrollViewProxy) {
        scrollBox.followsBottom = false
        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(rowID(for: messageID), anchor: .center) }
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

/// Equatable over the values the row renders and its actions read; the closures are rebuilt from the same values,
/// so a row whose inputs are unchanged keeps its previous closures. Observable settings/shelf/speech track themselves.
private struct DesktopMessageRow: View, Equatable {
    let message: DesktopMessage
    let conversationID: UUID
    let settings: DesktopSettings
    let speech: DesktopSpeechPlayer
    let shelf: DesktopArtifactShelf
    let reasoningExpansion: DesktopReasoningExpansion
    let layoutWidth: CGFloat
    let mutationsDisabled: Bool
    let highlighted: Bool
    let followingCount: Int
    let activeTaskToken: UUID?
    let personaPhrase: String?
    let isSupplementTarget: Bool
    let isTaskStopping: Bool
    let assistantDisplayName: String
    let specialistEmoji: String?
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
    @State private var hovering = false
    @State private var menuOpen = false
    @State private var copied = false
    @State private var speechError: String?
    @State private var shareAnchor = DesktopShareAnchor()
    @State private var quotePreviewExpanded = false

    init(message: DesktopMessage, conversationID: UUID, settings: DesktopSettings, speech: DesktopSpeechPlayer,
         shelf: DesktopArtifactShelf, reasoningExpansion: DesktopReasoningExpansion,
         layoutWidth: CGFloat = 680,
         mutationsDisabled: Bool, highlighted: Bool, followingCount: Int,
         activeTaskToken: UUID? = nil, personaPhrase: String? = nil, isSupplementTarget: Bool = false, isTaskStopping: Bool = false,
         assistantDisplayName: String? = nil, specialistEmoji: String? = nil,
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
        self.layoutWidth = layoutWidth
        self.mutationsDisabled = mutationsDisabled; self.highlighted = highlighted
        self.followingCount = followingCount
        self.personaPhrase = personaPhrase
        self.activeTaskToken = activeTaskToken
        self.isSupplementTarget = isSupplementTarget
        self.isTaskStopping = isTaskStopping
        self.assistantDisplayName = assistantDisplayName ?? settings.assistantDisplayName
        self.specialistEmoji = specialistEmoji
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
                && lhs.layoutWidth == rhs.layoutWidth
                && lhs.mutationsDisabled == rhs.mutationsDisabled && lhs.highlighted == rhs.highlighted
                && lhs.followingCount == rhs.followingCount
                && lhs.personaPhrase == rhs.personaPhrase
                && lhs.activeTaskToken == rhs.activeTaskToken
                && lhs.isSupplementTarget == rhs.isSupplementTarget
                && lhs.isTaskStopping == rhs.isTaskStopping
                && lhs.assistantDisplayName == rhs.assistantDisplayName
                && lhs.specialistEmoji == rhs.specialistEmoji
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

    private var orderedBlocks: [DesktopMessageDisplayBlock] {
        message.orderedDisplayBlocks(streaming: message.state == .streaming)
    }

    private var hasVisibleAssistantText: Bool {
        !message.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 10) {
            if message.role != .user {
                HStack(alignment: .center, spacing: 8) {
                    DesktopAgentReactionMiniAvatar(size: 18, displayName: assistantDisplayName, emoji: specialistEmoji)
                    Text(roleTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .help(roleTitle)
                    if message.state == .streaming {
                        HStack(alignment: .center, spacing: 5) {
                            DesktopPulse()
                            Text(isTaskStopping ? "正在停止" : "正在生成")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .modifier(DesktopSoftShimmer(active: true))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(DesktopTheme.paperDeep, in: Capsule())
                        .geometryGroup()

                        if activeTaskToken != nil && !isTaskStopping {
                            Button(action: onToggleSupplement) {
                                HStack(spacing: 4) {
                                    Image(systemName: isSupplementTarget ? "checkmark.circle.fill" : "plus.bubble")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(isSupplementTarget ? "已选补充" : "补充")
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundStyle(isSupplementTarget ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    isSupplementTarget ? DesktopTheme.honeySoft : DesktopTheme.paperDeep.opacity(0.65),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        isSupplementTarget ? DesktopTheme.accent.opacity(0.45) : DesktopTheme.hairline,
                                        lineWidth: 0.75
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                            .help(isSupplementTarget ? "取消选中补充此任务（恢复为发送新问题）" : "选中此任务进行补充，将在下次推理边界消费")
                            .accessibilityIdentifier("supplement-task-\(message.id.uuidString)")

                            Button(action: onStopTask) {
                                HStack(spacing: 4) {
                                    Image(systemName: "stop.fill")
                                        .font(.system(size: 9.5, weight: .bold))
                                    Text("停止")
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundStyle(DesktopTheme.danger)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(DesktopTheme.danger.opacity(0.1), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("仅停止此任务")
                            .accessibilityIdentifier("stop-task-\(message.id.uuidString)")
                        }
                    }
                    Spacer().overlay(alignment: .leading) {
                        if message.state == .streaming, hasVisibleAssistantText, !isTaskStopping {
                            DesktopPacedInlineStatusText(
                                active: true,
                                rawStatus: personaPhrase
                            )
                            .lineLimit(1)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                        }
                    }
                    let isReadingThisMessage = speech.isSpeaking && speech.currentMessageID == message.id
                    if hovering || menuOpen || isReadingThisMessage {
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
                        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.25, dampingFraction: 0.85)) {
                            quotePreviewExpanded.toggle()
                        }
                    }
                } label: {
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
                                .lineLimit(quotePreviewExpanded ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help(isUnavailable ? "原消息已不可用" : "点击定位原消息，未载入时展开预览")
            }
            if !message.reasoning.isEmpty {
                DesktopReasoningCard(reasoning: message.reasoning,
                    thinking: message.state == .streaming && message.text.isEmpty,
                    streaming: message.state == .streaming,
                    autoExpand: settings.autoExpandThinking, defaultExpanded: settings.reasoningExpandedByDefault,
                    font: settings.messageFontFamily.swiftUIFont(size: max(12, settings.messageFontSize - 2)),
                    expanded: Binding(get: { reasoningExpansion[message.id] }, set: { reasoningExpansion[message.id] = $0 }))
            }
            if message.role == .user {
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
                if !orderedBlocks.isEmpty {
                    HStack(alignment: .bottom, spacing: 8) {
                        Spacer(minLength: 40)
                        let isReadingThisMessage = speech.isSpeaking && speech.currentMessageID == message.id
                    if hovering || menuOpen || isReadingThisMessage {
                        actionButtons
                    }
                        VStack(alignment: .trailing, spacing: 10) {
                            ForEach(Array(orderedBlocks.enumerated()), id: \.offset) { _, block in
                                userBlockView(block)
                            }
                        }
                        .frame(maxWidth: min(520, max(300, layoutWidth * 0.74)), alignment: .trailing)
                    }
                }
            } else {
                if !settings.hidesToolCalls,
                   let progress = DesktopTurnToolProgress(
                       tools: message.tools,
                       isStreaming: message.state == .streaming,
                       hasReplyText: hasVisibleAssistantText
                   ) {
                    DesktopTurnToolProgressBar(
                        progress: progress,
                        conversationID: conversationID, messageID: message.id, collaborations: collaborations,
                        expanded: Binding(
                            get: { reasoningExpansion[tool: message.id, "__turn_progress__"] },
                            set: { reasoningExpansion[tool: message.id, "__turn_progress__"] = $0 }
                        )
                    )
                    .equatable()
                }
                ForEach(Array(orderedBlocks.enumerated()), id: \.offset) { blockIndex, block in
                    assistantBlockView(block, blockIndex: blockIndex)
                }
            }
            if !hasVisibleAssistantText, message.state == .streaming, message.role != .user,
               message.images.isEmpty, message.videos.isEmpty, message.audios.isEmpty,
               message.tools.isEmpty || settings.hidesToolCalls {
                DesktopPacedInlineStatusText(
                    active: message.state == .streaming && !isTaskStopping,
                    rawStatus: message.tools.isEmpty ? personaPhrase : "正在使用工具…",
                    fallbackStatus: message.tools.isEmpty ? "正在等待回复…" : "正在使用工具…"
                )
                .lineLimit(1)
                .font(.system(size: 14))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .modifier(DesktopSoftShimmer(active: true))
            }
            if !message.reactions.isEmpty {
                DesktopReactionPillRow(
                    reactions: message.reactions,
                    isUserBubble: message.role == .user,
                    overlappingBubble: message.role == .user && !orderedBlocks.isEmpty,
                    agentDisplayName: assistantDisplayName,
                    agentAvatarEmoji: specialistEmoji,
                    animatedReactionSequences: animatedReactionSequences,
                    onToggleUserReaction: onToggleReaction
                )
                .padding(.top, message.role == .user && !orderedBlocks.isEmpty ? -20 : -4)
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
        .onHover { hovering = $0 }
        .onChange(of: message.text) { copied = false }
        .contextMenu { messageActions }
        .alert("无法朗读", isPresented: Binding(get: { speechError != nil }, set: { if !$0 { speechError = nil } })) {
            Button("好", role: .cancel) { speechError = nil }
        } message: { Text(speechError ?? "") }
    }

    @ViewBuilder
    private func userBlockView(_ block: DesktopMessageDisplayBlock) -> some View {
        switch block {
        case .text(let segment):
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            Text(segment)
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
                .frame(maxWidth: 500, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
        case .images(let images):
            if images.count == 1, let first = images.first {
                DesktopMessageImageView(
                    source: first,
                    maxWidth: min(360, max(220, layoutWidth * 0.56)),
                    maxHeight: 260,
                    alignment: .trailing
                )
            } else if !images.isEmpty {
                DesktopMessageImageGallery(
                    images: images,
                    maxWidth: min(440, max(240, layoutWidth * 0.68)),
                    alignment: .trailing
                )
            }
        case .video(let video):
            DesktopVideoCard(video: video, maxWidth: min(420, max(240, layoutWidth * 0.62)))
        case .audio(let audio):
            DesktopAudioCard(audio: audio, maxWidth: min(380, max(240, layoutWidth * 0.58)))
        case .tool:
            EmptyView()
        }
    }

    @ViewBuilder
    private func assistantBlockView(_ block: DesktopMessageDisplayBlock, blockIndex: Int = 0) -> some View {
        switch block {
        case .text(let segment):
            let textPartIndex = orderedBlocks.prefix(blockIndex).reduce(into: 0) { count, item in
                if case .text = item { count += 1 }
            }
            let bubbles = message.role == .assistant
                ? splitExplicitAssistantBubbles(
                    text: segment,
                    stripIncompleteStreamingTail: message.state == .streaming
                )
                : [segment]
            if bubbles.count > 1 {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(bubbles.enumerated()), id: \.offset) { bubbleIndex, bubbleText in
                        assistantTextBubble(
                            bubbleText,
                            streaming: message.state == .streaming && bubbleIndex == bubbles.count - 1,
                            textPartIndex: textPartIndex,
                            verticalPadding: 12
                        )
                    }
                }
            } else if let single = bubbles.first {
                assistantTextBubble(
                    single,
                    streaming: message.state == .streaming,
                    textPartIndex: textPartIndex,
                    verticalPadding: 13
                )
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
        case .audio(let audio): DesktopAudioCard(audio: audio, maxWidth: min(420, max(240, layoutWidth * 0.65)))
        case .tool: EmptyView()
        }
    }

    private func assistantTextBubble(_ text: String, streaming: Bool, textPartIndex: Int, verticalPadding: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return DesktopMarkdown(
            text: text, fontFamily: settings.messageFontFamily, fontSize: settings.messageFontSize,
            streaming: streaming, maxWidth: max(248, layoutWidth - 36),
            messageID: message.id.uuidString, textPartIndex: textPartIndex, isMessageComplete: message.state == .complete
        )
        .environment(\.desktopCodePinning, codePinning)
        .padding(.horizontal, 18).padding(.vertical, verticalPadding)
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
                        speech.stop()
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
                .help(isReadingThis ? "停止朗读" : "朗读回复")
                .accessibilityLabel(isReadingThis ? "停止朗读" : "朗读回复")
            }
            if !copyText.isEmpty || !message.images.isEmpty {
                Button {
                    if !copyText.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(copyText, forType: .string)
                        copied = true
                    } else if let firstImage = message.images.first {
                        Task { copied = await DesktopRemoteImageCache.shared.copyImageToPasteboard(from: firstImage.url) }
                    }
                } label: {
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

    private var messageActions: some View {
        DesktopMessageActionItems(message: message, speech: speech, mutationsDisabled: mutationsDisabled,
            isPinned: pinnedMessage != nil,
            onTogglePin: {
                if let pin = pinnedMessage { shelf.unpin(pin.id, in: conversationID) }
                else { shelf.pin(messageID: message.id, kind: .message, text: message.plainDisplayText, in: conversationID) }
            },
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

    /// A regenerated reply is a new message ID but the same slot (same variant group): keep its row, so the
    /// version switcher and surrounding layout never get torn down and re-inserted mid-stream.
    var rowIdentity: UUID { variantIDs.first ?? id }
}

/// Per-message thinking-card choice (nil = follow settings), kept outside the row so placeholders don't reset it.
@MainActor @Observable final class DesktopReasoningExpansion {
    private var values: [UUID: Bool] = [:]
    private var tools: Set<String> = []
    subscript(id: UUID) -> Bool? {
        get { values[id] }
        set { values[id] = newValue }
    }
    /// Tool cards start folded; only opened ones are remembered.
    subscript(tool messageID: UUID, toolID: String) -> Bool {
        get { tools.contains("\(messageID)/\(toolID)") }
        set { if newValue { tools.insert("\(messageID)/\(toolID)") } else { tools.remove("\(messageID)/\(toolID)") } }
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
                                DesktopAgentReactionMiniAvatar(size: 16, displayName: agentDisplayName, emoji: agentAvatarEmoji)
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

    var body: some View {
        ZStack {
            Circle()
                .fill(DesktopTheme.honeySoft)
            if let emoji {
                Text(String(emoji.prefix(1)))
                    .font(.system(size: size * 0.65))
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
