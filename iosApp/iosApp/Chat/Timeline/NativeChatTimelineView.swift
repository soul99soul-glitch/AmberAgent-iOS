import SwiftUI
import UIKit
import Shared
import ChatLayout
import Combine

/// Production Chat timeline. The native scroll driver owns normal bottom-follow;
/// SwiftUI takes over only after an explicit driver fallback.
struct NativeChatTimelineView: View {
    #if DEBUG
    private static let contentCoordinateSpace = "NativeChatTimelineView.content"
    static var onTurnStageAnchorFrameForTesting: ((CGRect) -> Void)?
    static var trackedMessageFrameIDsForTesting: Set<String> = []
    static var onTrackedMessageFrameForTesting: ((String, CGRect) -> Void)?
    static var shouldDeferProgressiveHistoryBackfillForTesting: (() -> Bool)?
    #endif

    /// Stage 1 first-screen progressive mount window (~2 screens high) for <40ms initial layout.
    static let initialViewportPageSize = 12
    /// Stage 2 full history page size backfilled seamlessly after first frame commit.
    static let historyPageSize = 60
    var signal: ChatMessageUpdateSignal
    var timelineUpdates: ChatTimelineUpdates? = nil
    var configurationIssue: ChatConfigurationIssue?
    var isGenerationActive: Bool
    var liveTaskTailIDs: Set<String> = []
    var usesIndependentTasks = false
    var activity: ChatTimelineActivity? = nil
    var activitySource: ChatTimelineActivityBox? = nil
    var isLoading: Bool
    var isRecognizingImages: Bool
    var contextCompactState: ChatContextCompactState
    var contextCompactBoundaries: [ChatContextCompactBoundary] = []
    var followGeneration: Bool
    var displaySetting: DisplaySetting
    var generativeUiSetting: GenerativeUiSetting
    var reasoningLevelLabel: String?
    var workspaceStore: IOSWorkspaceStore
    var scrollToBottomTrigger: Int
    var scrollToBottomSource: NativeTimelineBottomIntentSource
    var messageAnchor: ChatMessageAnchor?
    var currentConversationID: String?
    var messagesProvider: () -> [UIMessage]
    var variantInfoProvider: (Int) -> IOSConversationStore.VariantInfo?
    var onAction: (ChatListAction) -> Void
    var onViewportStateChange: (ChatViewportState) -> Void
    var onDismissKeyboard: () -> Void
    var onUnifiedDelegationFollowup: ((String, MacGatewayEndpointRole) -> Void)? = nil
    var onUnifiedDelegationOpenApproval: ((MacGatewayApprovalCardItem) -> Void)? = nil
    var presentsInlineApprovals = true
    var topContentClearance: CGFloat = 0
    var timelineScrollActivity: ChatTimelineScrollActivityState? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.locale) private var locale
    @State private var delegatedTimeline = UnifiedDelegatedTimeline()
    @State private var chunkCallbacks = ChatTimelineChunkCallbacks()
    @State private var scrollMotionBox = ChatTimelineScrollMotionBox()
    @State private var scrollQuietWindow = NativeTimelineScrollQuietWindow()
    @State private var timelineStreamOwner = UUID()
    @State private var viewportStateBox = ChatViewportStateBox()
    @State private var bottomPinState = ChatSizeChangesPinState()
    @State private var scrollPosition = NativeTimelineScrollPositionController()
    @State private var lastScrollToBottomTrigger = 0
    @State private var streamedMessageIDs: Set<String> = []
    @State private var renderStateStore = ChatRenderStateStore()
    @State private var renderStateRevision: UInt64 = 0
    @State private var contentHashCache = ChatRowContentHashCache()
    @State private var fallbackProjectionCache = NativeTimelineProjectionCache()
    private var projectionCache: NativeTimelineProjectionCache { timelineUpdates?.projectionCache ?? fallbackProjectionCache }
    @State private var scrollDriver = NativeTimelineScrollDriver()
    @State private var timelineGrowth = ChatTimelineGrowth()
    @State private var expandedVoiceSummaries: Set<String> = []
    @State private var turnStage: ChatTurnStage?
    @State private var turnStageMetrics = ChatTurnStageMetrics()
    @State private var nativeScrollFallbackReason: NativeTimelineScrollFallbackReason?
    @State private var nativeScrollFallbackShouldReplayBottom = false
    @State private var nativeScrollFallbackReplayToken: UInt64 = 0
    @State private var isNativeScrollSurfaceVisible = false
    private var viewportState: ChatViewportState {
        get { viewportStateBox.value }
        nonmutating set { viewportStateBox.value = newValue }
    }
    private var nativeUserScrollActive: Bool {
        get { scrollMotionBox.nativeUserScrollActive }
        nonmutating set { scrollMotionBox.nativeUserScrollActive = newValue }
    }
    private var nativeTouchStartedWhileFollowing: Bool {
        get { scrollMotionBox.nativeTouchStartedWhileFollowing }
        nonmutating set { scrollMotionBox.nativeTouchStartedWhileFollowing = newValue }
    }
    private var nativeDragPhaseOccurredDuringTouch: Bool {
        get { scrollMotionBox.nativeDragPhaseOccurredDuringTouch }
        nonmutating set { scrollMotionBox.nativeDragPhaseOccurredDuringTouch = newValue }
    }
    private var nativeTouchStartOffsetY: CGFloat? {
        get { scrollMotionBox.nativeTouchStartOffsetY }
        nonmutating set { scrollMotionBox.nativeTouchStartOffsetY = newValue }
    }
    private var nativeStreamingTailVisibility: ChatSwiftUIStreamingTailVisibilityState {
        get { scrollMotionBox.streamingTailVisibility }
        nonmutating set { scrollMotionBox.streamingTailVisibility = newValue }
    }
    @State private var consumedMessageAnchor: ChatMessageAnchor?
    @State private var scheduledMessageAnchor: ChatMessageAnchor?
    @State private var awaitingMessageAnchorLayout = false
    @State private var imageAccessibilityFocusToolCallID: String?
    @State private var highlightedMessageAnchor: ChatMessageAnchor?
    @State private var islandToolHighlight: ChatIslandToolHighlight?
    @State private var islandToolHighlightTask: Task<Void, Never>?
    @State private var historyStartIndex: Int?
    @State private var historyResetRevision: Int?
    @State private var historyPrependRevision: Int?
    @State private var isLoadingOlderPage = false
    @State private var olderPageLoadController = NativeTimelineOlderPageController()
    @State private var activeTailStartBlockIndex: Int?
    @State private var historyRevealAnchor: HistoryRevealAnchor?
    @State private var historyBoundaryIDs: Set<String> = []
    @State private var laidOutHistoryFirstMessageID: String?
    @State private var progressiveBackfill = NativeTimelineProgressiveBackfillController()
    @State private var frontendHintCache = NativeTimelineFrontendHintCache()
    @State private var expandedPhoneToolGroupIDs = ChatPhoneToolGroupExpansionStore.shared.expandedIDs
    @State private var phoneToolGroupToggleHandler = ChatPhoneToolGroupToggleHandler()
    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }
    private var agentName: Bool { IOSChatRenderPreferences.shared.agentName }

    var body: some View {
        let _ = ChatRenderProbe.record("timeline")
        let _ = phoneToolGroupToggleHandler.action = togglePhoneToolGroup
        let _ = timelineUpdates?.attach(
            owner: timelineStreamOwner,
            onComposerFocus: { requestBottom(source: .composerFocus, keyboardToken: nil) },
            consume: consumeTimelineStream
        )
        let messages = timelineUpdates?.structuralMessages ?? messagesProvider()
        let _ = resetConversationCachesIfNeeded(event: signal.event, revision: signal.revision)
        let startIndex = resolvedHistoryStartIndex(messages: messages)
        let pendingStage = pendingTurnStage(messages: messages)
        let effectiveStage = ChatTurnStagePolicy.resets(on: signal.event) ? nil : (pendingStage ?? turnStage)
        let nativeScrollDriverDesired = isNativeScrollDriverDesired
        let layoutHasBottomOwner = !isNativeScrollDriverActive || isGenerationActive || isLoading
            || scrollDriver.isFollowingBottomOrKeyboardFocus
        let preservesRestingHistory = isNativeScrollDriverActive && !isGenerationActive && !isLoading &&
            historyRevealAnchor == nil && scheduledMessageAnchor == nil &&
            (scrollDriver.distanceToBottomNow() ?? 0) > ChatLayout.bottomStickThreshold
        let displaySettingSignature = projectionCache.settings.display(displaySetting, fontScale: fontScale, chatFont: chatFont, agentName: agentName)
        let generativeUiSettingSignature = projectionCache.settings.generative(generativeUiSetting)
        let effectiveStreamedMessageIDs = effectiveStreamedMessageIDsForRender(
            event: signal.event,
            messages: messages
        )
        let renderViewportState = {
            var state = ChatViewportState()
            // Keep the eager timeline's existing Markdown tree while history is visible;
            // pause model publications instead of replacing that tree.
            state.liveRenderingFarFromBottom = false
            return state
        }()
        let projection = projectionCache.projection(
            messages: messages,
            event: signal.event,
            sourceRevision: signal.revision,
            startIndex: startIndex,
            configurationIssue: configurationIssue,
            isGenerationActive: isGenerationActive,
            isLoading: isLoading,
            isRecognizingImages: isRecognizingImages,
            contextCompactState: contextCompactState,
            contextCompactBoundaries: contextCompactBoundaries,
            viewportState: renderViewportState,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            renderStateRevision: renderStateRevision,
            reasoningLevelLabel: reasoningLevelLabel,
            streamedMessageIDs: effectiveStreamedMessageIDs,
            liveTaskTailIDs: liveTaskTailIDs,
            renderStateStore: renderStateStore,
            variantInfoProvider: variantInfoProvider,
            expandedPhoneToolGroupIDs: expandedPhoneToolGroupIDs,
            prependedCount: signal.prependedCount
        ) { [contentHashCache] row, isStreamingLayout in
            isStreamingLayout
                ? contentHashCache.streamingTailLayoutToken(for: row)
                : contentHashCache.contentHash(for: row)
        }
        let showsDelegations = onUnifiedDelegationFollowup != nil || onUnifiedDelegationOpenApproval != nil
        let delegatedID = showsDelegations ? currentConversationID : nil
        let cloud = MacGatewayStore.shared.slot(for: .cloud)
        let readScope = delegatedID.flatMap { MacGatewayDialogueReadScope(store: cloud, conversationId: $0) }
        let delegatedScope = UnifiedDelegatedTimelineScope(conversationId: delegatedID, readScope: readScope,
                                                          locale: locale.identifier)
        let delegatedRows = delegatedTimeline.rows(in: delegatedScope)
        let hiddenThrough = !delegatedRows.isEmpty && startIndex > 0
            ? projectionCache.createdAtDate(for: messages[startIndex - 1]) : nil
        let hasOlderInStorage = timelineUpdates?.hasOlderProvider?() ?? false
        // Index zero can be the start of a SQLite page, not the start of the conversation.
        let pageStart = hasOlderInStorage && startIndex == 0 && !delegatedRows.isEmpty
            ? messages.lazy.compactMap { projectionCache.createdAtDate(for: $0) }.first : nil
        let placement = NativeTimelineDelegatedPlacement(entries: projection.entries, sortedRows: delegatedRows,
                                                        after: hiddenThrough, startingAt: pageStart)
        let inlineApprovalIDs: Set<String> = {
            guard presentsInlineApprovals && !isUnderlyingSheetPresented else { return [] }
            var ids: Set<String> = []
            for entry in projection.entries {
                if let card = entry.crossDeviceCard, card.kind == .approval, card.status == .pending,
                   let requestId = card.payload.requestId {
                    ids.insert(requestId)
                }
            }
            return ids
        }()
        let firstLocalEntryID = placement.leading.isEmpty ? projection.entries.first?.id : nil
        let firstHistoryMessageEntry = projection.entries.first(where: { $0.kind == .message })
        let canLoadEarlier = startIndex > 0 || hasOlderInStorage
        let historyLoadTriggerID = canLoadEarlier ? firstHistoryMessageEntry?.id : nil
        let tracksInitialHistoryPosition = startIndex > max(0, messages.count - Self.historyPageSize)
        let activityAnchorID = activity?.anchorMessageID ?? activitySource?.anchorMessageID
        let hasActivityAnchor = activityAnchorID.map { anchorID in
            projection.entries.reversed().contains { $0.messageId == anchorID }
        } ?? true
        let entryContext = EntryRenderContext(
            turnStageAnchorID: effectiveStage?.anchorMessageID,
            displaySettingSignature: displaySettingSignature,
            generativeUiSettingSignature: generativeUiSettingSignature,
            streamingFrontendHint: streamingFrontendHint(
                in: messages,
                generativeSignature: generativeUiSettingSignature
            ),
            liveRenderingFarFromBottom: false,
            consumedMessageAnchor: consumedMessageAnchor,
            imageAccessibilityFocusToolCallID: imageAccessibilityFocusToolCallID,
            islandToolHighlight: islandToolHighlight,
            highlightedMessageAnchor: highlightedMessageAnchor,
            renderStateStore: renderStateStore,
            chunkCallbacks: chunkCallbacks
        )
        let _ = chunkCallbacks.openLoadedReply = { reply in
            guard !reply.unavailable, let conversationID = currentConversationID,
                  reply.conversationId == conversationID, reply.originLedgerId == "local:\(conversationID)",
                  projectionCache.messageIndex(for: reply.eventId, in: messages) != nil else { return false }
            onAction(.openLocalQuote(conversationID: conversationID, messageID: reply.eventId))
            return true
        }
        let _ = chunkCallbacks.action = onAction
        let _ = chunkCallbacks.boundary = { id, previous, current in
            ChatRenderProbe.record("history-boundary-action", id: id)
            guard id == historyLoadTriggerID else { return }
            if let current {
                olderPageLoadController.recordBoundaryPosition(id: id, relativeTop: current)
            }
            if tracksInitialHistoryPosition, let current {
                progressiveBackfill.viewportAnchor = HistoryRevealAnchor(
                    id: "history-boundary-" + id,
                    position: UnitPoint(x: 0.5, y: current)
                )
            }
            guard let previous, let current,
                  previous < 0, current >= 0,
                  !(historyResetRevision != signal.revision &&
                    (signal.event == .conversationLoaded || signal.event == .conversationSwitched ||
                     signal.event == .branchChanged)),
                  messageAnchor == nil || messageAnchor == consumedMessageAnchor else { return }
            loadEarlierMessages(position: UnitPoint(x: 0.5, y: current), fromScrollBoundary: true)
        }
        let allChunks = projectionCache.chunks(for: projection)
        let activeStartBlock = resolvedActiveTailStartBlockIndex(chunks: allChunks)
        let chunkSplitIndex: Int = {
            for (index, chunk) in allChunks.enumerated() {
                if let block = chunk.blockIndex {
                    if block >= activeStartBlock { return index }
                } else if index > 0 && allChunks[index - 1].blockIndex != nil {
                    return index
                }
            }
            return allChunks.count
        }()
        let historyChunks = chunkSplitIndex > 0 ? Array(allChunks[..<chunkSplitIndex]) : []
        let activeChunks = chunkSplitIndex < allChunks.count ? Array(allChunks[chunkSplitIndex...]) : []
        let historyContainsActivityAnchor = activityAnchorID.map { anchorID in
            historyChunks.contains(where: { $0.messageIDs.contains(anchorID) })
        } ?? false
        let staticHistoryActivity: ChatTimelineActivity? = activity.flatMap { value in
            historyChunks.contains(where: { $0.messageIDs.contains(value.anchorMessageID) }) ? value : nil
        }
        let historySectionMeta = historyChunks.isEmpty
            ? nil
            : makeHistorySectionMeta(
                chunks: historyChunks,
                firstEntryID: firstLocalEntryID,
                historyLoadTriggerID: historyLoadTriggerID,
                display: displaySettingSignature,
                generative: generativeUiSettingSignature,
                turnStageAnchorID: entryContext.turnStageAnchorID,
                historyActivity: staticHistoryActivity,
                placement: placement
            )
        ScrollViewReader { historyScrollProxy in
            ScrollView {
                ZStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 0) {
                        if canLoadEarlier {
                            Button("加载更早的消息") {
                                loadEarlierMessages()
                            }
                            .font(.footnote)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .disabled(historyRevealAnchor != nil || isLoadingOlderPage)
                            .accessibilityIdentifier("chat-load-earlier")
                        }
                        // Only materialize the loaded history window. Its eager height model
                        // keeps the existing live-tail and bottom-follow geometry stable.
                        ForEach(placement.leading, content: delegatedRowView)
                        if let historySectionMeta {
                            let observesHistoryActivity = historyContainsActivityAnchor && activity == nil && activitySource != nil
                            ChatTimelineHistorySectionActivityHost(
                                chunks: historyChunks,
                                orderedMessageIDs: historySectionMeta.orderedMessageIDs,
                                baseSectionSignature: historySectionMeta.signature,
                                tracksSectionInvalidation: historySectionMeta.tracksSectionInvalidation,
                                staticActivity: observesHistoryActivity ? nil : staticHistoryActivity,
                                activitySource: activitySource,
                                observesActivitySource: observesHistoryActivity,
                                firstEntryID: firstLocalEntryID,
                                historyLoadTriggerID: historyLoadTriggerID,
                                tracksInitialHistoryPosition: tracksInitialHistoryPosition,
                                historyBoundaryIDs: historyBoundaryIDs,
                                // A missing anchor routes exclusively to the bottom decoration.
                                hasActivityAnchor: true,
                                contextCompactState: contextCompactState,
                                callbacks: chunkCallbacks,
                                delegatedAfterEntry: historySectionMeta.delegatedAfterEntry,
                                presentationSignatureForChunk: { chunk, resolvedActivity in
                                    chunkPresentationSignature(
                                        chunk,
                                        firstEntryID: firstLocalEntryID,
                                        historyLoadTriggerID: historyLoadTriggerID,
                                        display: displaySettingSignature,
                                        generative: generativeUiSettingSignature,
                                        turnStageAnchorID: entryContext.turnStageAnchorID,
                                        activity: resolvedActivity
                                    )
                                },
                                delegatedRowView: delegatedRowView,
                                entryView: { entryView($0, context: entryContext) }
                            )
                        }
                        ForEach(activeChunks) { chunk in
                            let basePresentationSig = chunkPresentationSignature(
                                chunk,
                                firstEntryID: firstLocalEntryID,
                                historyLoadTriggerID: historyLoadTriggerID,
                                display: displaySettingSignature,
                                generative: generativeUiSettingSignature,
                                turnStageAnchorID: entryContext.turnStageAnchorID,
                                streamingFrontendHint: entryContext.streamingFrontendHint,
                                activity: nil
                            )
                            ChatTimelineActiveChunkHost(
                                chunk: chunk,
                                staticActivity: activity,
                                activitySource: activitySource,
                                hasActivityAnchor: hasActivityAnchor,
                                basePresentationSignature: basePresentationSig,
                                firstEntryID: firstLocalEntryID,
                                historyLoadTriggerID: historyLoadTriggerID,
                                tracksInitialHistoryPosition: tracksInitialHistoryPosition,
                                historyBoundaryIDs: historyBoundaryIDs,
                                contextCompactState: contextCompactState,
                                callbacks: chunkCallbacks,
                                delegatedAfterEntry: placement.rows(in: chunk),
                                delegatedRowView: delegatedRowView,
                                entryView: { entryView($0, context: entryContext) }
                            )
                        }
                    }
                    .coordinateSpace(.named(ChatTurnStage.coordinateSpace))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        turnStageMetrics.naturalStackHeight = $0
                    }
                    .scrollTargetLayout()
                    ChatTurnStageFloor(anchorTopY: effectiveStage?.anchorTopY, topClearance: topContentClearance)
                }
                .padding(.horizontal, ChatLayout.timelineHorizontalInset)
                .padding(.top, ChatTurnStagePolicy.contentTopPadding)
                #if DEBUG
                .background {
                    if ChatTopBarLayout.onTimelineContentInsetForTesting != nil {
                        Color.clear.onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named(Self.contentCoordinateSpace)).minY
                        } action: {
                            ChatTopBarLayout.onTimelineContentInsetForTesting?($0)
                        }
                    }
                }
                #endif
                .padding(.top, topContentClearance)
                #if DEBUG
                .coordinateSpace(name: Self.contentCoordinateSpace)
                #endif
                // 底部留白收窄：原先 28 与底锚点 bottomRestGap(26) 叠加达到 54pt，
                // 气泡悬在半空。这里与锚点合计约 22pt，贴近输入框上方但有呼吸感。
                .padding(.bottom, ChatTurnStagePolicy.contentBottomPadding)
                .environment(\.chatPhoneToolGroupToggle, phoneToolGroupToggleHandler)
                .environment(\.chatTimelineGrowth, timelineGrowth)
                .environment(\.chatLocalReplyNavigation, chunkCallbacks)
                .environment(workspaceStore)
                .onPreferenceChange(ExpandedVoiceSummariesKey.self) { ids in
                    if expandedVoiceSummaries != ids { expandedVoiceSummaries = ids }
                }
                .modifier(ChatTimelineGrowthModifier(growth: timelineGrowth))
                .onGeometryChange(for: String?.self) { _ in
                    firstHistoryMessageEntry?.messageId
                } action: { firstMessageID in
                    laidOutHistoryFirstMessageID = firstMessageID
                    restoreHistoryRevealAnchorIfReady(using: historyScrollProxy)
                    scrollToMessageAnchorIfAvailable(using: historyScrollProxy)
                }
                .background {
                    NativeTimelineScrollViewResolver(
                        onResolve: { scrollView in
                            guard nativeScrollDriverDesired else { return }
                            handleNativeScrollViewResolved(scrollView, proxy: historyScrollProxy)
                        },
                        onMetricsChanged: {
                            guard isNativeScrollDriverActive else { return }
                            scrollDriver.handleLayoutMetricsChanged()
                        },
                        onDismissKeyboard: handleTimelineTapToDismiss
                    )
                }
            }
            .modifier(ChatSizeChangesPinModifier(
                // 保持与 followGeneration 一致的稳定结构分支：动态设置/清除 messageAnchor
                // 不得翻转条件分支，否则 SwiftUI 会销毁并重建整个 ScrollView 与已挂载流式块，
                // 破坏块身份并在重新挂载时把视口拉回底部。
                preservesScrollIdentity: followGeneration,
                // 流式贴底与底部键盘高度变化时把底部锚点交给 SwiftUI 自身的 .sizeChanges；
                // 用户上滑进入历史阅读态时关闭，防止键盘弹起/收起把历史位置强行拉回底部。
                enabled: layoutHasBottomOwner && effectiveStage?.pushingRevision == nil,
                pinState: bottomPinState
            ))
            .nativeTimelineScrollPosition(scrollPosition)
            .transaction { transaction in
                if preservesRestingHistory { transaction.scrollContentOffsetAdjustmentBehavior = .disabled }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollIndicators(.hidden)
            .overlay(alignment: .top) {
                if delegatedRows.isEmpty, projection.entries.contains(where: { $0.kind == .emptyState }) {
                    // The welcome decoration has no message to follow when the composer grows.
                    ViewThatFits(in: .vertical) {
                        ChatEmptyState()
                        Color.clear
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12 + topContentClearance)
                    .allowsHitTesting(false)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .contentShape(Rectangle())
            .onScrollPhaseChange { oldPhase, phase in
                if oldPhase == .idle && phase != .idle {
                    ChatRenderProbe.record("scroll:start")
                    ChatRenderProbe.beginScene("scroll", ttlSeconds: 5.0)
                } else if phase != .idle {
                    ChatRenderProbe.touchScene("scroll", ttlSeconds: 5.0)
                }
                ChatRenderProbe.record(Self.scrollPhaseProbeScope(phase))
                defer {
                    if oldPhase != .idle && phase == .idle,
                       ChatRenderProbe.endScene("scroll", spanKey: "ms:scroll-span", cpuKey: "ms:scroll-cpu") {
                        ChatRenderProbe.record("scroll:end")
                    }
                }
                ChatRenderProbe.measureUs("us:scroll-phase") {
                    defer { updateGrowthFollowState() }
                    switch phase {
                    case .tracking, .interacting, .decelerating:
                        scrollMotionBox.isScrolling = true
                        timelineScrollActivity?.setScrolling(true)
                    case .idle:
                        scrollMotionBox.isScrolling = false
                        timelineScrollActivity?.setScrolling(false)
                    case .animating:
                        break
                    @unknown default:
                        break
                    }
                    if phase == .tracking || phase == .interacting { timelineGrowth.setEnabled(false) }
                    guard isNativeScrollDriverActive else {
                        handleNativeFallbackScrollPhase(phase)
                        if phase == .idle { flushDeferredStreamingTailIfNeeded() }
                        return
                    }
                    switch phase {
                    case .tracking, .interacting:
                        guard Self.shouldBeginNativeUserDrag(
                            phase: phase,
                            isUIKitUserInteracting: scrollDriver.isUIKitUserInteracting
                        ) else { return }
                        if turnStage?.pushingRevision != nil { turnStage?.pushingRevision = nil }
                        if !nativeUserScrollActive {
                            // 新触摸开始：重置「本次触摸内是否出现过拖拽」。只在此处
                            // 重置（interacting 会在一次拖拽中反复触发，不能在分支里
                            // 无条件清零），否则首次真实拖拽后轻点恢复永久失效。
                            nativeDragPhaseOccurredDuringTouch = false
                            nativeTouchStartOffsetY = scrollDriver.verticalOffsetNow
                        }
                        if phase == .interacting {
                            // SwiftUI 把「移动已开始的主动拖拽」归入 interacting；
                            // tracking 只是手指落下。轻点（tracking→idle）与拖拽
                            // （tracking→interacting→…→idle）由此区分。
                            nativeDragPhaseOccurredDuringTouch = true
                        }
                        nativeUserScrollActive = true
                        nativeTouchStartedWhileFollowing = scrollDriver.isFollowingBottomOrKeyboardFocus ||
                            (!viewportState.followPaused && viewportState.isAtBottom)
                        scrollDriver.submit(.userDragBegan)
                    case .idle:
                        let endedUserScroll = nativeUserScrollActive
                        nativeUserScrollActive = false
                        // 轻点（从未进入拖拽相位）不该终止跟随：按下期间快速增长可能把
                        // 距底推过恢复阈值，但用户从未表达离开意图——恢复原跟随语义。
                        let accidentalTapRestore = endedUserScroll && followGeneration && Self
                            .shouldRestoreFollowAfterAccidentalTap(
                                wasFollowingAtTouchDown: nativeTouchStartedWhileFollowing,
                                dragPhaseOccurred: nativeDragPhaseOccurredDuringTouch,
                                generationActive: isGenerationActive || isLoading
                            )
                        if accidentalTapRestore {
                            scrollDriver.submit(.userDragEnded(isAtBottom: true))
                            resumeNativeBottomFollowAfterUserReturn()
                        } else if endedUserScroll {
                            let returnedToBottom = NativeTimelineScrollReturnPolicy.returnedToBottom(
                                liveDistanceToBottom: scrollDriver.distanceToBottomNow(),
                                cachedNearBottom: viewportState.isAtBottom,
                                threshold: ChatLayout.nearBottomResumeThreshold,
                                draggedAwayFromBottom: nativeUserDraggedAwayFromBottom
                            )
                            scrollDriver.submit(.userDragEnded(isAtBottom: returnedToBottom))
                            if returnedToBottom {
                                resumeNativeBottomFollowAfterUserReturn()
                            }
                        }
                        flushDeferredStreamingTailIfNeeded()
                    case .animating:
                        break
                    case .decelerating:
                        // 甩向底部的惯性不等静止再判定：快速生成时底部在跑，静止时
                        // 往往已移出恢复窗口（用户被迫甩第二次）。释放瞬间用 pan 速度
                        // 预测落点，命中容差即磁吸接管。Reduce Motion 下不插入程序
                        // 缓动：让自然减速走完，由 .idle 相位的 returnedToBottom 判定
                        // 收口（该路径无动画）。
                        if !reduceMotion {
                            scrollDriver.attemptMagneticBottomSnapAfterDragRelease()
                        }
                    @unknown default:
                        break
                    }
                }
            }
            .onScrollGeometryChange(for: QuantizedScrollGeometry.self) { geo in
                QuantizedScrollGeometry(
                    distanceToBottom: max(0, geo.contentSize.height - geo.visibleRect.maxY),
                    visibleHeight: max(1, geo.visibleRect.height),
                    contentHeight: geo.contentSize.height,
                    topInset: geo.contentInsets.top,
                    bottomInset: geo.contentInsets.bottom
                )
            } action: { previousQuantized, quantized in
                ChatRenderProbe.record("scroll-geometry")
                if nativeUserScrollActive {
                    ChatRenderProbe.touchScene("scroll", ttlSeconds: 5.0)
                }
                ChatRenderProbe.measureUs("us:scroll-geometry") {
                    let previousGeometry = previousQuantized.representativeGeometry
                    let geometry = quantized.representativeGeometry
                    let wasAtBottom = viewportState.isAtBottom && !viewportState.followPaused
                    let viewportDimensionsChanged = previousQuantized.visibleHeightBucket != quantized.visibleHeightBucket ||
                        previousQuantized.topInsetBucket != quantized.topInsetBucket ||
                        previousQuantized.bottomInsetBucket != quantized.bottomInsetBucket
                    if isNativeScrollDriverActive && viewportDimensionsChanged {
                        scrollDriver.handleLayoutMetricsChanged()
                    }
                    let effectiveDistanceToBottom: CGFloat = {
                        guard isNativeScrollDriverActive,
                              viewportDimensionsChanged,
                              let liveDistance = scrollDriver.distanceToBottomNow() else {
                            return geometry.distanceToBottom
                        }
                        return liveDistance
                    }()
                    let rawViewportState = NativeStaticTimelineViewportPolicy.state(
                        distanceToBottom: effectiveDistanceToBottom,
                        visibleHeight: geometry.visibleHeight,
                        contentHeight: geometry.contentHeight,
                        hasMessages: !messages.isEmpty || !delegatedRows.isEmpty,
                        userInteracting: nativeUserScrollActive,
                        driverPausedForUser: isNativeScrollDriverActive && scrollDriver.isPausedForUser
                    )
                    let nextViewportState = rawViewportState
                    let viewportChanged = nextViewportState != viewportState
                    let distanceBandChanged = previousQuantized.distanceBand != quantized.distanceBand
                    publishViewportState(nextViewportState)
                    // Actual visibility and signal changes have their own update paths.
                    // Pixel-by-pixel bottom tracking must not bridge/copy all messages.
                    if Self.shouldSyncMessagesOnScrollGeometryChange(
                        viewportChanged: viewportChanged,
                        driverPausedForUser: scrollDriver.isPausedForUser,
                        isMeasuredNearBottom: isNativeMeasuredNearBottom(geometry)
                    ) {
                        if distanceBandChanged && !nextViewportState.isAtBottom {
                            // Cross-band scroll sweep (including programmatic offset sweeps):
                            // defer tail unfreeze until the scroll settles for the quiet window
                            // so rapid back-and-forth sweeps do not hitch mid-scroll.
                            scrollQuietWindow.recordBandSweep {
                                flushQuietWindowUnfreeze()
                            }
                        } else if distanceBandChanged && scrollQuietWindow.isInQuietWindow {
                            scrollQuietWindow.recordBandSweep {
                                flushQuietWindowUnfreeze()
                            }
                            let latestMessages = messagesProvider()
                            resumeNativeBottomFollowFromGeometryIfNeeded(geometry: geometry,
                                viewportState: nextViewportState, messages: latestMessages)
                        } else {
                            let latestMessages = messagesProvider()
                            unfreezeVisibleLiveTailIfNeeded(messages: latestMessages, viewportState: nextViewportState)
                            resumeNativeBottomFollowFromGeometryIfNeeded(geometry: geometry,
                                viewportState: nextViewportState, messages: latestMessages)
                        }
                    } else if distanceBandChanged {
                        scrollQuietWindow.markBandSweepTimestamp()
                    }
                    reanchorAfterViewportShrinkIfNeeded(
                        previous: previousGeometry,
                        current: geometry,
                        wasAtBottom: wasAtBottom
                    )
                }
            }
            .onAppear {
                isNativeScrollSurfaceVisible = true
                timelineUpdates?.setInlineApprovalRequestIDs(inlineApprovalIDs, owner: timelineStreamOwner)
                if let pendingStage { turnStage = pendingStage }
                updateGrowthFollowState()
                historyStartIndex = startIndex
                historyResetRevision = signal.revision
                activeTailStartBlockIndex = activeStartBlock
                // 重新进入页面时清除上一次的 fallback 粘连，给原生滚动 driver 一次重试机会。
                nativeScrollFallbackReason = nil
                updateRendererMemory(event: signal.event, messages: messages)
                consumeExternalScrollToBottomTriggerIfNeeded()
                scrollToMessageAnchorIfAvailable(using: historyScrollProxy)
                scheduleProgressiveHistoryBackfillIfNeeded(messages: messages, revision: signal.revision)
            }
            .onChange(of: placement.approvalIDs, initial: true) { _, ids in
                timelineUpdates?.setPlacedDelegatedApprovalIDs(ids, owner: timelineStreamOwner)
            }
            .onChange(of: inlineApprovalIDs) { _, ids in
                timelineUpdates?.setInlineApprovalRequestIDs(ids, owner: timelineStreamOwner)
            }
            .modifier(ScopedCloudDialoguePolling(store: cloud, scope: readScope, history: delegatedTimeline.history))
            .task(id: delegatedScope) { await delegatedTimeline.observe(delegatedScope, store: .shared) }
            .task(id: turnStage?.pushingRevision) {
                guard let revision = turnStage?.pushingRevision else { return }
                do { try await Task.sleep(for: ChatTurnStage.pushSettleDelay) } catch { return }
                guard turnStage?.pushingRevision == revision else { return }
                turnStage?.pushingRevision = nil
                updateGrowthFollowState()
            }
            .task(id: highlightedMessageAnchor) {
                guard highlightedMessageAnchor != nil else { return }
                do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
                highlightedMessageAnchor = nil
            }
            .onDisappear {
                progressiveBackfill.cancel()
                progressiveBackfill.viewportAnchor = nil
                olderPageLoadController.cancel()
                isLoadingOlderPage = false
                highlightedMessageAnchor = nil
                isNativeScrollSurfaceVisible = false
                scrollMotionBox.reset()
                scrollQuietWindow.reset()
                timelineScrollActivity?.setScrolling(false)
                timelineGrowth.reset()
                timelineUpdates?.detach(owner: timelineStreamOwner)
                chunkCallbacks.boundary = { _, _, _ in }
                chunkCallbacks.action = { _ in }
                historyRevealAnchor = nil
                awaitingMessageAnchorLayout = false
                nativeUserScrollActive = false
                scrollDriver.invalidate()
                islandToolHighlightTask?.cancel()
                islandToolHighlightTask = nil
                islandToolHighlight = nil
            }
            .onChange(of: followGeneration) { _, enabled in
                scrollDriver.setAutomaticFollowEnabled(enabled)
                updateGrowthFollowState()
            }
            .onChange(of: reduceMotion) { _, _ in updateGrowthFollowState() }
            .onChange(of: signal) { _, newSignal in
                if let deferred = scrollMotionBox.deferredTail, deferred.signal.revision <= newSignal.revision {
                    scrollMotionBox.clearDeferredTail()
                }
                if let pendingStage {
                    turnStage = pendingStage
                    updateGrowthFollowState()
                }
                let latestMessages = messagesProvider()
                if ChatTurnStagePolicy.resets(on: newSignal.event) {
                    progressiveBackfill.cancel()
                    olderPageLoadController.cancel()
                    isLoadingOlderPage = false
                    turnStage = nil
                    historyRevealAnchor = nil
                    historyBoundaryIDs.removeAll()
                    historyStartIndex = startIndex
                    historyPrependRevision = nil
                    activeTailStartBlockIndex = activeStartBlock
                    historyResetRevision = newSignal.revision
                    updateGrowthFollowState()
                    scheduleProgressiveHistoryBackfillIfNeeded(messages: latestMessages, revision: newSignal.revision)
                } else if newSignal.event == .historyPrepended, newSignal.prependedCount > 0 {
                    historyStartIndex = max(0, newSignal.prependedCount - Self.historyPageSize)
                    historyPrependRevision = newSignal.revision
                    activeTailStartBlockIndex = activeStartBlock
                }
                if activeTailStartBlockIndex != activeStartBlock {
                    activeTailStartBlockIndex = activeStartBlock
                }
                updateRendererMemory(event: newSignal.event, messages: latestMessages)
                submitNativeScrollIntent(for: newSignal.event, lagAllowance: newSignal.lagAllowance,
                                         startsTurnStage: pendingStage != nil)
                scrollToMessageAnchorIfAvailable(using: historyScrollProxy)
            }
            .onChange(of: messageAnchor) { _, newAnchor in
                if newAnchor == nil {
                    awaitingMessageAnchorLayout = false
                }
                scrollToMessageAnchorIfAvailable(using: historyScrollProxy)
            }
            .onChange(of: expandedPhoneToolGroupIDs) { _, _ in
                // A pending anchor into a just-expanded phone-step group can now land.
                scrollToMessageAnchorIfAvailable(using: historyScrollProxy)
            }
            .onChange(of: scrollToBottomTrigger) { _, trigger in
                consumeExternalScrollToBottomTriggerIfNeeded(trigger)
            }
            .onChange(of: nativeScrollFallbackReason) { _, reason in
                guard reason != nil else { return }
                turnStage = nil
                if scheduledMessageAnchor != nil {
                    nativeScrollFallbackShouldReplayBottom = false
                    return
                }
                if scrollToMessageAnchorIfAvailable(using: historyScrollProxy) {
                    nativeScrollFallbackShouldReplayBottom = false
                    return
                }
                guard nativeScrollFallbackShouldReplayBottom else { return }
                let replayToken = nativeScrollFallbackReplayToken
                nativeScrollFallbackShouldReplayBottom = false
                Task { @MainActor in
                    await Task.yield()
                    guard replayToken == nativeScrollFallbackReplayToken,
                          !nativeUserScrollActive else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scrollPosition.scrollTo(id: ChatLayout.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func pendingTurnStage(messages: [UIMessage]) -> ChatTurnStage? {
        guard signal.event == .userMessageAppended, let lastUser = messages.last(where: { $0.role == .user }) else {
            return nil
        }
        let id = ChatMessageProjector.messageId(for: lastUser)
        // A first send can mount a fresh native scroll view before its resolver attaches.
        guard ChatTurnStagePolicy.shouldActivate(
            event: signal.event, lastUserMessageID: id, currentAnchorID: turnStage?.anchorMessageID,
            wasArmed: ChatUserSendEntranceGate.wasArmedRecently("local-user:\(id)"),
            isGenerationActive: isGenerationActive, nativeDriverActive: nativeScrollFallbackReason == nil
        ) else { return nil }
        return ChatTurnStage(anchorMessageID: id,
                             anchorTopY: ChatTurnStagePolicy.provisionalAnchorTop(naturalStackHeight: turnStageMetrics.naturalStackHeight),
                             pushingRevision: signal.revision)
    }

    private var isNativeScrollDriverActive: Bool {
        isNativeScrollDriverDesired && scrollDriver.isAttached
    }

    private func resolvedHistoryStartIndex(messages: [UIMessage]) -> Int {
        let initialTailStart = max(0, messages.count - Self.initialViewportPageSize)
        // body evaluates the new messages before onChange commits the reset. Never
        // render the previous window (often 0 from the empty page) for that first frame.
        if historyResetRevision != signal.revision,
           signal.event == .conversationLoaded || signal.event == .conversationSwitched ||
            signal.event == .branchChanged {
            return initialTailStart
        }
        if historyPrependRevision != signal.revision,
           signal.event == .historyPrepended,
           signal.prependedCount > 0 {
            return max(0, signal.prependedCount - Self.historyPageSize)
        }
        return min(historyStartIndex ?? initialTailStart, initialTailStart)
    }

    private func scheduleProgressiveHistoryBackfillIfNeeded(messages: [UIMessage], revision: Int) {
        let currentStart = resolvedHistoryStartIndex(messages: messages)
        let targetStart = max(0, messages.count - Self.historyPageSize)
        guard currentStart > targetStart else {
            progressiveBackfill.cancel()
            return
        }
        let snapshotSlice = UncheckedTimelineSendableBox(Array(messages[targetStart..<currentStart]))
        let baseIndex = targetStart
        progressiveBackfill.schedule(revision: revision) { [projectionCache] in
            // Let Stage 1 (12 messages) commit its first frame cleanly before backfilling.
            await Task.yield()
            do {
                try await Task.sleep(for: .milliseconds(35))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let prewarmedBox = await Task.detached(priority: .utility) { () -> UncheckedTimelineSendableBox<[(ObjectIdentifier, NativeTimelineMessageFacts)]> in
                let slice = snapshotSlice.value
                var results: [(ObjectIdentifier, NativeTimelineMessageFacts)] = []
                results.reserveCapacity(slice.count)
                for (offset, msg) in slice.enumerated() {
                    if Task.isCancelled { return UncheckedTimelineSendableBox([]) }
                    let identity = ChatMessageContentIdentity(msg, index: baseIndex + offset)
                    let displayTexts = IOSSubAgentOutputProjection.displayTexts(in: msg)
                    let facts = NativeTimelineMessageFacts(
                        message: msg,
                        identity: identity,
                        displayTexts: displayTexts
                    )
                    results.append((ObjectIdentifier(msg), facts))
                }
                return UncheckedTimelineSendableBox(results)
            }.value
            let prewarmed = prewarmedBox.value
            guard !Task.isCancelled else { return }
            // Preserve the current history position once the user settles the scroll view.
            while shouldDeferProgressiveHistoryBackfill {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled,
                  isNativeScrollSurfaceVisible,
                  historyResetRevision == revision,
                  historyRevealAnchor == nil,
                  scheduledMessageAnchor == nil,
                  !awaitingMessageAnchorLayout else { return }
            let liveMessages = messagesProvider()
            let liveStart = resolvedHistoryStartIndex(messages: liveMessages)
            let liveTargetStart = max(0, liveMessages.count - Self.historyPageSize)
            guard liveStart > liveTargetStart else { return }
            let keepBottomAnchored = viewportState.isAtBottom && !viewportState.followPaused
            if !keepBottomAnchored,
               let firstEntry = projectionCache.latestProjectionEntries().first(where: { $0.kind == .message }) {
                guard let anchor = progressiveBackfill.viewportAnchor,
                      anchor.id == "history-boundary-" + firstEntry.id else { return }
                historyBoundaryIDs.insert(firstEntry.id)
                historyRevealAnchor = anchor
            }
            if !prewarmed.isEmpty {
                projectionCache.installPrewarmedFacts(prewarmed, messages: liveMessages, windowStart: liveTargetStart)
            }
            projectionCache.prepareDisplayTexts(messages: liveMessages, from: liveTargetStart, through: liveStart)
            historyStartIndex = liveTargetStart
            if keepBottomAnchored, isNativeScrollDriverActive, effectiveStageIsNil {
                scrollDriver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
                if followGeneration, shouldSettleNativeScrollAfterAttach {
                    scrollDriver.submit(.generationTerminated)
                }
            }
        }
    }

    private var shouldDeferProgressiveHistoryBackfill: Bool {
        #if DEBUG
        if Self.shouldDeferProgressiveHistoryBackfillForTesting?() == true { return true }
        #endif
        return nativeUserScrollActive || scrollMotionBox.isScrolling || scrollDriver.isUIKitUserInteracting
    }

    private var effectiveStageIsNil: Bool {
        turnStage == nil
    }

    private func resolvedActiveTailStartBlockIndex(chunks: [NativeTimelineChunk]) -> Int {
        let tailBlock = chunks.last(where: { $0.blockIndex != nil })?.blockIndex ?? 0
        if historyResetRevision != signal.revision,
           signal.event == .conversationLoaded || signal.event == .conversationSwitched ||
            signal.event == .branchChanged {
            return tailBlock
        }
        if historyPrependRevision != signal.revision,
           signal.event == .historyPrepended {
            return tailBlock
        }
        let current = activeTailStartBlockIndex ?? tailBlock
        // Moving an active block into the history section reparents its rows. Keep the
        // preceding two blocks across settle and never migrate on a completion frame.
        guard tailBlock - current > 2, viewportState.isAtBottom, !viewportState.followPaused,
              !nativeUserScrollActive, !scrollMotionBox.isScrolling, historyRevealAnchor == nil,
              signal.event == .toolCallStarted || signal.event == .toolResultAppended ||
                signal.event == .userMessageAppended else { return current }
        var boundary = tailBlock - 2
        for chunk in chunks {
            guard let block = chunk.blockIndex, block >= current, block < boundary else { continue }
            if !liveTaskTailIDs.isDisjoint(with: chunk.messageIDs) ||
                chunk.entries.contains(where: { $0.isStreaming || $0.isTaskLive }) {
                boundary = block
            }
        }
        return boundary
    }

    private struct HistorySectionMeta {
        let orderedMessageIDs: [String]
        let signature: Int
        let tracksSectionInvalidation: Bool
        let delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]]
    }

    private func makeHistorySectionMeta(
        chunks: [NativeTimelineChunk],
        firstEntryID: String?,
        historyLoadTriggerID: String?,
        display: Int,
        generative: Int,
        turnStageAnchorID: String?,
        historyActivity: ChatTimelineActivity?,
        placement: NativeTimelineDelegatedPlacement
    ) -> HistorySectionMeta {
        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(chunks.count * 10)
        var observesGen = false
        var observesIndep = false
        var hasResultCard = false
        var delegatedAfterEntry: [String: [UnifiedDelegatedTimelineRow]] = [:]
        var hasConfigIssue = false
        var hasLiveContextMarker = false
        var hash = Hasher()
        hash.combine(display)
        hash.combine(generative)
        hash.combine(reasoningLevelLabel)
        hash.combine(reduceMotion)
        hash.combine(ObjectIdentifier(workspaceStore))
        hash.combine(chunks.count)

        let highlightID = highlightedMessageAnchor?.conversationID == currentConversationID
            ? highlightedMessageAnchor?.messageID : nil
        let islandID = islandToolHighlight?.messageID
        let consumedID = consumedMessageAnchor?.messageID
        var containsTurnStage = false
        var containsHighlight = false
        var containsIsland = false
        var containsConsumed = false

        for chunk in chunks {
            hash.combine(chunk.id)
            hash.combine(chunk.signature)
            if !expandedVoiceSummaries.isEmpty {
                for entry in chunk.entries {
                    if let card = entry.voiceCallCard, expandedVoiceSummaries.contains(card.callId) {
                        hash.combine(entry.id)
                    }
                }
            }
            orderedIDs.append(contentsOf: chunk.orderedMessageIDs)
            if chunk.observesGenerationState { observesGen = true }
            if chunk.observesIndependentTaskMode { observesIndep = true }
            if chunk.hasResultCrossDeviceCard { hasResultCard = true }
            if let turnStageAnchorID, chunk.messageIDs.contains(turnStageAnchorID) { containsTurnStage = true }
            if let highlightID, chunk.messageIDs.contains(highlightID) { containsHighlight = true }
            if let islandID, chunk.messageIDs.contains(islandID) { containsIsland = true }
            if let consumedID, chunk.messageIDs.contains(consumedID) { containsConsumed = true }
            if chunk.blockIndex == nil {
                for entry in chunk.entries {
                    if case .configurationIssue = entry.kind { hasConfigIssue = true }
                    if entry.kind == .contextMarker, entry.compactState == nil { hasLiveContextMarker = true }
                }
            }
            if !placement.afterEntry.isEmpty {
                for entry in chunk.entries {
                    if let rows = placement.afterEntry[entry.id] {
                        delegatedAfterEntry[entry.id] = rows
                        hash.combine(entry.id)
                        hash.combine(rows.count)
                        for row in rows {
                            orderedIDs.append(row.id)
                            ChatTimelineChunkView<EmptyView, EmptyView>.hashDelegatedRow(row, into: &hash)
                        }
                    }
                }
            }
        }
        _ = hasResultCard
        hash.combine(isGenerationActive && observesGen)
        hash.combine(usesIndependentTasks && observesIndep)
        hash.combine(firstEntryID)
        hash.combine(historyLoadTriggerID)
        if !historyBoundaryIDs.isEmpty {
            for chunk in chunks {
                for entry in chunk.entries where historyBoundaryIDs.contains(entry.id) {
                    hash.combine(entry.id)
                }
            }
        }
        if containsTurnStage { hash.combine(turnStageAnchorID) }
        if containsHighlight { hash.combine(highlightID) }
        if containsIsland {
            hash.combine(islandID)
            hash.combine(islandToolHighlight?.toolCallID)
            hash.combine(islandToolHighlight?.requestToken)
        }
        if containsConsumed {
            hash.combine(consumedID)
            hash.combine(imageAccessibilityFocusToolCallID)
        }
        if let historyActivity {
            hash.combine(historyActivity.taskSlot?.currentRoundAssistantMessageId)
        }
        if hasConfigIssue {
            hash.combine(configurationIssue?.title)
            hash.combine(configurationIssue?.message)
        }
        if hasLiveContextMarker {
            hash.combine(String(describing: contextCompactState.status))
            hash.combine(contextCompactState.summary)
            hash.combine(contextCompactState.updatedAt)
            hash.combine(contextCompactState.customCompletedTitle)
        }
        return HistorySectionMeta(
            orderedMessageIDs: orderedIDs,
            signature: hash.finalize(),
            tracksSectionInvalidation: true,
            delegatedAfterEntry: delegatedAfterEntry
        )
    }

    private static func scrollPhaseProbeScope(_ phase: ScrollPhase) -> String {
        switch phase {
        case .idle: "scroll:phase-idle"
        case .tracking: "scroll:phase-tracking"
        case .interacting: "scroll:phase-interacting"
        case .decelerating: "scroll:phase-decelerating"
        case .animating: "scroll:phase-animating"
        @unknown default: "scroll:phase-unknown"
        }
    }

    private func loadEarlierMessages(position: UnitPoint = .top, fromScrollBoundary: Bool = false) {
        progressiveBackfill.cancel()
        guard historyRevealAnchor == nil, !isLoadingOlderPage else { return }
        let messages = messagesProvider()
        let startIndex = resolvedHistoryStartIndex(messages: messages)
        if startIndex > 0 {
            ChatRenderProbe.record("scroll:load-earlier")
            ChatRenderProbe.measureUs("us:scroll-load-earlier") {
                let nextStart = max(0, startIndex - Self.historyPageSize)
                projectionCache.prepareDisplayTexts(messages: messages, from: nextStart, through: startIndex)
                guard let firstVisible = messages.dropFirst(startIndex).first(where: ChatMessageProjector.isVisibleInTimeline) else {
                    historyStartIndex = nextStart
                    return
                }
                let anchorID = "message-\(ChatMessageProjector.messageId(for: firstVisible))"
                historyBoundaryIDs.insert(anchorID)
                historyRevealAnchor = HistoryRevealAnchor(
                    id: "history-boundary-" + anchorID,
                    position: position
                )
                scrollDriver.submit(.userDragBegan)
                nativeScrollFallbackReplayToken &+= 1
                nativeScrollFallbackShouldReplayBottom = false
                var paused = viewportState
                paused.isAtBottom = false
                paused.followPaused = true
                paused.showScrollToBottom = true
                publishViewportState(paused)
                historyStartIndex = nextStart
            }
            return
        }

        // Hot-window front reached (`startIndex == 0`): fetch one older page from SQLite.
        // Single-flight at the top; once `hasOlder` turns false, never re-triggers (§5 Track B1).
        guard timelineUpdates?.hasOlderProvider?() == true,
              let loadOlderHandler = timelineUpdates?.loadOlderPageHandler else {
            return
        }
        ChatRenderProbe.record("scroll:load-earlier-sqlite")
        let firstVisible = messages.first(where: ChatMessageProjector.isVisibleInTimeline)
        let anchorMessageID = firstVisible.map(ChatMessageProjector.messageId(for:))
        let anchorID = anchorMessageID.map { "message-\($0)" }
        let requestConversationID = currentConversationID
        let requestResetRevision = historyResetRevision
        if let anchorID {
            historyBoundaryIDs.insert(anchorID)
        }
        scrollDriver.submit(.userDragBegan)
        nativeScrollFallbackReplayToken &+= 1
        nativeScrollFallbackShouldReplayBottom = false
        var paused = viewportState
        paused.isAtBottom = false
        paused.followPaused = true
        paused.showScrollToBottom = true
        publishViewportState(paused)
        isLoadingOlderPage = true

        olderPageLoadController.start {
            let prepended = await loadOlderHandler()
            isLoadingOlderPage = false
            guard !Task.isCancelled,
                  isNativeScrollSurfaceVisible,
                  currentConversationID == requestConversationID,
                  historyResetRevision == requestResetRevision,
                  prepended > 0 else {
                return
            }
            let nextStart = max(0, prepended - Self.historyPageSize)
            let updatedMessages = messagesProvider()
            let newFirstVisibleID = updatedMessages
                .dropFirst(nextStart)
                .first(where: ChatMessageProjector.isVisibleInTimeline)
                .map(ChatMessageProjector.messageId(for:))
            if let anchorID, let anchorMessageID, newFirstVisibleID != anchorMessageID {
                let resolvedPosition: UnitPoint
                if fromScrollBoundary,
                   let liveY = olderPageLoadController.latestBoundaryRelativeTop(for: anchorID),
                   liveY >= 0 {
                    resolvedPosition = UnitPoint(x: 0.5, y: liveY)
                } else {
                    resolvedPosition = position
                }
                historyBoundaryIDs.insert(anchorID)
                historyRevealAnchor = HistoryRevealAnchor(
                    id: "history-boundary-" + anchorID,
                    position: resolvedPosition
                )
            }
            historyStartIndex = nextStart
        }
    }

    private var isHistoryWindowLaidOut: Bool {
        let messages = messagesProvider()
        let startIndex = resolvedHistoryStartIndex(messages: messages)
        guard let firstVisible = messages.dropFirst(startIndex).first(where: ChatMessageProjector.isVisibleInTimeline) else {
            return false
        }
        return laidOutHistoryFirstMessageID == ChatMessageProjector.messageId(for: firstVisible)
    }

    private func restoreHistoryRevealAnchorIfReady(using proxy: ScrollViewProxy) {
        guard isNativeScrollSurfaceVisible, isHistoryWindowLaidOut,
              let anchor = historyRevealAnchor else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(anchor.id, anchor: anchor.position)
        }
        historyRevealAnchor = nil
    }

    static func shouldBeginNativeUserDrag(phase: ScrollPhase, isUIKitUserInteracting: Bool) -> Bool {
        NativeTimelineUserDragPolicy.shouldBegin(phase: phase, isUIKitUserInteracting: isUIKitUserInteracting)
    }

    /// 轻点误伤恢复：触碰（.tracking）即暂停跟随防打架是有意的所有权设计，
    /// 但「按下→从未拖拽→抬起」是误触——按下期间的快速增长可能把距底推过
    /// 恢复阈值，静止判定会漏恢复。仅当按下时确在跟随、期间无拖拽相位、
    /// 生成仍在进行时恢复跟随。
    static func shouldRestoreFollowAfterAccidentalTap(
        wasFollowingAtTouchDown: Bool, dragPhaseOccurred: Bool, generationActive: Bool
    ) -> Bool {
        wasFollowingAtTouchDown && !dragPhaseOccurred && generationActive
    }

    static func shouldPinBottomOnSizeChanges(
        followGeneration: Bool, viewportState: ChatViewportState, driverPausedForUser: Bool, turnStagePushing: Bool = false
    ) -> Bool {
        followGeneration && viewportState.isAtBottom && !viewportState.followPaused && !driverPausedForUser && !turnStagePushing
    }

    /// 历史滚动门控：仅在视口状态确实变化，或用户暂停跟随且已接近底部时同步消息并尝试恢复跟随。
    /// 不按 `isGenerationActive` 门控，确保空闲状态下用户上滑后再滑回底部仍能恢复跟随与隐藏回底键。
    static func shouldSyncMessagesOnScrollGeometryChange(
        viewportChanged: Bool,
        driverPausedForUser: Bool,
        isMeasuredNearBottom: Bool
    ) -> Bool {
        viewportChanged || (driverPausedForUser && isMeasuredNearBottom)
    }

    private func handleTimelineTapToDismiss() {
        if isNativeScrollDriverActive, nativeUserScrollActive,
           !nativeDragPhaseOccurredDuringTouch, nativeTouchStartedWhileFollowing {
            scrollDriver.submit(.userDragEnded(isAtBottom: true))
        }
        onDismissKeyboard()
    }

    private var isNativeScrollDriverDesired: Bool {
        nativeScrollFallbackReason == nil && isNativeScrollSurfaceVisible
    }

    private func handleNativeScrollViewResolved(_ scrollView: UIScrollView, proxy: ScrollViewProxy) {
        guard isNativeScrollDriverDesired else { return }
        scrollDriver.setAutomaticFollowEnabled(followGeneration)
        scrollDriver.onFallback = { reason, shouldReplayBottom in
            handleNativeScrollFallback(reason, shouldReplayBottom: shouldReplayBottom)
        }
        let didAttach = scrollDriver.attach(scrollView)
        guard didAttach, scrollDriver.isAttached else { return }
        if scrollToMessageAnchorIfAvailable(using: proxy) {
            return
        }
        if nativeUserScrollActive || viewportState.followPaused {
            scrollDriver.submit(.userDragBegan)
        } else {
            let pushing = turnStage?.pushingRevision != nil
            scrollDriver.submit(.explicitBottom(source: .button, animated: pushing && !reduceMotion, keyboardToken: nil))
            if !pushing, followGeneration, shouldSettleNativeScrollAfterAttach {
                scrollDriver.submit(.generationTerminated)
            }
        }
    }

    private func resolveAnchorTarget(
        for request: ChatMessageAnchor,
        in messages: [UIMessage]
    ) -> (targetID: String, index: Int, imageToolCallIDs: Set<String>)? {
        guard let index = projectionCache.messageIndex(for: request.messageID, in: messages),
              messages.indices.contains(index) else {
            return nil
        }
        let targetMessage = messages[index]
        var imageToolCallIDs: Set<String> = []
        var toolCallIDs: Set<String> = []
        if request.toolCallID != nil {
            for part in targetMessage.parts {
                guard let tool = part as? UIMessagePart.Tool else { continue }
                toolCallIDs.insert(tool.toolCallId)
                if tool.toolName == "generate_image" {
                    imageToolCallIDs.insert(tool.toolCallId)
                }
            }
        }
        guard let targetID = NativeTimelineMessageAnchorPolicy.targetEntryID(
            request: request,
            consumed: consumedMessageAnchor,
            currentConversationID: currentConversationID,
            availableMessageIDs: [request.messageID],
            availableImageToolCallIDsByMessageID: imageToolCallIDs.isEmpty ? [:] : [request.messageID: imageToolCallIDs],
            availableToolCallIDsByMessageID: toolCallIDs.isEmpty ? [:] : [request.messageID: toolCallIDs]
        ) else {
            return nil
        }
        return (targetID, index, imageToolCallIDs)
    }

    @discardableResult
    private func scrollToMessageAnchorIfAvailable(using proxy: ScrollViewProxy) -> Bool {
        guard let request = messageAnchor,
              scheduledMessageAnchor != request,
              consumedMessageAnchor != request else {
            return false
        }
        let messages = messagesProvider()
        guard let resolved = resolveAnchorTarget(for: request, in: messages),
              NativeTimelineMessageAnchorPolicy.canSchedule(
                nativeDriverActive: isNativeScrollDriverActive,
                fallbackActive: nativeScrollFallbackReason != nil
              ) else {
            return false
        }
        let targetID = resolved.targetID
        if expandPhoneToolGroupForAnchorIfNeeded(targetID) {
            return true
        }

        progressiveBackfill.cancel()
        historyRevealAnchor = nil
        let currentStart = resolvedHistoryStartIndex(messages: messages)
        let nextStart = min(currentStart, resolved.index)
        if nextStart < currentStart {
            projectionCache.prepareDisplayTexts(messages: messages, from: nextStart, through: currentStart)
        }
        historyStartIndex = nextStart
        if isNativeScrollDriverActive {
            scrollDriver.submit(.userDragBegan)
            updateGrowthFollowState()
        } else {
            nativeScrollFallbackReplayToken &+= 1
            nativeScrollFallbackShouldReplayBottom = false
            var paused = viewportState
            paused.followPaused = true
            paused.showScrollToBottom = true
            publishViewportState(paused)
        }
        // The target must belong to the window that has actually completed layout.
        // A task yield alone does not establish that after revealing older messages.
        guard isHistoryWindowLaidOut else {
            awaitingMessageAnchorLayout = true
            return true
        }
        awaitingMessageAnchorLayout = false
        scheduledMessageAnchor = request
        Task { @MainActor in
            await Task.yield()
            let currentMessages = messagesProvider()
            guard resolveAnchorTarget(for: request, in: currentMessages)?.targetID == targetID else {
                scheduledMessageAnchor = nil
                return
            }
            let liveScrollTargetID = resolvedScrollTargetEntryID(for: request)
            let entryID = ChatTimelinePlanner.messageEntryIDPrefix + request.messageID
            let isVisibleImagePart = liveScrollTargetID == entryID
                && request.toolCallID.map(resolved.imageToolCallIDs.contains) == true
            // ScrollViewReader can resolve an image's nested .id inside a history chunk.
            let destination = isVisibleImagePart ? targetID : liveScrollTargetID
            if reduceMotion {
                proxy.scrollTo(destination, anchor: .center)
                await Task.yield()
                completeMessageAnchorScroll(request: request, targetID: targetID, scrollTargetID: liveScrollTargetID)
            } else {
                withAnimation(.easeOut(duration: 0.24), completionCriteria: .logicallyComplete) {
                    proxy.scrollTo(destination, anchor: .center)
                } completion: {
                    completeMessageAnchorScroll(request: request, targetID: targetID, scrollTargetID: liveScrollTargetID)
                }
            }
        }
        return true
    }

    private func resolvedScrollTargetEntryID(for request: ChatMessageAnchor) -> String {
        let entries = projectionCache.latestProjectionEntries()
        return NativeTimelineMessageAnchorPolicy.scrollTargetEntryID(for: request, entries: entries)
    }

    private func completeMessageAnchorScroll(
        request: ChatMessageAnchor,
        targetID: String,
        scrollTargetID: String
    ) {
        let currentMessages = messagesProvider()
        guard scheduledMessageAnchor == request,
              let resolved = resolveAnchorTarget(for: request, in: currentMessages),
              resolved.targetID == targetID else {
            scheduledMessageAnchor = nil
            return
        }
        let visibleMessageID: String = {
            if scrollTargetID.hasPrefix(ChatTimelinePlanner.messageEntryIDPrefix) {
                return String(scrollTargetID.dropFirst(ChatTimelinePlanner.messageEntryIDPrefix.count))
            }
            return request.messageID
        }()
        if let toolCallID = request.toolCallID {
            imageAccessibilityFocusToolCallID = nil
            if resolved.imageToolCallIDs.contains(toolCallID) {
                imageAccessibilityFocusToolCallID = toolCallID
                if UIAccessibility.isVoiceOverRunning,
                   let announcement = Self.imageAnchorAnnouncement(
                    messageID: request.messageID,
                    toolCallID: toolCallID,
                    messages: currentMessages
                   ) {
                    UIAccessibility.post(notification: .announcement, argument: announcement)
                }
            }
            showIslandToolHighlight(
                messageID: visibleMessageID,
                toolCallID: toolCallID,
                requestToken: request.requestToken
            )
        }
        if (request.toolCallID == nil || visibleMessageID != request.messageID), request.requestToken != nil {
            highlightedMessageAnchor = ChatMessageAnchor(
                conversationID: request.conversationID,
                messageID: visibleMessageID,
                toolCallID: nil,
                requestToken: request.requestToken
            )
        }
        ChatImageGenerationResumeConsumption.markViewedIfCompleted(
            anchor: request,
            messages: currentMessages,
            isGenerationActive: isGenerationActive
        )
        consumedMessageAnchor = request
        scheduledMessageAnchor = nil
    }

    private func showIslandToolHighlight(messageID: String, toolCallID: String, requestToken: UUID?) {
        let highlight = ChatIslandToolHighlight(
            messageID: messageID,
            toolCallID: toolCallID,
            requestToken: requestToken ?? UUID()
        )
        islandToolHighlightTask?.cancel()
        islandToolHighlight = highlight
        islandToolHighlightTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, islandToolHighlight == highlight else { return }
            islandToolHighlight = nil
            islandToolHighlightTask = nil
        }
    }

    private static func imageToolCallIDsByMessageID(in messages: [UIMessage]) -> [String: Set<String>] {
        messages.reduce(into: [:]) { result, message in
            let imageToolCallIDs = Set<String>(message.parts.compactMap { part in
                guard let tool = part as? UIMessagePart.Tool,
                      tool.toolName == "generate_image" else { return nil }
                return tool.toolCallId
            })
            guard !imageToolCallIDs.isEmpty else { return }
            result[ChatMessageProjector.messageId(for: message)] = imageToolCallIDs
        }
    }

    private static func toolCallIDsByMessageID(in messages: [UIMessage]) -> [String: Set<String>] {
        messages.reduce(into: [:]) { result, message in
            let toolCallIDs = Set(message.parts.compactMap { part in
                (part as? UIMessagePart.Tool)?.toolCallId
            })
            guard !toolCallIDs.isEmpty else { return }
            result[ChatMessageProjector.messageId(for: message)] = toolCallIDs
        }
    }

    private static func imageAnchorAnnouncement(
        messageID: String,
        toolCallID: String,
        messages: [UIMessage]
    ) -> String? {
        guard let message = messages.first(where: {
            ChatMessageProjector.messageId(for: $0) == messageID
        }),
              let tool = message.parts.compactMap({ $0 as? UIMessagePart.Tool }).first(where: {
                  $0.toolName == "generate_image" && $0.toolCallId == toolCallID
              }) else {
            return nil
        }
        if tool.output.contains(where: { $0 is UIMessagePart.Image }) {
            return IOSAppLocalization.string("已定位到生成图片", defaultValue: "已定位到生成图片")
        }
        return tool.output.isEmpty
            ? IOSAppLocalization.string("已定位到正在生成的图片", defaultValue: "已定位到正在生成的图片")
            : IOSAppLocalization.string("已定位到图片生成失败结果", defaultValue: "已定位到图片生成失败结果")
    }

    private var shouldSettleNativeScrollAfterAttach: Bool {
        if !isGenerationActive && !isLoading {
            return true
        }
        switch signal.event {
        case .generationCompleted, .generationFailed, .generationCancelled,
             .generationHandedOffToBackground:
            return true
        case .userMessageAppended, .assistantStreamDelta, .assistantStreamClosed,
             .toolCallStarted, .toolResultAppended, .awaitingToolApproval,
             .conversationLoaded, .conversationSwitched, .branchChanged,
             .historyPrepended, .settingsRefreshed:
            return false
        }
    }

    private func streamingFrontendHint(
        in messages: [UIMessage],
        generativeSignature: Int
    ) -> IOSStreamingFrontendArtifact? {
        guard isGenerationActive, let lastUser = messages.last(where: { $0.role == MessageRole.user }) else {
            return nil
        }
        return frontendHintCache.resolve(
            lastUser: lastUser,
            messages: messages,
            generativeUiSetting: generativeUiSetting,
            generativeSignature: generativeSignature
        )
    }

    private func chunkPresentationSignature(_ chunk: NativeTimelineChunk, firstEntryID: String?,
                                            historyLoadTriggerID: String?, display: Int, generative: Int,
                                            turnStageAnchorID: String?,
                                            streamingFrontendHint: IOSStreamingFrontendArtifact? = nil,
                                            activity: ChatTimelineActivity? = nil) -> Int {
        var hash = Hasher()
        hash.combine(display); hash.combine(generative)
        hash.combine(isGenerationActive && chunk.entries.contains(where: \.observesGenerationState))
        hash.combine(usesIndependentTasks && chunk.entries.contains(where: \.observesIndependentTaskMode))
        hash.combine(reasoningLevelLabel); hash.combine(reduceMotion)
        hash.combine(ObjectIdentifier(workspaceStore))
        if let activity, chunk.messageIDs.contains(activity.anchorMessageID) {
            // The task slot is a stable reference; its round changes independently
            // of activity equality and controls whether progress sits below text.
            hash.combine(activity.taskSlot?.currentRoundAssistantMessageId)
        }
        for entry in chunk.entries {
            if entry.isLastMessage, let streamingFrontendHint { hash.combine(streamingFrontendHint) }
            hash.combine(entry.id == firstEntryID)
            hash.combine(entry.id == historyLoadTriggerID)
            hash.combine(historyBoundaryIDs.contains(entry.id))
            if let card = entry.voiceCallCard {
                hash.combine(expandedVoiceSummaries.contains(card.callId))
            }
            let messageID = entry.messageId
            hash.combine(messageID != nil && messageID == turnStageAnchorID)
            let highlighted = highlightedMessageAnchor?.conversationID == currentConversationID &&
                highlightedMessageAnchor?.messageID == messageID
            hash.combine(highlighted)
            if messageID != nil, islandToolHighlight?.messageID == messageID {
                hash.combine(islandToolHighlight?.toolCallID)
                hash.combine(islandToolHighlight?.requestToken)
            }
            if messageID != nil, consumedMessageAnchor?.messageID == messageID {
                hash.combine(imageAccessibilityFocusToolCallID)
            }
            if case .configurationIssue = entry.kind {
                hash.combine(configurationIssue?.title); hash.combine(configurationIssue?.message)
            }
            if entry.kind == .contextMarker, entry.compactState == nil {
                hash.combine(String(describing: contextCompactState.status))
                hash.combine(contextCompactState.summary); hash.combine(contextCompactState.updatedAt)
                hash.combine(contextCompactState.customCompletedTitle)
            }
        }
        return hash.finalize()
    }

    private struct EntryRenderContext {
        let turnStageAnchorID: String?
        let displaySettingSignature: Int
        let generativeUiSettingSignature: Int
        let streamingFrontendHint: IOSStreamingFrontendArtifact?
        let liveRenderingFarFromBottom: Bool
        let consumedMessageAnchor: ChatMessageAnchor?
        let imageAccessibilityFocusToolCallID: String?
        let islandToolHighlight: ChatIslandToolHighlight?
        let highlightedMessageAnchor: ChatMessageAnchor?
        let renderStateStore: ChatRenderStateStore
        let chunkCallbacks: ChatTimelineChunkCallbacks
    }

    @ViewBuilder
    private func entryView(
        _ entry: NativeTimelineEntry,
        context: EntryRenderContext
    ) -> some View {
        switch entry.kind {
        case .emptyState:
            EmptyView()
        case .configurationIssue(let compact):
            if let configurationIssue {
                ChatConfigurationNoticeCard(
                    issue: configurationIssue,
                    compact: compact,
                    onPrimary: { onAction(.primaryConfiguration) },
                    onModelDefaults: { onAction(.modelDefaults) }
                )
            }
        case .message:
            if (entry.isGlobalStatusOnly || entry.automationScreenshotGroup?.isCollapsedMember == true),
               let messageId = entry.messageId {
                // Keep status-only entries as invisible anchors; media and text remain visible.
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: 0)
                    .frame(height: 0)
                    .id(entry.id)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .modifier(
                        ChatSwiftUIStreamingTailVisibilityModifier(
                            active: entry.isLastMessage &&
                                entry.role == MessageRole.assistant &&
                                entry.hasEverStreamed,
                            onVisibilityChanged: { isVisible in
                                updateNativeStreamingTailVisibility(
                                    messageID: messageId,
                                    isVisible: isVisible
                                )
                            }
                        )
                    )
            } else if let message = entry.message,
               let index = entry.index,
               let messageId = entry.messageId {
                let model = nativeMessageRenderModel(
                    entry: entry,
                    message: message,
                    index: index,
                    messageId: messageId,
                    context: context
                )
                NativeTimelineMessageBubble(
                    entryID: entry.id,
                    renderDigest: entry.renderDigest,
                    model: model,
                    displaySetting: displaySetting,
                    generativeUiSetting: generativeUiSetting,
                    displaySettingSignature: context.displaySettingSignature,
                    generativeUiSettingSignature: context.generativeUiSettingSignature,
                    reasoningLevelLabel: reasoningLevelLabel,
                    imageAccessibilityFocusToolCallID: context.consumedMessageAnchor?.messageID == messageId
                        ? context.imageAccessibilityFocusToolCallID : nil,
                    onAction: { context.chunkCallbacks.action($0) }
                )
                .equatable()
                .environment(\.chatStreamingFrontendHint, entry.isLastMessage ? context.streamingFrontendHint : nil)
                .environment(
                    \.chatIslandToolHighlight,
                    context.islandToolHighlight?.messageID == messageId ? context.islandToolHighlight : nil
                )
                .environment(
                    \.chatMessageAnchorHighlighted,
                    context.highlightedMessageAnchor?.conversationID == currentConversationID &&
                        context.highlightedMessageAnchor?.messageID == messageId
                )
                .padding(.leading, entry.phoneToolGroup?.isExpandedMember == true
                    ? ChatPhoneToolGroupHeader.expandedStepIndent : 0)
                .saturation(entry.isCompactedHistory ? 0 : 1)
                .opacity(entry.isCompactedHistory && entry.role != MessageRole.user ? 0.7 : 1)
                .fixedSize(horizontal: false, vertical: true)
                .frame(
                    maxWidth: .infinity,
                    alignment: entry.role == MessageRole.user ? .topTrailing : .topLeading
                )
                .id(entry.id)
                #if DEBUG
                .background {
                    if messageId == context.turnStageAnchorID, Self.onTurnStageAnchorFrameForTesting != nil {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            Self.onTurnStageAnchorFrameForTesting?($0)
                        }
                    }
                    if Self.trackedMessageFrameIDsForTesting.contains(messageId), Self.onTrackedMessageFrameForTesting != nil {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            Self.onTrackedMessageFrameForTesting?(messageId, $0)
                        }
                    }
                }
                #endif
                .modifier(ChatTurnStageAnchorObserverModifier(
                    isAnchor: messageId == context.turnStageAnchorID,
                    onTopChanged: { top in
                        guard let stage = turnStage, stage.anchorMessageID == messageId,
                              abs(stage.anchorTopY - top) > 0.5 else { return }
                        turnStage?.anchorTopY = top
                    }
                ))
                .transition(entry.phoneToolGroup?.isExpandedMember == true
                    ? .opacity : userMessageInsertionTransition(for: entry))
                .zIndex(entry.canAnimateInsertion ? 1 : 0)
                .modifier(
                    ChatSwiftUIStreamingTailVisibilityModifier(
                        active: entry.isLastMessage &&
                            entry.role == MessageRole.assistant &&
                            entry.hasEverStreamed,
                        onVisibilityChanged: { isVisible in
                            updateNativeStreamingTailVisibility(
                                messageID: messageId,
                                isVisible: isVisible
                            )
                        }
                    )
                )
                .onAppear {
                    if entry.hasEverStreamed { markRenderVisible(messageId) }
                }
                .onDisappear {
                    guard entry.hasEverStreamed, !entry.isLastMessage else { return }
                    context.renderStateStore.freeze(
                        messageID: messageId,
                        latestText: message.singleNonEmptyTextPart
                    )
                }
            }
        case .pendingAssistant:
            EmptyView()
        case .visionRecognition:
            EmptyView()
        case .contextMarker:
            let state = entry.compactState ?? contextCompactState
            if state.status == .completed {
                ContextCompactTimelineMarker(state: state)
            }
        case .bottomAnchor:
            Color.clear
                .frame(height: ChatLayout.bottomRestGap)
                .id(ChatLayout.bottomAnchorID)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func delegatedRowView(_ row: UnifiedDelegatedTimelineRow) -> some View {
        UnifiedDelegatedTimelineRowView(row: row, conversationId: currentConversationID, scopedHistory: delegatedTimeline.history,
            onQuote: { onAction(.quoteScopedCloudMessage($0)) },
            onFollowup: { onUnifiedDelegationFollowup?($0, $1) },
            onOpenApproval: { onUnifiedDelegationOpenApproval?($0) })
            .equatable()
    }

    private func nativeMessageRenderModel(
        entry: NativeTimelineEntry,
        message: UIMessage,
        index: Int,
        messageId: String,
        context: EntryRenderContext
    ) -> ChatListMessageRenderModel {
        ChatRenderProbe.measureUsIfSlow("us:row-config", thresholdUs: 500) {
            let cachedParts = ChatPreparedMessageIdentityCache.shared.identity(for: message, index: index).cachedParts
            let row = ChatMessageRowModel(
                rowId: messageId,
                messageId: messageId,
                message: message,
                role: entry.role ?? message.role,
                parts: cachedParts,
                index: index,
                isLast: entry.isLastMessage,
                isStreaming: entry.isStreaming,
                hasEverStreamed: entry.renderHasEverStreamed,
                canAnimateInsertion: entry.canAnimateInsertion,
                isAssistantContinuation: entry.isAssistantContinuation,
                displayTexts: entry.displayTexts,
                mailboxSender: entry.mailboxSender,
                mailboxPixelNickname: entry.mailboxPixelNickname,
                voiceCallCard: entry.voiceCallCard,
                crossDeviceCard: entry.crossDeviceCard
            )
            let renderState = entry.renderState ?? context.renderStateStore.stateForRow(
                row,
                isLiveRenderingFarFromBottom: context.liveRenderingFarFromBottom,
                isLiveTask: entry.isTaskLive
            )
            let liveTailModel = nativeLiveTailModelIfNeeded(
                row: row,
                renderState: renderState,
                renderStateStore: context.renderStateStore
            )
            return ChatListMessageRenderModel(
                row: row,
                variantInfo: entry.variantInfo.map { .init(variantCount: $0.variantCount, selectedIndex: $0.selectedIndex) },
                renderState: renderState,
                isGenerationActive: isGenerationActive && entry.observesGenerationState,
                renderIdentity: ChatListSnapshotBuilder.renderIdentityForRow(row, renderState: renderState),
                liveTailModel: liveTailModel,
                phoneToolGroup: entry.phoneToolGroup?.headSummary,
                assistantTurn: entry.assistantTurn,
                automationScreenshotGroup: entry.automationScreenshotGroup?.headSummary,
                isTaskLive: entry.isTaskLive,
                usesIndependentTasks: usesIndependentTasks && entry.observesIndependentTaskMode,
                contentObservesGenerationState: entry.contentObservesGenerationState ?? false
            )
        }
    }

    /// Animate the user's presentation toggle; scrolling remains owned by the driver.
    private func togglePhoneToolGroup(_ groupID: String) {
        withAnimation(reduceMotion ? nil : ChatPhoneToolGroupHeader.expansionAnimation) {
            let expanded = !expandedPhoneToolGroupIDs.contains(groupID)
            ChatPhoneToolGroupExpansionStore.shared.setExpanded(expanded, groupID: groupID)
            expandedPhoneToolGroupIDs = ChatPhoneToolGroupExpansionStore.shared.expandedIDs
        }
    }

    /// An anchor into a collapsed phone-step group first expands that group
    /// (presentation toggle, one content-signature change); the anchor request is
    /// retried once the expanded rows exist (`onChange(of: expandedPhoneToolGroupIDs)`).
    /// Returns true while the expansion is pending.
    private func expandPhoneToolGroupForAnchorIfNeeded(_ targetID: String) -> Bool {
        guard targetID.hasPrefix("tool-call-"),
              let groupID = projectionCache.collapsedPhoneToolGroupIDsByAnchor()[targetID],
              !expandedPhoneToolGroupIDs.contains(groupID) else { return false }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            ChatPhoneToolGroupExpansionStore.shared.setExpanded(true, groupID: groupID)
            expandedPhoneToolGroupIDs = ChatPhoneToolGroupExpansionStore.shared.expandedIDs
        }
        return true
    }

    private func nativeLiveTailModelIfNeeded(
        row: ChatMessageRowModel,
        renderState: ChatRenderState,
        renderStateStore: ChatRenderStateStore
    ) -> ChatLiveTailModel? {
        // Keep the same hosted subtree after a send turns the old tail into
        // history. Historical rendering consumes the row snapshot below.
        if let existing = renderStateStore.existingLiveTailModel(messageID: row.messageId) {
            return existing
        }
        guard renderState.liveRenderingEnabled else { return nil }
        return renderStateStore.liveTailModel(
            for: row,
            renderState: renderState,
            isGenerationActive: isGenerationActive
        )
    }

    private func userMessageInsertionTransition(for entry: NativeTimelineEntry) -> AnyTransition {
        if let message = entry.message, ChatMessageProjector.isSubAgentResult(message) {
            return reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8))
        }
        return .identity
    }

    private func resetConversationCachesIfNeeded(event: ChatEvent, revision: Int) {
        guard event == .conversationLoaded || event == .conversationSwitched || event == .branchChanged,
              projectionCache.lastResetRevision != revision else { return }
        renderStateStore.removeAll()
        contentHashCache.removeAll()
        projectionCache.reset(forRevision: revision, preservingPreparedFacts: timelineUpdates != nil)
    }

    private func updateRendererMemory(event: ChatEvent, messages: [UIMessage]) {
        if event == .conversationLoaded || event == .conversationSwitched || event == .branchChanged {
            resetConversationCachesIfNeeded(event: event, revision: signal.revision)
            nativeStreamingTailVisibility = ChatSwiftUIStreamingTailVisibilityState()
        }
        streamedMessageIDs.formUnion(liveTaskTailIDs)
        if event == .assistantStreamDelta,
           let last = messages.last, last.role == MessageRole.assistant,
           ChatMessageProjector.isConversationMessage(last),
           (!usesIndependentTasks || liveTaskTailIDs.contains(ChatMessageProjector.messageId(for: last))) {
            streamedMessageIDs.insert(ChatMessageProjector.messageId(for: last))
        } else {
            streamedMessageIDs = NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
                previous: streamedMessageIDs,
                event: event,
                messages: messages
            )
            let isConversationReset = event == .conversationLoaded || event == .conversationSwitched || event == .branchChanged
            let isMonotonicEvent: Bool = {
                switch event {
                case .userMessageAppended, .toolCallStarted, .toolResultAppended,
                     .assistantStreamClosed, .generationCompleted, .generationFailed,
                     .generationCancelled, .generationHandedOffToBackground,
                     .awaitingToolApproval, .historyPrepended, .settingsRefreshed:
                    return messages.count >= projectionCache.cachedMessageCount
                default:
                    return false
                }
            }()
            if !isMonotonicEvent && !isConversationReset {
                let currentIDs = projectionCache.availableMessageIDs(in: messages)
                if let turnStage, !currentIDs.contains(turnStage.anchorMessageID) { self.turnStage = nil }
                renderStateStore.retain(ids: currentIDs)
                contentHashCache.retain(ids: currentIDs)
            }
        }
        unfreezeVisibleLiveTailIfNeeded(messages: messages, viewportState: viewportState)
    }

    private func effectiveStreamedMessageIDsForRender(event: ChatEvent, messages: [UIMessage]) -> Set<String> {
        if event == .assistantStreamDelta,
           let last = messages.last, last.role == MessageRole.assistant,
           ChatMessageProjector.isConversationMessage(last),
           (!usesIndependentTasks || liveTaskTailIDs.contains(ChatMessageProjector.messageId(for: last))) {
            var next = streamedMessageIDs.union(liveTaskTailIDs)
            next.insert(ChatMessageProjector.messageId(for: last))
            return next
        }
        return NativeStaticTimelineRendererMemory.nextStreamedMessageIDs(
            previous: streamedMessageIDs,
            event: event,
            messages: messages
        ).union(liveTaskTailIDs)
    }

    private func isNativeMeasuredNearBottom(_ geometry: ChatSwiftUIScrollGeometry) -> Bool {
        geometry.distanceToBottom <= max(ChatLayout.bottomStickThreshold, NativeTimelineScrollCore.resumeEpsilon)
    }

    private func unfreezeVisibleLiveTailIfNeeded(messages: [UIMessage], viewportState: ChatViewportState) {
        guard let lastAssistantIndex = messages.lastIndex(where: { $0.role == MessageRole.assistant }) else { return }
        let lastAssistant = messages[lastAssistantIndex]
        let lastAssistantID = ChatMessageProjector.messageId(for: lastAssistant)
        guard !NativeTimelineStreamingDeferralPolicy.shouldDeferLiveTailRender(
            messageID: lastAssistantID,
            isUserScrollingOrDecelerating: scrollMotionBox.isScrolling || nativeUserScrollActive,
            isFarFromBottom: viewportState.liveRenderingFarFromBottom,
            visibility: nativeStreamingTailVisibility
        ) else { return }
        let hadDeferredTail = scrollMotionBox.deferredTail != nil
        scrollMotionBox.clearDeferredTail()
        markRenderVisible(lastAssistantID)
        // O(1) short-circuit: when no tail delta was deferred and the existing live tail model
        // already holds this exact message instance & active live state, skip rebuilding row models.
        if !hadDeferredTail,
           let existing = renderStateStore.existingLiveTailModel(messageID: lastAssistantID),
           existing.message === lastAssistant,
           existing.isGenerationActive == isGenerationActive,
           existing.renderState.liveRenderingEnabled {
            return
        }
        var liveViewportState = viewportState
        // A tail row can intersect the viewport even when its bottom is far away
        // (for example, the user is reading the top of a very long response).
        // Keep LOD for off-screen rows, but let this visible row consume deltas.
        liveViewportState.liveRenderingFarFromBottom = false
        updateNativeLiveTailModelIfNeeded(messages: messages, viewportState: liveViewportState)
    }

    private func flushQuietWindowUnfreeze() {
        guard isNativeScrollSurfaceVisible,
              !scrollMotionBox.isScrolling,
              !nativeUserScrollActive else { return }
        unfreezeVisibleLiveTailIfNeeded(messages: messagesProvider(), viewportState: viewportState)
    }

    private func updateNativeStreamingTailVisibility(messageID: String, isVisible: Bool) {
        if isVisible {
            let next = ChatSwiftUIStreamingTailVisibilityState(messageID: messageID, isVisible: true)
            guard next != nativeStreamingTailVisibility else { return }
            nativeStreamingTailVisibility = next
            if scrollQuietWindow.isInQuietWindow || scrollMotionBox.isScrolling || nativeUserScrollActive {
                scrollQuietWindow.scheduleFlush {
                    flushQuietWindowUnfreeze()
                }
            } else {
                unfreezeVisibleLiveTailIfNeeded(messages: messagesProvider(), viewportState: viewportState)
            }
        } else if nativeStreamingTailVisibility.messageID == messageID {
            guard nativeStreamingTailVisibility.isVisible != false else { return }
            nativeStreamingTailVisibility.isVisible = false
        }
    }

    private func markRenderVisible(_ messageID: String) {
        if renderStateStore.markVisible(messageID) { renderStateRevision &+= 1 }
    }

    private func latestAssistantMessageID(messages: [UIMessage]) -> String? {
        guard let lastAssistant = messages.last(where: { $0.role == MessageRole.assistant }) else { return nil }
        return ChatMessageProjector.messageId(for: lastAssistant)
    }

    private func consumeTimelineStream(_ message: UIMessage, signal: ChatMessageUpdateSignal) -> Bool {
        let id = ChatMessageProjector.messageId(for: message)
        guard streamedMessageIDs.contains(id) else {
            ChatRenderProbe.record("consume-stream:fail-not-in-streamedMessageIDs"); return false
        }
        guard !usesIndependentTasks || liveTaskTailIDs.contains(id) else {
            ChatRenderProbe.record("consume-stream:fail-usesIndependentTasks"); return false
        }
        if NativeTimelineStreamingDeferralPolicy.shouldDeferLiveTailRender(
            messageID: id,
            isUserScrollingOrDecelerating: scrollMotionBox.isScrolling || nativeUserScrollActive,
            isFarFromBottom: viewportState.liveRenderingFarFromBottom,
            visibility: nativeStreamingTailVisibility
        ) {
            ChatRenderProbe.record("consume-stream:deferred")
            scrollMotionBox.deferTail(message: message, signal: signal)
            return true
        }
        guard let model = renderStateStore.existingLiveTailModel(messageID: id),
              model.renderState.hasEverStreamed, model.renderState.liveRenderingEnabled else {
            ChatRenderProbe.record("consume-stream:fail-no-live-model"); return false
        }
        ChatRenderProbe.record("consume-stream:hit")
        scrollMotionBox.clearDeferredTail()
        model.update(message: message, isGenerationActive: isGenerationActive,
                     renderState: model.renderState, sourceRevision: signal.revision,
                     displayTexts: projectionCache.displayTexts(for: message),
                     contentIdentity: ChatPreparedMessageIdentityCache.shared.existingIdentity(for: message))
        submitNativeScrollIntent(for: signal.event, lagAllowance: signal.lagAllowance)
        return true
    }

    private func flushDeferredStreamingTailIfNeeded() {
        scrollQuietWindow.cancelPendingFlush()
        guard !scrollMotionBox.isScrolling, !nativeUserScrollActive,
              let deferred = scrollMotionBox.deferredTail else { return }
        guard timelineUpdates?.latestSignal.revision == deferred.signal.revision else {
            scrollMotionBox.clearDeferredTail()
            return
        }
        let id = ChatMessageProjector.messageId(for: deferred.message)
        guard NativeTimelineStreamingTailUpdatePolicy.shouldUpdate(
            messageID: id,
            isFarFromBottom: viewportState.liveRenderingFarFromBottom,
            visibility: nativeStreamingTailVisibility
        ) else {
            // 仍在远端看历史：继续静默挂起，等用户滑回底部时由 unfreezeVisibleLiveTailIfNeeded 一次性追平。
            return
        }
        ChatRenderProbe.record("consume-stream:flush-deferred")
        unfreezeVisibleLiveTailIfNeeded(messages: messagesProvider(), viewportState: viewportState)
        submitNativeScrollIntent(for: deferred.signal.event, lagAllowance: deferred.signal.lagAllowance)
    }

    private func updateNativeLiveTailModelIfNeeded(messages: [UIMessage], viewportState: ChatViewportState) {
        guard let assistantIndex = messages.lastIndex(where: { $0.role == MessageRole.assistant })
        else { return }
        let message = messages[assistantIndex]
        let messageID = ChatMessageProjector.messageId(for: message)
        guard !usesIndependentTasks || liveTaskTailIDs.contains(messageID) else { return }
        let isLast = assistantIndex == messages.lastIndex(where: ChatMessageProjector.isVisibleInTimeline)
        let currentSignal = timelineUpdates?.latestSignal ?? signal
        let isStreaming = currentSignal.event == .assistantStreamDelta && isLast && assistantIndex == messages.count - 1
        let cachedIdentity = ChatPreparedMessageIdentityCache.shared.identity(for: message, index: assistantIndex)
        let isContinuation = projectionCache.latestProjectionEntries().last(where: { $0.messageId == messageID })?.isAssistantContinuation
            ?? ChatMessageProjector.isAssistantContinuation(at: assistantIndex, in: messages)
        let row = ChatMessageRowModel(
            rowId: messageID, messageId: messageID, message: message, role: message.role,
            parts: cachedIdentity.cachedParts, index: assistantIndex, isLast: isLast, isStreaming: isStreaming,
            hasEverStreamed: isStreaming || streamedMessageIDs.contains(messageID),
            canAnimateInsertion: false,
            isAssistantContinuation: isContinuation
        )
        let renderState = renderStateStore.stateForRow(
            row, isLiveRenderingFarFromBottom: viewportState.liveRenderingFarFromBottom
        )
        guard renderState.liveRenderingEnabled else { return }
        let liveTailModel = renderStateStore.liveTailModel(
            for: row, renderState: renderState, isGenerationActive: isGenerationActive
        )
        liveTailModel?.update(
            message: row.message, isGenerationActive: isGenerationActive,
            renderState: renderState, sourceRevision: currentSignal.revision,
            displayTexts: projectionCache.displayTexts(for: row.message),
            contentIdentity: cachedIdentity
        )
    }

    private var nativeUserDraggedAwayFromBottom: Bool {
        // Content growth also increases distance-to-bottom. Compare the user's
        // scroll position instead so a growing reply doesn't reverse drag intent.
        guard nativeDragPhaseOccurredDuringTouch, let start = nativeTouchStartOffsetY,
              let current = scrollDriver.verticalOffsetNow else { return false }
        return current < start - NativeTimelineScrollCore.arrivalEpsilon
    }

    private func resumeNativeBottomFollowFromGeometryIfNeeded(
        geometry: ChatSwiftUIScrollGeometry,
        viewportState: ChatViewportState,
        messages: [UIMessage]
    ) {
        guard followGeneration,
              isNativeScrollDriverActive,
              !nativeUserScrollActive,
              scheduledMessageAnchor == nil,
              !awaitingMessageAnchorLayout,
              historyRevealAnchor == nil,
              isGenerationActive || isLoading,
              isNativeMeasuredNearBottom(geometry),
              NativeTimelineScrollReturnPolicy.returnedToBottom(
                liveDistanceToBottom: scrollDriver.distanceToBottomNow(), cachedNearBottom: viewportState.isAtBottom,
                threshold: ChatLayout.nearBottomResumeThreshold,
                draggedAwayFromBottom: nativeUserDraggedAwayFromBottom),
              scrollDriver.isPausedForUser || viewportState.followPaused || viewportState.liveRenderingFarFromBottom
        else { return }
        scrollDriver.submit(.userDragEnded(isAtBottom: true))
        unfreezeVisibleLiveTailIfNeeded(messages: messages, viewportState: viewportState)
        scrollDriver.submit(.streamContentGrew())
    }

    private func resumeNativeBottomFollowAfterUserReturn() {
        guard followGeneration else { return }
        scrollQuietWindow.reset()
        let messages = messagesProvider()
        var next = viewportState
        next.followPaused = false
        next.userDragging = false
        next.isAtBottom = true
        next.liveRenderingFarFromBottom = false
        next.showScrollToBottom = false
        scrollQuietWindow.reset()
        publishViewportState(next)
        unfreezeVisibleLiveTailIfNeeded(messages: messages, viewportState: next)
        if isGenerationActive || isLoading {
            scrollDriver.submit(.streamContentGrew())
        }
    }

    private func reanchorAfterViewportShrinkIfNeeded(
        previous: ChatSwiftUIScrollGeometry,
        current: ChatSwiftUIScrollGeometry,
        wasAtBottom: Bool
    ) {
        guard wasAtBottom,
              !viewportState.followPaused,
              previous.visibleHeight - current.visibleHeight > 2,
              current.contentHeight > current.visibleHeight + ChatLayout.bottomStickThreshold else { return }
        guard !isNativeScrollDriverActive else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            scrollPosition.scrollTo(id: ChatLayout.bottomAnchorID, anchor: .bottom)
        }
    }

    private func consumeExternalScrollToBottomTriggerIfNeeded(_ trigger: Int? = nil) {
        let currentTrigger = trigger ?? scrollToBottomTrigger
        guard currentTrigger != lastScrollToBottomTrigger else { return }
        lastScrollToBottomTrigger = currentTrigger
        requestBottom(source: scrollToBottomSource, keyboardToken: UInt64(currentTrigger))
    }

    private func requestBottom(source: NativeTimelineBottomIntentSource, keyboardToken: UInt64?) {
        if source == .composerFocus {
            let isPausedInHistory = viewportState.followPaused ||
                !viewportState.isAtBottom ||
                (isNativeScrollDriverActive && (scrollDriver.isPausedForUser || !scrollDriver.isAtBottomNow()))
            guard !isPausedInHistory else { return }
        }
        var next = viewportState
        next.followPaused = false
        next.userDragging = false
        next.isAtBottom = true
        next.liveRenderingFarFromBottom = false
        next.showScrollToBottom = false
        scrollQuietWindow.reset()
        publishViewportState(next)
        unfreezeVisibleLiveTailIfNeeded(messages: messagesProvider(), viewportState: next)
        guard !isNativeScrollDriverActive else {
            scrollDriver.submit(
                .explicitBottom(
                    source: source,
                    animated: source != .composerFocus,
                    keyboardToken: keyboardToken
                )
            )
            return
        }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            scrollPosition.scrollTo(id: ChatLayout.bottomAnchorID, anchor: .bottom)
        }
    }

    private func submitNativeScrollIntent(for event: ChatEvent, lagAllowance: CGFloat = 1, startsTurnStage: Bool = false) {
        guard isNativeScrollDriverActive else {
            submitNativeSwiftUIFallbackScrollIntent(for: event)
            return
        }
        switch event {
        case .conversationLoaded, .conversationSwitched:
            scrollDriver.submit(.conversationReset)
            scrollDriver.submit(.explicitBottom(source: .button, animated: false, keyboardToken: nil))
        case .branchChanged:
            scrollDriver.submit(.conversationReset)
        case .userMessageAppended:
            scrollDriver.submit(.explicitBottom(source: .button, animated: startsTurnStage && !reduceMotion, keyboardToken: nil))
        case .assistantStreamDelta:
            guard followGeneration else { return }
            scrollDriver.submit(.streamContentGrew(lagAllowance: lagAllowance))
        case .assistantStreamClosed, .toolCallStarted, .toolResultAppended,
             .awaitingToolApproval:
            if followGeneration,
               viewportState.isAtBottom || scrollDriver.isFollowingBottomOrKeyboardFocus || scrollDriver.isAtBottomNow() {
                scrollDriver.submit(.streamContentGrew())
            }
        case .generationCompleted, .generationFailed, .generationCancelled,
             .generationHandedOffToBackground:
            guard followGeneration else { return }
            scrollDriver.submit(.generationTerminated)
        case .settingsRefreshed, .historyPrepended:
            break
        }
    }

    private func updateGrowthFollowState(viewport: ChatViewportState? = nil, deferPinMutation: Bool = false) {
        let currentViewport = viewport ?? viewportState
        let sizeChangesPin = Self.shouldPinBottomOnSizeChanges(
            followGeneration: followGeneration,
            viewportState: currentViewport,
            driverPausedForUser: isNativeScrollDriverActive && scrollDriver.isPausedForUser,
            turnStagePushing: turnStage?.pushingRevision != nil
        )
        bottomPinState.setPinned(sizeChangesPin, deferred: deferPinMutation)
        let layoutPinsBottom = !nativeUserScrollActive && sizeChangesPin
        timelineGrowth.onContentGrew = { [weak scrollDriver] _ in
            scrollDriver?.syncBottomLockDuringLayoutIfNeeded()
        }
        timelineGrowth.setEnabled(!reduceMotion && layoutPinsBottom && currentViewport.isContentScrollable)
        scrollDriver.setLayoutBottomPinEnabled(layoutPinsBottom)
    }

    private func publishViewportState(_ next: ChatViewportState) {
        guard next != viewportState else { return }
        updateGrowthFollowState(viewport: next, deferPinMutation: true)
        viewportState = next
        onViewportStateChange(next)
    }

    private func handleNativeScrollFallback(
        _ reason: NativeTimelineScrollFallbackReason,
        shouldReplayBottom: Bool
    ) {
        guard nativeScrollFallbackReason == nil else { return }
        nativeScrollFallbackReplayToken &+= 1
        nativeScrollFallbackShouldReplayBottom = shouldReplayBottom
        nativeScrollFallbackReason = reason
        NativeTimelineScrollDiagnostics.logFallbackActivated(reason: reason)
    }

    private func handleNativeFallbackScrollPhase(_ phase: ScrollPhase) {
        switch phase {
        case .tracking, .interacting:
            nativeScrollFallbackReplayToken &+= 1
            nativeUserScrollActive = true
        case .idle:
            nativeUserScrollActive = false
        case .animating, .decelerating: break
        @unknown default: break
        }
    }

    private func submitNativeSwiftUIFallbackScrollIntent(for event: ChatEvent) {
        guard !isNativeScrollDriverActive else { return }
        switch event {
        case .conversationLoaded, .conversationSwitched:
            resetNativeSwiftUIFallbackViewportForConversationEntry()
            requestNativeSwiftUIFallbackBottom(animated: false)
        case .userMessageAppended:
            requestNativeSwiftUIFallbackBottom(animated: false)
        case .assistantStreamDelta, .assistantStreamClosed, .toolCallStarted, .toolResultAppended,
             .awaitingToolApproval, .generationCompleted, .generationFailed,
             .generationCancelled, .generationHandedOffToBackground:
            guard canRunStreamingSwiftUIFallback, canRunNativeSwiftUIFallbackBottomFollow else { return }
            requestNativeSwiftUIFallbackBottom(animated: false)
        case .branchChanged, .historyPrepended, .settingsRefreshed:
            break
        }
    }

    private var canRunStreamingSwiftUIFallback: Bool {
        !isNativeScrollDriverDesired || nativeScrollFallbackReason != nil
    }

    private var canRunNativeSwiftUIFallbackBottomFollow: Bool {
        viewportState.isAtBottom && !viewportState.followPaused && !nativeUserScrollActive
    }

    private func requestNativeSwiftUIFallbackBottom(animated: Bool) {
        guard !nativeUserScrollActive else { return }
        if animated {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                scrollPosition.scrollTo(id: ChatLayout.bottomAnchorID, anchor: .bottom)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition.scrollTo(id: ChatLayout.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func resetNativeSwiftUIFallbackViewportForConversationEntry() {
        nativeScrollFallbackReplayToken &+= 1
        nativeUserScrollActive = false
        var next = viewportState
        next.followPaused = false
        next.userDragging = false
        next.isAtBottom = true
        next.liveRenderingFarFromBottom = false
        next.showScrollToBottom = false
        scrollQuietWindow.reset()
        publishViewportState(next)
    }
}

private struct ChatConfigurationNoticeCard: View {
    let issue: ChatConfigurationIssue; let compact: Bool; let onPrimary: () -> Void; let onModelDefaults: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: localized(issue.title)).font(compact ? .subheadline.weight(.semibold) : .headline).foregroundStyle(AmberTheme.foreground)
                Text(verbatim: localized(issue.message)).font(.footnote).foregroundStyle(AmberTheme.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(localized(primaryTitle), action: onPrimary).buttonStyle(.borderedProminent).controlSize(.small).tint(AmberTheme.accent)
                if issue != .missingModel {
                    Button("选择模型", action: onModelDefaults).buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AmberTheme.borderSoft, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
    }

    private var primaryTitle: String {
        switch issue {
        case .missingAPIKey: "添加 API Key"
        case .invalidBaseURL: "修正服务商"
        case .missingModel: "选择模型"
        case .missingProvider: "配置服务商"
        case .providerDisabled: "启用服务商"
        case .unsupportedProvider: "切换服务商"
        case .codexNotSignedIn: "登录 Codex"
        case .chatGptSiwcNotSignedIn: "登录 ChatGPT"
        case .grokNotSignedIn: "登录 Grok"
        case .geminiNotSignedIn: "登录 Antigravity"
        }
    }
    private func localized(_ key: String) -> String { IOSAppLocalization.string(key, defaultValue: key) }
}

private struct HistoryRevealAnchor { let id: String; let position: UnitPoint }

/// Non-observable scroll quiet window controller that coalesces cross-band unfreeze
/// bursts while the user or scroll driver is actively sweeping across viewport distance bands.
@MainActor
private final class NativeTimelineScrollQuietWindow {
    static let quietIntervalSeconds: TimeInterval = 0.12

    private var lastBandChangeUptime: TimeInterval = 0
    private var pendingFlushWorkItem: DispatchWorkItem?

    var isInQuietWindow: Bool {
        guard lastBandChangeUptime > 0 else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastBandChangeUptime) < Self.quietIntervalSeconds
    }

    func markBandSweepTimestamp() {
        lastBandChangeUptime = ProcessInfo.processInfo.systemUptime
    }

    func recordBandSweep(_ flush: @escaping @MainActor () -> Void) {
        lastBandChangeUptime = ProcessInfo.processInfo.systemUptime
        scheduleFlush(flush)
    }

    func scheduleFlush(_ flush: @escaping @MainActor () -> Void) {
        pendingFlushWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFlushWorkItem = nil
            flush()
        }
        pendingFlushWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quietIntervalSeconds, execute: work)
    }

    func cancelPendingFlush() {
        pendingFlushWorkItem?.cancel()
        pendingFlushWorkItem = nil
    }

    func reset() {
        lastBandChangeUptime = 0
        pendingFlushWorkItem?.cancel()
        pendingFlushWorkItem = nil
    }
}

private struct UncheckedTimelineSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Quantizes continuous 120Hz `onScrollGeometryChange` samples into discrete viewport bands
/// so scrolling through history only triggers SwiftUI's geometry action on threshold crossings
/// (at-bottom, near-bottom, LOD far-from-bottom, scrollability, or viewport resize).
private struct QuantizedScrollGeometry: Equatable {
    enum DistanceBand: Equatable {
        case atBottom
        case nearBottom
        case midHistory
        case farFromBottom
    }

    let distanceBand: DistanceBand
    let isScrollable: Bool
    let visibleHeightBucket: Int
    let topInsetBucket: Int
    let bottomInsetBucket: Int

    init(
        distanceToBottom: CGFloat,
        visibleHeight: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) {
        let clampedVisible = max(1, visibleHeight)
        let nearThreshold = max(ChatLayout.bottomStickThreshold, NativeTimelineScrollCore.resumeEpsilon)
        let lodThreshold = max(
            ChatLayout.liveRenderingLODMinDistance,
            clampedVisible * ChatLayout.liveRenderingLODScreenFactor
        )
        if distanceToBottom <= ChatLayout.bottomStickThreshold {
            self.distanceBand = .atBottom
        } else if distanceToBottom <= nearThreshold {
            self.distanceBand = .nearBottom
        } else if distanceToBottom <= lodThreshold {
            self.distanceBand = .midHistory
        } else {
            self.distanceBand = .farFromBottom
        }
        self.isScrollable = contentHeight > clampedVisible + ChatLayout.bottomStickThreshold
        self.visibleHeightBucket = Int((clampedVisible * 2).rounded())
        self.topInsetBucket = Int((topInset * 2).rounded())
        self.bottomInsetBucket = Int((bottomInset * 2).rounded())
    }

    var representativeGeometry: ChatSwiftUIScrollGeometry {
        let visible = max(1, CGFloat(visibleHeightBucket) / 2)
        let nearThreshold = max(ChatLayout.bottomStickThreshold, NativeTimelineScrollCore.resumeEpsilon)
        let lodThreshold = max(
            ChatLayout.liveRenderingLODMinDistance,
            visible * ChatLayout.liveRenderingLODScreenFactor
        )
        let representativeDistance: CGFloat = switch distanceBand {
        case .atBottom: 0
        case .nearBottom: min(nearThreshold, ChatLayout.bottomStickThreshold + 1)
        case .midHistory: max(nearThreshold + 10, min(lodThreshold, nearThreshold + 50))
        case .farFromBottom: lodThreshold + 100
        }
        let representativeContent = isScrollable
            ? visible + ChatLayout.bottomStickThreshold + 100
            : visible
        return ChatSwiftUIScrollGeometry(
            distanceToBottom: representativeDistance,
            visibleHeight: visible,
            contentHeight: representativeContent,
            topInset: CGFloat(topInsetBucket) / 2,
            bottomInset: CGFloat(bottomInsetBucket) / 2
        )
    }
}

@MainActor
private final class NativeTimelineFrontendHintCache {
    private weak var previousUser: UIMessage?
    private var previousCount: Int?
    private var previousTurnSignature: Int?
    private var previousEpoch: UInt64?
    private var lastGenerativeSignature: Int?
    private var lastResult: IOSStreamingFrontendArtifact?

    func resolve(
        lastUser: UIMessage,
        messages: [UIMessage],
        generativeUiSetting: GenerativeUiSetting,
        generativeSignature: Int
    ) -> IOSStreamingFrontendArtifact? {
        // MiniApp continuation depends on the previous turn and tool use since the last user.
        // Ordinary text/output deltas do not change this decision.
        var turn = Hasher()
        var foundUser = false
        for message in messages.reversed() {
            if message === lastUser {
                foundUser = true
            } else if foundUser {
                turn.combine(ObjectIdentifier(message))
                if message.role == .user { break }
            } else {
                let parts = ChatPreparedMessageIdentityCache.shared.existingIdentity(for: message)?.cachedParts ?? message.parts
                for case let tool as UIMessagePart.Tool in parts {
                    let name = tool.toolName
                    if IOSMiniAppTools.names.contains(name) || name == BotCollaborationToolCatalog.sendMessageToolName
                        || name == BotCollaborationToolCatalog.createToolName {
                        turn.combine(name)
                    }
                }
            }
        }
        let signature = turn.finalize()
        let epoch = ChatTimelineUpdates.partMetadataMutationEpoch
        if previousUser === lastUser, previousCount == messages.count, previousEpoch == epoch,
           previousTurnSignature == signature,
           lastGenerativeSignature == generativeSignature {
            return lastResult
        }
        let result: IOSStreamingFrontendArtifact?
        if ChatRuntimeContextBuilder.miniAppTurnContext(in: messages) != nil {
            result = .miniApp
        } else {
            let requirement = GenerativeUiPlanner.shared.widgetRequirement(
                setting: generativeUiSetting,
                messages: [lastUser]
            )
            result = requirement.expectSlides ? .presentation : nil
        }
        previousUser = lastUser
        previousCount = messages.count
        previousTurnSignature = signature
        previousEpoch = epoch
        lastGenerativeSignature = generativeSignature
        lastResult = result
        return result
    }
}

@MainActor
private final class NativeTimelineProgressiveBackfillController {
    private var task: Task<Void, Never>?
    private var activeRevision: Int?
    var viewportAnchor: HistoryRevealAnchor?

    func schedule(revision: Int, operation: @escaping @MainActor () async -> Void) {
        if activeRevision == revision, task != nil { return }
        cancel()
        activeRevision = revision
        task = Task { @MainActor [weak self] in
            await operation()
            if self?.activeRevision == revision {
                self?.task = nil
                self?.activeRevision = nil
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        activeRevision = nil
    }
}

/// Non-observable owner for single-flight SQLite older-page loads and live
/// boundary position sampling so scroll geometry updates never invalidate SwiftUI.
@MainActor
private final class NativeTimelineOlderPageController {
    private var task: Task<Void, Never>?
    private var latestRelativeTopByBoundaryID: [String: CGFloat] = [:]

    func recordBoundaryPosition(id: String, relativeTop: CGFloat) {
        latestRelativeTopByBoundaryID[id] = relativeTop
    }

    func latestBoundaryRelativeTop(for id: String) -> CGFloat? {
        latestRelativeTopByBoundaryID[id]
    }

    func start(_ operation: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            await operation()
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        latestRelativeTopByBoundaryID.removeAll()
    }
}

private struct ChatTurnStageAnchorObserverModifier: ViewModifier {
    let isAnchor: Bool
    let onTopChanged: (CGFloat) -> Void
    @State private var needsObserverHost: Bool

    init(isAnchor: Bool, onTopChanged: @escaping (CGFloat) -> Void) {
        self.isAnchor = isAnchor
        self.onTopChanged = onTopChanged
        _needsObserverHost = State(initialValue: isAnchor)
    }

    func body(content: Content) -> some View {
        Group {
            if needsObserverHost || isAnchor {
                content.onGeometryChange(for: CGFloat?.self) { proxy in
                    guard isAnchor else { return nil }
                    return proxy.frame(in: .named(ChatTurnStage.coordinateSpace)).minY
                } action: { top in
                    guard let top else { return }
                    onTopChanged(top)
                }
            } else {
                content
            }
        }
        .onChange(of: isAnchor, initial: true) { _, anchor in
            if anchor && !needsObserverHost { needsObserverHost = true }
        }
    }
}

@MainActor
private final class NativeTimelineScrollPositionController {
    var scrollToHandler: ((String, UnitPoint?) -> Void)?

    func scrollTo(id: String, anchor: UnitPoint? = nil) {
        scrollToHandler?(id, anchor)
    }
}

private struct NativeTimelineScrollPositionModifier: ViewModifier {
    let controller: NativeTimelineScrollPositionController
    @State private var scrollPosition = ScrollPosition()

    func body(content: Content) -> some View {
        let _ = {
            controller.scrollToHandler = { id, anchor in
                scrollPosition.scrollTo(id: id, anchor: anchor)
            }
        }()
        content
            .scrollPosition($scrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
    }
}

private extension View {
    func nativeTimelineScrollPosition(_ controller: NativeTimelineScrollPositionController) -> some View {
        modifier(NativeTimelineScrollPositionModifier(controller: controller))
    }
}

private enum ChatListSnapshotBuilder {
    static func renderIdentityForRow(_ row: ChatMessageRowModel, renderState: ChatRenderState) -> String { row.messageId }
}
