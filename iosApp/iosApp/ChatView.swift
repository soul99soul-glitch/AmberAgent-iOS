import SwiftUI
import Shared
import UIKit
import UniformTypeIdentifiers
import PhotosUI

struct ChatView: View {

    let settingsStore: SettingsStore
    let sharedSettings: IOSSharedSettingsStore
    let documentStore: DocumentAccessStore?
    let workspaceStore: IOSWorkspaceStore
    let activityStore: IOSSubAgentActivityStore
    let webMountController: IOSWebMountController
    let initialMessageAnchor: ChatMessageAnchor?
    @State var viewModel: ChatViewModel
    @State var browserState = ChatBrowserStateBox()
    @State var attachmentPickerState = ChatAttachmentPickerStateBox()
    @State var composerState: ChatComposerStateBox
    @State var shellState = ChatViewShellStateBox()
    @State private var personalContextPicker = IOSPersonalContextPickerCoordinator.shared
    @State private var artifactPinHandler = ChatArtifactPinHandler()
    @State private var toolUndoHandler = ChatToolUndoHandler()
    @Environment(RouterPath.self)  var router
    private var followGeneration: Bool { IOSChatRenderPreferences.shared.followGeneration }
    @State var scrollToBottomState = ChatScrollToBottomState()
    @State var timelineScrollActivity = ChatTimelineScrollActivityState()
    @State var latestViewportState = ChatViewportStateBox()
    @State var composerInputController = ComposerInputController()
    @State var liveSummaryState = ChatLiveSummaryState()
    @State var timelineActivityBox = ChatTimelineActivityBox()
    @State var summaryHistoryCache = ChatListSummaryHistoryCache()
    @State var taskCountCache = ChatTaskCountCache()
    @State var artifactShelf = ChatArtifactShelfBox()
    /// 产物架索引的正文图片与生成式 UI 解析缓存；引用类型，命中与淘汰不触发视图刷新。
    @State var artifactContentCache = ConversationArtifactContentCache()
    @State var artifactIndexController = ChatArtifactIndexTaskController()
    @State var dockTapRegions = ChatDockTapRegions()
    @State var topBarDynamicSignals = ChatTopBarDynamicSignalController()
    @State var voiceCallSession = VoiceCallSession.appSession
    @Environment(IOSConversationStore.self)  var conversationStore
    @Environment(ConversationActivityCenter.self) var conversationActivityCenter
    @Environment(\.accessibilityReduceMotion)  var reduceMotion
    @Environment(\.scenePhase)  var scenePhase

    var composerStopRequestId: String? {
        get { shellState.composerStopRequestId }
        nonmutating set { shellState.composerStopRequestId = newValue }
    }
    var observedJevSummaryRunIds: [String: String] {
        get { shellState.observedJevSummaryRunIds }
        nonmutating set { shellState.observedJevSummaryRunIds = newValue }
    }
    var personalContextPhotoItems: [PhotosPickerItem] {
        get { shellState.personalContextPhotoItems }
        nonmutating set { shellState.personalContextPhotoItems = newValue }
    }
    var personalContextPhotoLoadID: UUID? {
        get { shellState.personalContextPhotoLoadID }
        nonmutating set { shellState.personalContextPhotoLoadID = newValue }
    }
    var scrollToBottomTrigger: Int {
        get { shellState.scrollToBottomTrigger }
        nonmutating set { shellState.scrollToBottomTrigger = newValue }
    }
    /// iPhone Duo 外屏右侧竖条是否承载了返回 / 新对话等操作。
    var sideRailActive: Bool {
        get { shellState.sideRailActive }
        nonmutating set { shellState.sideRailActive = newValue }
    }
    var scrollToBottomSource: NativeTimelineBottomIntentSource {
        get { shellState.scrollToBottomSource }
        nonmutating set { shellState.scrollToBottomSource = newValue }
    }
    var chatSize: CGSize {
        get { shellState.chatSize }
        nonmutating set { shellState.chatSize = newValue }
    }
    var requestedMessageAnchor: ChatMessageAnchor? {
        get { shellState.requestedMessageAnchor }
        nonmutating set { shellState.requestedMessageAnchor = newValue }
    }
    var islandPresentation: ChatIslandPresentation? {
        get { shellState.islandPresentation }
        nonmutating set { shellState.islandPresentation = newValue }
    }
    var islandHoldToken: Int {
        get { shellState.islandHoldToken }
        nonmutating set { shellState.islandHoldToken = newValue }
    }
    var chatListSummary: ChatListSummarySnapshot {
        get { shellState.chatListSummary }
        nonmutating set { shellState.chatListSummary = newValue }
    }
    var artifactShelfDismissRevision: Int {
        get { shellState.artifactShelfDismissRevision }
        nonmutating set { shellState.artifactShelfDismissRevision = newValue }
    }
    var failureNoticeToken: Int {
        get { shellState.failureNoticeToken }
        nonmutating set { shellState.failureNoticeToken = newValue }
    }
    var showsTaskFailure: Bool {
        get { shellState.showsTaskFailure }
        nonmutating set { shellState.showsTaskFailure = newValue }
    }
    var failureMessageID: String? {
        get { shellState.failureMessageID }
        nonmutating set { shellState.failureMessageID = newValue }
    }
    var topBarRecoverableFailureReason: String? {
        get { shellState.topBarRecoverableFailureReason }
        nonmutating set { shellState.topBarRecoverableFailureReason = newValue }
    }
    var artifactShelfStripHeight: CGFloat {
        get { shellState.artifactShelfStripHeight }
        nonmutating set { shellState.artifactShelfStripHeight = newValue }
    }
    var messageEditDraft: ChatMessageEditDraft? {
        get { shellState.messageEditDraft }
        nonmutating set { shellState.messageEditDraft = newValue }
    }
    var pendingDeleteMessageId: String? {
        get { shellState.pendingDeleteMessageId }
        nonmutating set { shellState.pendingDeleteMessageId = newValue }
    }
    var isPresentingDuetTasks: Bool {
        get { shellState.isPresentingDuetTasks }
        nonmutating set { shellState.isPresentingDuetTasks = newValue }
    }
    var isPresentingDuetWorkspace: Bool {
        get { shellState.isPresentingDuetWorkspace }
        nonmutating set { shellState.isPresentingDuetWorkspace = newValue }
    }
    var isPresentingPersonaStudio: Bool {
        get { shellState.isPresentingPersonaStudio }
        nonmutating set { shellState.isPresentingPersonaStudio = newValue }
    }
    var isPresentingEmbodimentHome: Bool {
        get { shellState.isPresentingEmbodimentHome }
        nonmutating set { shellState.isPresentingEmbodimentHome = newValue }
    }
    var isPresentingCloudGatewaySettings: Bool {
        get { shellState.isPresentingCloudGatewaySettings }
        nonmutating set { shellState.isPresentingCloudGatewaySettings = newValue }
    }
    var editingSpecialistBot: SpecialistBot? {
        get { shellState.editingSpecialistBot }
        nonmutating set { shellState.editingSpecialistBot = newValue }
    }
    var isPresentingCreateSpecialistBot: Bool {
        get { shellState.isPresentingCreateSpecialistBot }
        nonmutating set { shellState.isPresentingCreateSpecialistBot = newValue }
    }
    var multiDeviceSettingsInitialTab: AmberMultiDeviceTab? {
        get { shellState.multiDeviceSettingsInitialTab }
        nonmutating set { shellState.multiDeviceSettingsInitialTab = newValue }
    }
    var duetSelectedToolTarget: ToolDetailTarget? {
        get { shellState.duetSelectedToolTarget }
        nonmutating set { shellState.duetSelectedToolTarget = newValue }
    }
    var selectedVoiceCallSheet: VoiceCallTranscriptSheetTarget? {
        get { shellState.selectedVoiceCallSheet }
        nonmutating set { shellState.selectedVoiceCallSheet = newValue }
    }
    var activeMacApprovalCard: MacGatewayApprovalCardItem? {
        get { shellState.activeMacApprovalCard }
        nonmutating set { shellState.activeMacApprovalCard = newValue }
    }
    var isPresentingRemoteScreenPeek: Bool {
        get { shellState.isPresentingRemoteScreenPeek }
        nonmutating set { shellState.isPresentingRemoteScreenPeek = newValue }
    }
    var remoteScreenPeekTargetDeviceId: String? {
        get { shellState.remoteScreenPeekTargetDeviceId }
        nonmutating set { shellState.remoteScreenPeekTargetDeviceId = newValue }
    }
    private var lastSyncedSwitchRevision: Int? {
        get { shellState.lastSyncedSwitchRevision }
        nonmutating set { shellState.lastSyncedSwitchRevision = newValue }
    }
    private var lastSyncedCurrentRevision: Int? {
        get { shellState.lastSyncedCurrentRevision }
        nonmutating set { shellState.lastSyncedCurrentRevision = newValue }
    }
    private var needsAppearRefreshWhenIdle: Bool {
        get { shellState.needsAppearRefreshWhenIdle }
        nonmutating set { shellState.needsAppearRefreshWhenIdle = newValue }
    }

    init(
        settingsStore: SettingsStore,
        sharedSettings: IOSSharedSettingsStore = IOSSharedSettingsStore(),
        localToolExecutor: IOSLocalToolExecutor? = nil,
        documentStore: DocumentAccessStore? = nil,
        workspaceStore: IOSWorkspaceStore = .shared,
        viewModel: ChatViewModel? = nil,
        initialMessageAnchor: ChatMessageAnchor? = nil,
        activityStore: IOSSubAgentActivityStore = .shared,
        webMountController: IOSWebMountController = .shared,
        initialComposerState: ChatComposerLocalState = ChatComposerLocalState()
    ) {
        self.settingsStore = settingsStore
        self.sharedSettings = sharedSettings
        self.documentStore = documentStore
        self.workspaceStore = workspaceStore
        self.activityStore = activityStore
        self.webMountController = webMountController
        self.initialMessageAnchor = initialMessageAnchor
        let resolvedViewModel = viewModel ?? ChatViewModel(
            settingsStore: settingsStore,
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor
        )
        self._viewModel = State(
            initialValue: resolvedViewModel
        )
        self._composerState = State(initialValue: ChatComposerStateBox(initialComposerState))
    }

    var activeSpecialistBot: SpecialistBot? {
        SpecialistBotStore.shared.findByConversationId(currentConversationIdString)
    }

    private var specialistBotSlotCount: Int {
        1 + SpecialistBotStore.shared.list().count
    }

    private var activeSpecialistBotSlotIndex: Int {
        guard let active = activeSpecialistBot,
              let idx = SpecialistBotStore.shared.list().firstIndex(where: { $0.id == active.id }) else {
            return 0
        }
        return idx + 1
    }

    fileprivate var runningConversationIdSet: Set<String> {
        var ids = Set<String>()
        for run in viewModel.runRegistry.allRuns where run.hasActiveOrQueuedTask || run.state.isLoading {
            if let hex = run.state.conversationId?.toHexDashString().lowercased() {
                ids.insert(hex)
            }
        }
        return ids
    }

    var isCloudHostActive: Bool {
        activeSpecialistBot == nil && MacGatewayStore.shared.connection != nil && MacGatewayStore.shared.isCloudMainDialogueSelected
    }

    var topBarContentClearance: CGFloat {
        ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension
            + artifactShelfStripHeight - ChatTopBarLayout.toolbarHeight
    }

    var isAnyModalSheetPresented: Bool {
        isAnyFloatingSheetPresented
    }

    var isAnyFloatingSheetPresented: Bool {
        composerState.isModelSheetPresented
            || messageEditDraft != nil
            || browserState.showWebMountDesktopBackends
            || personalContextPreviewBinding.wrappedValue != nil
            || isPresentingDuetTasks
            || isPresentingDuetWorkspace
            || isPresentingCreateSpecialistBot
            || editingSpecialistBot != nil
            || isPresentingEmbodimentHome
            || isPresentingPersonaStudio
            || isPresentingCloudGatewaySettings
            || duetSelectedToolTarget != nil
            || selectedVoiceCallSheet != nil
            || isPresentingRemoteScreenPeek
            || activeMacApprovalCard != nil
    }

    var body: some View {
        let _ = ChatRenderProbe.record("chat-view-body")
        let _ = { toolUndoHandler.viewModel = viewModel }()
        let _ = { artifactPinHandler.action = pinArtifactSnippet }()
        ChatTopBarShellLeaf(owner: self) {
            ChatDialogueCanvasLeaf(owner: self)
        }
        .modifier(ChatGeometryAndTapModifier(owner: self))
        .modifier(ChatBottomComposerInsetModifier(owner: self))
        .modifier(ChatSheetsAndPickersModifier(owner: self))
        .modifier(ChatUnderlyingSheetEnvironmentModifier(owner: self))
        .environment(\.chatToolUndoHandler, toolUndoHandler)
        .modifier(ChatSideRailModifier(owner: self))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .background {
            ChatLifecycleObserversLeaf(owner: self)
        }
    }

    fileprivate var personalContactPickerPresented: Binding<Bool> {
        Binding(
            get: {
                personalContextPicker.activeRequest?.kind == .contacts &&
                    personalContextPicker.preview == nil
            },
            set: { presented in
                if !presented,
                   personalContextPicker.activeRequest?.kind == .contacts,
                   personalContextPicker.preview == nil {
                    personalContextPicker.cancelActiveRequest()
                }
            }
        )
    }

    fileprivate var personalPhotoPickerPresented: Binding<Bool> {
        Binding(
            get: {
                personalContextPicker.activeRequest?.kind == .photos &&
                    personalContextPicker.preview == nil &&
                    !personalContextPicker.isLoading
            },
            set: { presented in
                if !presented,
                   personalContextPicker.activeRequest?.kind == .photos,
                   personalContextPicker.preview == nil,
                   !personalContextPicker.isLoading,
                   personalContextPhotoItems.isEmpty {
                    personalContextPicker.cancelActiveRequest()
                }
            }
        )
    }

    fileprivate var personalJournalingPickerPresented: Binding<Bool> {
        Binding(
            get: {
                personalContextPicker.activeRequest?.kind == .journaling &&
                    personalContextPicker.preview == nil &&
                    !personalContextPicker.isLoading
            },
            set: { presented in
                if !presented,
                   personalContextPicker.activeRequest?.kind == .journaling,
                   personalContextPicker.preview == nil,
                   !personalContextPicker.isLoading {
                    personalContextPicker.cancelActiveRequest()
                }
            }
        )
    }

    fileprivate var personalContextPreviewBinding: Binding<IOSPersonalContextPreview?> {
        Binding(
            get: { personalContextPicker.preview },
            set: { preview in
                if preview == nil,
                   personalContextPicker.preview != nil {
                    personalContextPicker.cancelActiveRequest()
                }
            }
        )
    }

    fileprivate func handleChatAppear() {
        // 绑定 store（@Environment 在 init 里不可用，故在 onAppear 注入）。
        let storeChanged = viewModel.conversationStore !== conversationStore
        if storeChanged {
            viewModel.conversationStore = conversationStore
        }
        let decision = ChatAppearReloadDecision.resolve(
            storeChanged: storeChanged,
            lastSyncedSwitchRevision: lastSyncedSwitchRevision,
            currentSwitchRevision: conversationStore.conversationSwitchedRevision,
            lastSyncedCurrentRevision: lastSyncedCurrentRevision,
            currentRevision: conversationStore.currentRevision
        )
        switch decision {
        case .fullInitialLoad:
            if lastSyncedSwitchRevision == nil {
                reloadChatFromStore(reason: .initialLoad)
            } else {
                handleConversationSwitch(forceReload: storeChanged)
            }
        case .incrementalRefresh:
            needsAppearRefreshWhenIdle = true
        case .skipReload:
            break
        }
        updateSpecialistBotReadState()
        handleBackgroundContentLanded()
        repairCurrentChatModelIfNeeded()
        if let handoff = IOSWebMountContentHandoffStore.shared.consumeChatHandoff() {
            viewModel.inputText = handoff.chatPrompt
            viewModel.selectedFileContextError = nil
        }
    }

    func handleConversationSwitch(forceReload: Bool = false) {
        guard viewModel.conversationStore === conversationStore,
              forceReload || lastSyncedSwitchRevision != conversationStore.conversationSwitchedRevision else { return }
        composerState.localPendingReplyTo = nil
        composerState.scopedCloudReply = nil
        _ = composerState.takeUnifiedMacTarget()
        composerStopRequestId = nil
        artifactIndexController.cancel()
        activeMacApprovalCard = nil
        requestedMessageAnchor = nil
        islandHoldToken &+= 1
        islandPresentation = nil
        scrollToBottomState.setVisibleImmediately(false)
        latestViewportState.value = ChatViewportState()
        reloadChatFromStore(reason: .conversationSwitch)
        updateSpecialistBotReadState()
        handleBackgroundContentLanded()
    }

    private func reloadChatFromStore(reason: ChatMessageUpdateReason) {
        viewModel.reloadFromStore(reason: reason)
        lastSyncedSwitchRevision = conversationStore.conversationSwitchedRevision
        needsAppearRefreshWhenIdle = isHistoryRefreshBlocked
        if !needsAppearRefreshWhenIdle {
            lastSyncedCurrentRevision = conversationStore.currentRevision
        }
        refreshChatListSummary(resetTitleSeed: reason != .branchChange)
    }

    fileprivate var isHistoryRefreshBlocked: Bool {
        viewModel.isGenerationActive || viewModel.isLoading || viewModel.currentRun.state.routingTail != nil
    }

    fileprivate func updateSpecialistBotReadState() {
        let store = SpecialistBotStore.shared
        store.rememberMainConversationIfApplicable(currentConversationIdString)
        let isViewingChat = scenePhase == .active && composerState.activeDuetTab == .chat
        store.setActiveViewedConversation(isViewingChat ? currentConversationIdString : nil)
        updatePeerPreviewVisibility()
    }

    fileprivate var peerPreviewOccluded: Bool {
        isAnyModalSheetPresented || browserState.expandedWebMountSessionId != nil || isCloudHostActive || composerState.isAttachExpanded
    }

    fileprivate func updatePeerPreviewVisibility() {
        MacGatewayStore.shared.peerScreenPreviewController.updateVisibility(
            conversationId: currentConversationIdString,
            isChatTabVisible: composerState.activeDuetTab == .chat && !isCloudHostActive,
            isAppForeground: scenePhase == .active,
            isOccluded: peerPreviewOccluded
        )
    }

    @MainActor
    func selectSpecialistBotConversation(_ bot: SpecialistBot) async {
        SpecialistBotStore.shared.rememberMainConversationIfApplicable(currentConversationIdString)
        guard let targetUuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId) else {
            return
        }
        guard conversationStore.currentConversation?.id != targetUuid else {
            updateSpecialistBotReadState()
            return
        }
        guard viewModel.prepareForConversationChange(to: targetUuid) else { return }
        let revision = conversationStore.conversationSwitchedRevision
        _ = await conversationStore.ensureAndSelectConversation(id: targetUuid, title: bot.name) {
            !Task.isCancelled
                && conversationStore.conversationSwitchedRevision == revision
                && SpecialistBotStore.shared.findById(bot.id) != nil
        }
    }

    @MainActor
    func selectMainPersonaConversation(excluding excludedId: String? = nil) async {
        let store = SpecialistBotStore.shared
        let revision = conversationStore.conversationSwitchedRevision
        func canSelect() -> Bool {
            !Task.isCancelled && conversationStore.conversationSwitchedRevision == revision
        }
        func isMainCandidate(_ id: String) -> Bool {
            id.caseInsensitiveCompare(excludedId ?? "") != .orderedSame
                && !store.isSpecialistBotConversation(id)
        }
        // 1. Prefer remembered non-bot main conversation ID if still available.
        if let remembered = store.mainConversationId,
           isMainCandidate(remembered),
           let uuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(remembered) {
            if conversationStore.currentConversation?.id == uuid {
                return
            }
            guard viewModel.prepareForConversationChange(to: uuid) else { return }
            if await conversationStore.selectConversationIfAvailable(id: uuid, commitIf: canSelect) {
                return
            }
        }
        // 2. Fall back to the latest non-bot conversation summary (preserving all history).
        guard canSelect() else { return }
        if let fallback = conversationStore.summaries.first(where: { summary in
            isMainCandidate(summary.id.toHexDashString())
        }) {
            guard viewModel.prepareForConversationChange(to: fallback.id) else { return }
            if await conversationStore.selectConversationIfAvailable(id: fallback.id, commitIf: canSelect) {
                return
            }
        }
        // Do not reuse an empty conversation owned by a bot.
        guard canSelect(), viewModel.prepareForConversationChange(to: nil) else { return }
        await conversationStore.newConversation(commitIf: canSelect)
    }

    @MainActor
    func swipeSpecialistBotSlot(delta: Int) async {
        let bots = SpecialistBotStore.shared.list()
        let slotCount = 1 + bots.count
        guard slotCount > 1 else { return }
        let currentIndex = activeSpecialistBotSlotIndex
        let nextIndex = (currentIndex + delta + slotCount) % slotCount
        guard nextIndex != currentIndex else { return }
        if nextIndex == 0 {
            await selectMainPersonaConversation()
        } else {
            let botIndex = nextIndex - 1
            if bots.indices.contains(botIndex) {
                await selectSpecialistBotConversation(bots[botIndex])
            }
        }
    }

    fileprivate func handleBackgroundJobTerminated(_ event: IOSChatBackgroundJobTerminalEvent) {
        guard let currentConversationId = currentConversationIdString,
              event.conversationId == currentConversationId else { return }
        handleBackgroundContentLanded(forceReload: true)
        _ = viewModel.reconcileOrphanSteerQueueIfIdle(state: viewModel.currentRun.state)
    }

    /// 后台生成/工具回填落盘后的定向上屏:三重门控,绝不打扰进行中的前台流式,
    /// 也绝不因别的会话的后台完成而重灌当前会话。
    fileprivate func handleBackgroundContentLanded(forceReload: Bool = false) {
        guard lastSyncedSwitchRevision == conversationStore.conversationSwitchedRevision,
              let currentId = conversationStore.currentConversation?.id else { return }
        let idString = String(describing: currentId)
        let hasPendingContent = conversationStore.pendingBackgroundContentConversationIds.contains(idString)
        guard hasPendingContent || forceReload || needsAppearRefreshWhenIdle else { return }
        // 前台生成中不动 messages,也**不消费**——收尾事件会带着未消费的 pending 再进来。
        guard !isHistoryRefreshBlocked else { return }
        if hasPendingContent {
            conversationStore.consumeBackgroundContentNotification(for: idString)
        } else if !forceReload && conversationStore.currentMessages.elementsEqual(viewModel.messages, by: { $0 === $1 }) {
            // A foreground persistence write can advance the store without changing the displayed messages.
            lastSyncedCurrentRevision = conversationStore.currentRevision
            needsAppearRefreshWhenIdle = false
            return
        }
        // .branchChange:语义=消息树被外部改写;affectsViewport=false 不发滚动命令;
        // 且会清 contentHashCache——后台工具回填正是「同 id 原地变更」路径,必须清。
        reloadChatFromStore(reason: .branchChange)
    }

    private func handleMessageUpdateSignal(_ signal: ChatMessageUpdateSignal) {
        if signal.event == .assistantStreamDelta {
            refreshStreamingChatListSummary()
        } else {
            refreshChatListSummary(
                resetTitleSeed: signal.event == .conversationLoaded ||
                    signal.event == .conversationSwitched ||
                    signal.event == .branchChanged
            )
        }
        // 后台内容若在本轮前台生成期间落盘,门控当时跳过且未消费;收尾时补查上屏。
        switch signal.event {
        case .generationFailed:
            failureNoticeToken &+= 1
            let token = failureNoticeToken
            showsTaskFailure = true
            let failure = viewModel.messages.last(where: ChatViewModel.isLocalGenerationError)
            failureMessageID = failure.map(ChatMessageProjector.messageId(for:))
            topBarRecoverableFailureReason = failure.flatMap {
                ChatTopBarDynamicSignalController.recoverableFailureReason(from: $0.toText())
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, failureNoticeToken == token else { return }
                showsTaskFailure = false
            }
            handleBackgroundContentLanded()
        case .generationCompleted:
            failureMessageID = nil
            let completedRevision = viewModel.messageUpdateSignal.revision
            handleBackgroundContentLanded()
            updateLatestTurnArtifactForDynamicDock()
            if viewModel.messageUpdateSignal.revision == completedRevision {
                updateAfterglowForDynamicDock()
            }
        case .generationCancelled:
            handleBackgroundContentLanded()
        case .conversationLoaded, .conversationSwitched, .branchChanged, .userMessageAppended:
            failureNoticeToken &+= 1
            showsTaskFailure = false
            failureMessageID = nil
            if signal.event == .userMessageAppended {
                topBarDynamicSignals.noteUserSentMessage()
            } else {
                topBarDynamicSignals.clearDewdrop()
                topBarDynamicSignals.clearAfterglow()
                topBarDynamicSignals.recordLatestTurnArtifact(nil)
            }
        default:
            break
        }
        if signal.event != .assistantStreamDelta { syncIslandPresentation() }
    }

    fileprivate func handleComposerFocusStarted() {
        guard Self.shouldFollowBottomOnComposerFocus(viewportState: latestViewportState.value) else { return }
        // Route to the mounted timeline without invalidating the entire chat on keyboard focus.
        if let focus = viewModel.timelineUpdates.onComposerFocus {
            focus()
        } else {
            scrollToBottomSource = .composerFocus
            scrollToBottomTrigger &+= 1
        }
    }

    static func shouldFollowBottomOnComposerFocus(viewportState: ChatViewportState) -> Bool {
        viewportState.isAtBottom && !viewportState.followPaused
    }

    fileprivate func handleSharedSettingsRevisionChange() {
        repairCurrentChatModelIfNeeded()
        viewModel.bumpMessageRevision(reason: .settingsRefresh)
        // 关闭/开启生成式 UI 后，产物架与气泡同步增减 HTML 条目。
        refreshArtifactShelf(reason: .settingsRefresh)
    }

    fileprivate func userVisibleAlert(_ error: IOSUserVisibleError) -> Alert {
        Alert(
            title: Text(error.title),
            message: Text(error.message),
            dismissButton: .default(Text("好")) { conversationStore.clearUserVisibleError() }
        )
    }

    fileprivate func userVisibleErrorBinding(editingMessage: Bool) -> Binding<IOSUserVisibleError?> {
        Binding(
            get: { (messageEditDraft != nil) == editingMessage ? conversationStore.lastUserVisibleError : nil },
            set: { newValue in
                if newValue == nil {
                    conversationStore.clearUserVisibleError()
                }
            }
        )
    }

    fileprivate var pendingDeleteMessageBinding: Binding<Bool> {
        Binding(
            get: { pendingDeleteMessageId != nil },
            set: { if !$0 { pendingDeleteMessageId = nil } }
        )
    }

    var currentConversationIdString: String? {
        viewModel.currentConversationId?.toHexDashString()
    }

    var jevSummaryRunId: String? {
        if let currentRunId = viewModel.currentConversationRunId { return currentRunId }
        guard let conversationId = currentConversationIdString else { return nil }
        return observedJevSummaryRunIds[conversationId]
    }

    fileprivate func rememberJevSummaryRun(_ runId: String?) {
        guard let runId, let conversationId = currentConversationIdString else { return }
        observedJevSummaryRunIds[conversationId] = runId
    }

    @MainActor
    func openSubAgentSourceConversation(_ sourceConversationId: String) async -> Bool {
        guard let uuid = UUID(uuidString: sourceConversationId) else { return false }
        let conversationId = KotlinUuid.companion.parse(
            uuidString: uuid.uuidString.lowercased()
        )
        guard let summary = conversationStore.allSummaries.first(where: {
            $0.id.toHexDashString().caseInsensitiveCompare(sourceConversationId) == .orderedSame
        }) else {
            return false
        }
        if conversationStore.currentConversation?.id == summary.id {
            return true
        }
        let selectionRevision = conversationStore.conversationSwitchedRevision

        // Child transcripts are not promoted into the main chat selection. Load
        // once to prove the target still exists, then route to the read-only
        // child transcript just like the app-level conversation deep link.
        let isChildConversation = !conversationStore.summaries.contains(where: {
            $0.id == summary.id
        })
        guard await conversationStore.conversationExists(id: conversationId),
              !Task.isCancelled,
              conversationStore.conversationSwitchedRevision == selectionRevision else {
            return false
        }
        if isChildConversation {
            router.navigate(to: .subAgentConversation(id: summary.id.toHexDashString()))
            return true
        }

        guard viewModel.prepareForConversationChange(to: conversationId) else { return false }
        if conversationStore.currentConversation?.id != conversationId {
            guard await conversationStore.selectConversationIfAvailable(
                id: conversationId,
                commitIf: {
                    !Task.isCancelled &&
                    conversationStore.conversationSwitchedRevision == selectionRevision
                }
            ) else {
                return false
            }
        }
        return !Task.isCancelled && conversationStore.currentConversation?.id == conversationId
    }

    var attachmentGlassPanel: some View {
        ComposerAttachmentGlassPanel(
            onCamera: presentCamera,
            onPhotos: presentPhotosPicker,
            onFiles: presentFileImporter,
            onDismiss: { composerState.isAttachExpanded = false }
        )
    }

    var chatImageAttachmentStatus: ComposerAttachmentStatus? {
        let isRemote = isCloudMainDialogueActive || isUnifiedMacDelegationTargeted
        switch viewModel.attachmentValidationState(isRemoteTarget: isRemote) {
        case .blocked(let message):
            return .warning(message)
        case .fallback:
            return .muted(
                IOSAppLocalization.string(
                    "当前模型不支持图片，将先用视觉模型识别后再发送",
                    defaultValue: "当前模型不支持图片，将先用视觉模型识别后再发送"
                ),
                systemImage: "wand.and.stars"
            )
        case .ready, .none:
            return nil
        }
    }

    fileprivate var sideRailTopItems: [AmberSideRailItem] {
        [
            AmberSideRailItem(id: "back", systemImage: hasSidebarAtRoot ? "sidebar.left" : "line.3.horizontal",
                              accessibilityLabel: hasSidebarAtRoot ? "显示会话列表" : "空间与历史") {
                handleBackTap()
            },
            AmberSideRailItem(id: "new-chat", systemImage: "square.and.pencil", accessibilityLabel: "新建聊天") {
                Task { await viewModel.startNewConversation() }
            },
        ]
    }

    /// 竖条底部放拇指最常用的一个动作：生成中可停止，否则在离开底部时回到最新。
    fileprivate var sideRailBottomItems: [AmberSideRailItem] {
        if viewModel.isGenerationActive {
            return [AmberSideRailItem(id: "stop", systemImage: "stop.fill", accessibilityLabel: "停止生成",
                                      tint: AmberTheme.accentRed) { viewModel.cancelGeneration() }]
        }
        guard sideRailActive, scrollToBottomState.isVisible, chatListSummary.hasMessages else { return [] }
        return [AmberSideRailItem(id: "scroll-bottom", systemImage: "arrow.down", accessibilityLabel: "回到最新") {
            scrollToBottomSource = .button
            scrollToBottomTrigger &+= 1
        }]
    }

    /// 双栏详情栏根：聊天页没有上一页可返回，返回键改为收放会话侧栏。
    private var hasSidebarAtRoot: Bool { router.showsSidebarControl && router.path.isEmpty }

    /// 启动引导尚未走完（历史未读上来）且当前无可见内容：用骨架占位。
    /// 一旦 `isBootstrapped` 为真（成功或失败都算结束）就立即让位给真实时线。
    fileprivate var awaitsConversationBootstrap: Bool {
        !conversationStore.isBootstrapped
            && !viewModel.isLoading
            && !chatListSummary.hasMessages
    }

    /// 顶栏 / 外屏竖条的返回键共用同一套语义，避免两处各自推断根在哪。
    private func handleBackTap() {
        if hasSidebarAtRoot {
            router.goBack()
        } else {
            isPresentingDuetWorkspace = true
        }
    }

    /// 单流陪伴对话中的「✦ 新话题」入口：将前序活跃轮次就地封存为一个 Episode 并插入轻量分割线，
    /// 不清空历史滚屏；仅当尚无会话实体时才初始化新会话。
    func startNewChatTopic() {
        guard conversationStore.currentConversation != nil else {
            Task { await viewModel.startNewConversation() }
            return
        }
        if viewModel.startNewEpisode() {
            refreshChatListSummary()
            syncIslandPresentation()
            latestViewportState.value.followPaused = false
            scrollToBottomSource = .button
            scrollToBottomTrigger &+= 1
        }
    }

    fileprivate func topBar(wrapping dialogue: some View) -> some View {
        let generating = viewModel.isGenerationActive || viewModel.completionFeedback.hasActiveOrDrainingRun
        let currentIslandState = topIslandState
        let recap = generating ? nil : currentRecap
        let recapLoading = !generating && (currentConversationIdString.map {
            conversationStore.recapGenerator.isLoading(for: $0)
        } ?? false)
        let isWebBrowsing = displayedWebMountSession.map {
            $0.controlOwner == .agent || $0.status == IOSWebMountRuntimeStatus.loading.rawValue
        } ?? false
        let isWebMountTakeoverActive = displayedWebMountSession?.controlOwner == .agent
            && !browserState.showWebMountDesktopBackends
        let personaAvatarContext = ChatTopBarPersonaAvatarContext(
            viewModel: viewModel,
            liveSummaryState: liveSummaryState,
            showsTaskFailure: showsTaskFailure,
            isPresentingRemoteScreenPeek: isPresentingRemoteScreenPeek,
            isWebBrowsing: isWebBrowsing,
            timelineScrollActivity: timelineScrollActivity
        )
        let dynamicDockContext = ChatTopBarDynamicDockContext(
            viewModel: viewModel,
            topBarDynamicSignals: topBarDynamicSignals,
            conversationActivityCenter: conversationActivityCenter,
            isCloudHostActive: isCloudHostActive,
            isWebMountTakeoverActive: isWebMountTakeoverActive,
            webMountTakeoverOwnerRunID: displayedWebMountSession?.ownerRunId,
            failureMessageID: failureMessageID,
            recoverableFailureReason: topBarRecoverableFailureReason
        )
        return ChatTopBarView(
            presentation: islandPresentation ?? .idle(currentIslandState),
            conversationID: currentConversationIdString,
            hasMessages: chatListSummary.hasMessages,
            isGenerating: generating,
            notices: conversationActivityCenter.notices,
            shelfHeight: chatSize.height * 0.55,
            onBack: handleBackTap,
            onIslandTap: handleIslandTap,
            onCancel: { viewModel.cancelGeneration() },
            onOpenConversation: openActivityConversation,
            onDismiss: { conversationActivityCenter.dismiss(conversationId: $0) },
            onNewConversation: startNewChatTopic,
            loadPreview: { id in
                guard let message = await conversationActivityCenter.lastMessage(conversationId: id) else { return nil }
                return message.toText().nilIfBlank
            },
            previewRevision: { id in
                conversationStore.allSummaries.first(where: { $0.id.toHexDashString() == id })
                    .map { String(describing: $0.updateAt) }
            },
            artifactShelfState: artifactShelf,
            onArtifactShelfVisibilityChanged: { visible in
                artifactIndexController.isShelfOpen = visible
                refreshArtifactShelf(reason: .settingsRefresh)
            },
            backSystemImage: hasSidebarAtRoot ? "sidebar.left" : "line.3.horizontal",
            backAccessibilityLabel: hasSidebarAtRoot
                ? (router.showsSidebar ? "隐藏会话列表" : "显示会话列表")
                : "空间与历史",
            showsBackButton: !sideRailActive,
            snippets: currentConversationIdString.map {
                ChatArtifactPinning.visibleSnippets(
                    conversationStore.artifactStore.snippets(for: $0), messageIDs: chatListSummary.messageIDs,
                    olderMessageIDs: artifactIndexController.olderMessageIDs
                )
            } ?? [],
            adoptedVersions: currentConversationIdString.map { conversationStore.artifactStore.adoptedVersions(for: $0) } ?? [:],
            conversationTitle: conversationStore.currentTitle ?? "对话成果",
            onExportConversation: exportConversation,
            onLocateSnippet: { snippet in
                locateShelfSource(.init(messageID: snippet.messageID, turn: snippet.turn, toolCallID: nil))
            },
            onUnpinSnippet: { snippetID in
                updateArtifactShelf { store, id in try store.unpin(snippetID: snippetID, for: id) }
            },
            onAdoptVersion: { path, versionID in
                updateArtifactShelf { store, id in try store.adopt(versionID: versionID, path: path, for: id) }
            },
            onContinueArtifact: continueFromArtifact,
            generativeUiSetting: sharedSettings.agentRuntime.generativeUi,
            onOpenMiniApp: { router.navigate(to: .miniAppRunner(appId: $0)) },
            onLocateArtifact: locateShelfSource,
            dismissShelfRevision: artifactShelfDismissRevision,
            onShelfStripHeightChange: { artifactShelfStripHeight = $0 },
            tapRegions: dockTapRegions,
            recapEligible: !generating && ConversationRecapLogic.eligible(userMessageCount: chatListSummary.userMessageCount),
            recap: recap,
            recapLoading: recapLoading,
            recapFailure: generating ? nil : currentConversationIdString.flatMap { conversationStore.recapGenerator.error(for: $0) },
            recapStale: recap.map {
                ConversationRecapLogic.isStale(
                    recap: $0,
                    messageIDs: chatListSummary.messageIDs,
                    lastMessageID: chatListSummary.lastMessageID,
                    branchID: chatListSummary.recapBranchID
                )
            } ?? false,
            onOpenRecap: {
                if recap == nil, !recapLoading {
                    requestRecap()
                }
            },
            onRefreshRecap: requestRecap,
            onLocateRecapNode: locateRecapNode,
            onRecapNextStep: fillRecapNextStep,
            backgroundRunningCount: viewModel.activeTaskRunIdsForCurrentConversation.count,
            isModalSheetPresented: isAnyModalSheetPresented,
            hasUnreadOtherBots: SpecialistBotStore.shared.hasUnreadExcluding(currentConversationId: currentConversationIdString),
            activeSpecialistBot: activeSpecialistBot,
            botSlotCount: specialistBotSlotCount,
            activeBotSlotIndex: activeSpecialistBotSlotIndex,
            onSwipeBot: { delta in
                Task { await swipeSpecialistBotSlot(delta: delta) }
            },
            personaAvatarContext: personaAvatarContext,
            onAvatarTap: {
                if let bot = activeSpecialistBot {
                    editingSpecialistBot = bot
                } else {
                    isPresentingEmbodimentHome = true
                }
            },
            dynamicDockContext: dynamicDockContext,
            onDismissDynamicDock: { topBarDynamicSignals.dismiss(id: $0) },
            onTriggerEmergencyStop: handleTopBarEmergencyStop,
            onTriggerFallbackRetry: handleTopBarFallbackRetry,
            onFocusLocalAskUser: handleTopBarFocusLocalAskUser,
            onAcceptContinuity: handleTopBarAcceptContinuity,
            onOpenRemoteScreenPeek: { deviceId in
                remoteScreenPeekTargetDeviceId = deviceId
                isPresentingRemoteScreenPeek = true
            },
            onImportScreenshotDewdrop: handleTopBarImportScreenshotDewdrop,
            onApplyDewdropAction: handleTopBarApplyDewdropAction,
            onDewdropUnavailable: { viewModel.selectedFileContextError = $0 },
            onAfterglowExtractTodos: handleTopBarAfterglowExtractTodos,
            onAfterglowSaveMemory: handleTopBarAfterglowSaveMemory,
            onExpandWhisperToChat: handleTopBarExpandWhisper,
            onAddWhisperToTodo: handleTopBarAddWhisperToTodo,
            onDismissWhisper: handleTopBarDismissWhisper,
            onOpenOffscreenArtifact: handleTopBarOpenOffscreenArtifact,
            dialogue: dialogue
        )
            .onAppear { syncIslandPresentation() }
            .onChange(of: topIslandState) { _, _ in syncIslandPresentation() }
    }

    @ViewBuilder
    fileprivate var unifiedMacDelegationDock: some View {
        let macGateway = MacGatewayStore.shared
        if macGateway.hasAnyPairedEndpoint {
            UnifiedMacStandaloneApprovalDock(
                timelineUpdates: viewModel.timelineUpdates,
                conversationId: currentConversationIdString,
                onOpenApproval: { approval in
                    activeMacApprovalCard = approval
                }
            )
            .id(currentConversationIdString)
        }
    }

    // MARK: - Message List

    fileprivate var messageList: some View {
        let _ = artifactPinHandler.action = pinArtifactSnippet
        return ChatTimelineSignalHost(viewModel: viewModel, onSignalChange: handleMessageUpdateSignal) { signal in
            NativeChatTimelineView(
                signal: signal,
                timelineUpdates: viewModel.timelineUpdates,
                configurationIssue: configurationIssue,
                isGenerationActive: viewModel.isGenerationActive,
                liveTaskTailIDs: viewModel.currentRun.state.liveTaskTailMessageIds,
                usesIndependentTasks: !viewModel.activeTaskRunIdsForCurrentConversation.isEmpty,
                activity: nil,
                activitySource: timelineActivityBox,
                isLoading: viewModel.isLoading,
                isRecognizingImages: viewModel.isRecognizingImages,
                contextCompactState: viewModel.contextCompactState,
                contextCompactBoundaries: viewModel.contextCompactBoundaries,
                followGeneration: followGeneration,
                displaySetting: sharedSettings.displaySetting,
                generativeUiSetting: sharedSettings.agentRuntime.generativeUi,
                reasoningLevelLabel: composerReasoningLabel,
                workspaceStore: workspaceStore,
                scrollToBottomTrigger: scrollToBottomTrigger,
                scrollToBottomSource: scrollToBottomSource,
                messageAnchor: requestedMessageAnchor ?? initialMessageAnchor,
                currentConversationID: currentConversationIdString,
                messagesProvider: { viewModel.messages },
                variantInfoProvider: { index in viewModel.variantInfo(atMessageIndex: index) },
                onAction: handleChatListAction,
                onViewportStateChange: applyCollectionViewportState,
                onDismissKeyboard: dismissKeyboard,
                onUnifiedDelegationFollowup: { workItemId, role in
                    composerState.unifiedMacFollowupWorkItemId = workItemId
                    composerState.unifiedFollowupTargetRole = role
                    composerState.isInputFocused = true
                },
                onUnifiedDelegationOpenApproval: { approval in
                    activeMacApprovalCard = approval
                },
                presentsInlineApprovals: !isCloudHostActive,
                topContentClearance: topBarContentClearance,
                timelineScrollActivity: timelineScrollActivity
            )
            .environment(\.chatMessageInteractionStore, conversationStore.interactionStore)
            .environment(\.chatAgentDisplayNameOverride, activeSpecialistBot?.name)
            .environment(\.chatAgentReactionBotEmoji, activeSpecialistBot?.avatarEmoji)
            .environment(\.chatBotAvatarURL, SpecialistBotStore.shared.avatarURL(activeSpecialistBot?.avatarFileName))
            .environment(\.intelligentUIHost, viewModel.intelligentUIHost)
            .environment(\.intelligentUIConversationID, currentConversationIdString)
            .environment(\.intelligentUIBusy, viewModel.isGenerationActive || viewModel.isLoading || viewModel.isIntelligentUISubmissionInFlight)
            .environment(\.genUINativeHost, viewModel.genUINativeHost)
            .environment(\.genUINativeConversationID, currentConversationIdString)
            .environment(\.genUINativeBranchNodeID, conversationStore.currentRecapBranchID ?? "main")
            .environment(\.genUINativeBusy, viewModel.isGenerationActive || viewModel.isLoading || viewModel.isIntelligentUISubmissionInFlight)
            .environment(\.genUINativeActionsEnabled, viewModel.sharedSettings.snapshot.agentRuntime.generativeUi.enableActions)
            .environment(\.chatMessageEditingAllowed, !viewModel.isIntelligentUISubmissionInFlight)
            .environment(\.chatArtifactPinAction, artifactPinHandler)
            .environment(\.chatCompletionFeedback, viewModel.completionFeedback)
            .modifier(ChatCompletionFeedbackVisibilityLeaf(owner: self))
            .id(NativeChatTimelineSessionIdentity.viewID(conversationId: conversationStore.currentConversationID))
        }
    }
}

// MARK: - Narrow-Observation State Boxes & Leaf Containers

/// Fine-grained `@Observable` holder for `ChatComposerLocalState` so mutating `isInputFocused`,
/// `isAttachExpanded`, `activeDuetTab`, or `subAgentActivityBarHeight` only invalidates the
/// specific leaf view reading that property — never `ChatView.body` or `NativeChatTimelineView`.
@MainActor
@Observable
final class ChatComposerStateBox {
    var activeComposerPanel: ComposerPanel?
    var isModelSheetPresented = false
    var isAttachExpanded = false
    var isInputFocused = false
    var gateHighlightRequest: UUID?
    var composerInputHeight: CGFloat = 40
    var approvalContainerHeight: CGFloat = 0
    var composerAuxiliaryHeight: CGFloat = 0
    var subAgentActivityBarHeight: CGFloat = 0
    var siteMemoryApprovalMinimumHeights: [String: CGFloat] = [:]
    var collapsedSiteMemoryComposerRequestId: String?
    var isSubAgentBarVisible = false

    var activeDuetTab: AmberDuetModeTab = .chat
    var isBackgroundHandoffMode = false
    var handoffExecutionTarget: AmberHandoffExecutionTarget = .cloud
    var handoffSelectedCloudAgentId: String = "main"
    var activeHandoffRequestId: String?
    var activeHandoffCloudTaskId: UUID?
    var lastHandoffFingerprint: String?
    var isSubmittingHandoff = false
    var handoffNeedsRetry = false
    var handoffErrorMessage: String?
    var handoffFollowupTask: AmberUnifiedTaskItem?
    var isSubmittingCloudDialogue = false
    var cloudDialogueErrorMessage: String?
    var cloudDialogueTaskNotice: String?
    var cloudDialogueBypassedAutoTargetWorkItemId: String?
    @ObservationIgnored var activeCloudDialogueRequestId = UUID().uuidString.lowercased()
    @ObservationIgnored var lastCloudDialogueFingerprint: String?
    @ObservationIgnored var cloudDialogueSubmitGeneration = 0
    @ObservationIgnored var preparedDialogueAttachments: (requestId: String, items: [MacGatewayDialogueAttachmentInput])?

    var unifiedMacFollowupWorkItemId: String? = nil
    var unifiedFollowupTargetRole: MacGatewayEndpointRole? = nil
    var sharePrefillNotice: String? = nil
    var localPendingReplyTo: MacGatewayCloudDialogueReplyTo? = nil
    var scopedCloudReply: ScopedCloudReplyDraft?

    init(_ initial: ChatComposerLocalState = ChatComposerLocalState()) {
        apply(from: initial)
    }

    var localStateSnapshot: ChatComposerLocalState {
        var state = ChatComposerLocalState()
        state.activeComposerPanel = activeComposerPanel
        state.isModelSheetPresented = isModelSheetPresented
        state.isAttachExpanded = isAttachExpanded
        state.isInputFocused = isInputFocused
        state.gateHighlightRequest = gateHighlightRequest
        state.composerInputHeight = composerInputHeight
        state.approvalContainerHeight = approvalContainerHeight
        state.composerAuxiliaryHeight = composerAuxiliaryHeight
        state.subAgentActivityBarHeight = subAgentActivityBarHeight
        state.siteMemoryApprovalMinimumHeights = siteMemoryApprovalMinimumHeights
        state.collapsedSiteMemoryComposerRequestId = collapsedSiteMemoryComposerRequestId
        state.isSubAgentBarVisible = isSubAgentBarVisible
        state.activeDuetTab = activeDuetTab
        state.isBackgroundHandoffMode = isBackgroundHandoffMode
        state.handoffExecutionTarget = handoffExecutionTarget
        state.handoffSelectedCloudAgentId = handoffSelectedCloudAgentId
        state.activeHandoffRequestId = activeHandoffRequestId
        state.activeHandoffCloudTaskId = activeHandoffCloudTaskId
        state.lastHandoffFingerprint = lastHandoffFingerprint
        state.isSubmittingHandoff = isSubmittingHandoff
        state.handoffNeedsRetry = handoffNeedsRetry
        state.handoffErrorMessage = handoffErrorMessage
        state.handoffFollowupTask = handoffFollowupTask
        state.isSubmittingCloudDialogue = isSubmittingCloudDialogue
        state.cloudDialogueErrorMessage = cloudDialogueErrorMessage
        state.cloudDialogueTaskNotice = cloudDialogueTaskNotice
        state.cloudDialogueBypassedAutoTargetWorkItemId = cloudDialogueBypassedAutoTargetWorkItemId
        state.activeCloudDialogueRequestId = activeCloudDialogueRequestId
        state.lastCloudDialogueFingerprint = lastCloudDialogueFingerprint
        state.cloudDialogueSubmitGeneration = cloudDialogueSubmitGeneration
        state.preparedDialogueAttachments = preparedDialogueAttachments
        state.unifiedMacFollowupWorkItemId = unifiedMacFollowupWorkItemId
        state.unifiedFollowupTargetRole = unifiedFollowupTargetRole
        state.sharePrefillNotice = sharePrefillNotice
        state.localPendingReplyTo = localPendingReplyTo
        state.scopedCloudReply = scopedCloudReply
        return state
    }

    private func apply(from state: ChatComposerLocalState) {
        if activeComposerPanel != state.activeComposerPanel { activeComposerPanel = state.activeComposerPanel }
        if isModelSheetPresented != state.isModelSheetPresented { isModelSheetPresented = state.isModelSheetPresented }
        if isAttachExpanded != state.isAttachExpanded { isAttachExpanded = state.isAttachExpanded }
        if isInputFocused != state.isInputFocused { isInputFocused = state.isInputFocused }
        if gateHighlightRequest != state.gateHighlightRequest { gateHighlightRequest = state.gateHighlightRequest }
        if composerInputHeight != state.composerInputHeight { composerInputHeight = state.composerInputHeight }
        if approvalContainerHeight != state.approvalContainerHeight { approvalContainerHeight = state.approvalContainerHeight }
        if composerAuxiliaryHeight != state.composerAuxiliaryHeight { composerAuxiliaryHeight = state.composerAuxiliaryHeight }
        if subAgentActivityBarHeight != state.subAgentActivityBarHeight { subAgentActivityBarHeight = state.subAgentActivityBarHeight }
        if siteMemoryApprovalMinimumHeights != state.siteMemoryApprovalMinimumHeights {
            siteMemoryApprovalMinimumHeights = state.siteMemoryApprovalMinimumHeights
        }
        if collapsedSiteMemoryComposerRequestId != state.collapsedSiteMemoryComposerRequestId {
            collapsedSiteMemoryComposerRequestId = state.collapsedSiteMemoryComposerRequestId
        }
        if isSubAgentBarVisible != state.isSubAgentBarVisible { isSubAgentBarVisible = state.isSubAgentBarVisible }
        if activeDuetTab != state.activeDuetTab { activeDuetTab = state.activeDuetTab }
        if isBackgroundHandoffMode != state.isBackgroundHandoffMode { isBackgroundHandoffMode = state.isBackgroundHandoffMode }
        if handoffExecutionTarget != state.handoffExecutionTarget { handoffExecutionTarget = state.handoffExecutionTarget }
        if handoffSelectedCloudAgentId != state.handoffSelectedCloudAgentId { handoffSelectedCloudAgentId = state.handoffSelectedCloudAgentId }
        if activeHandoffRequestId != state.activeHandoffRequestId { activeHandoffRequestId = state.activeHandoffRequestId }
        if activeHandoffCloudTaskId != state.activeHandoffCloudTaskId { activeHandoffCloudTaskId = state.activeHandoffCloudTaskId }
        if lastHandoffFingerprint != state.lastHandoffFingerprint { lastHandoffFingerprint = state.lastHandoffFingerprint }
        if isSubmittingHandoff != state.isSubmittingHandoff { isSubmittingHandoff = state.isSubmittingHandoff }
        if handoffNeedsRetry != state.handoffNeedsRetry { handoffNeedsRetry = state.handoffNeedsRetry }
        if handoffErrorMessage != state.handoffErrorMessage { handoffErrorMessage = state.handoffErrorMessage }
        if handoffFollowupTask != state.handoffFollowupTask { handoffFollowupTask = state.handoffFollowupTask }
        if isSubmittingCloudDialogue != state.isSubmittingCloudDialogue { isSubmittingCloudDialogue = state.isSubmittingCloudDialogue }
        if cloudDialogueErrorMessage != state.cloudDialogueErrorMessage { cloudDialogueErrorMessage = state.cloudDialogueErrorMessage }
        if cloudDialogueTaskNotice != state.cloudDialogueTaskNotice { cloudDialogueTaskNotice = state.cloudDialogueTaskNotice }
        if cloudDialogueBypassedAutoTargetWorkItemId != state.cloudDialogueBypassedAutoTargetWorkItemId {
            cloudDialogueBypassedAutoTargetWorkItemId = state.cloudDialogueBypassedAutoTargetWorkItemId
        }
        activeCloudDialogueRequestId = state.activeCloudDialogueRequestId
        lastCloudDialogueFingerprint = state.lastCloudDialogueFingerprint
        cloudDialogueSubmitGeneration = state.cloudDialogueSubmitGeneration
        preparedDialogueAttachments = state.preparedDialogueAttachments
        if unifiedMacFollowupWorkItemId != state.unifiedMacFollowupWorkItemId {
            unifiedMacFollowupWorkItemId = state.unifiedMacFollowupWorkItemId
        }
        if unifiedFollowupTargetRole != state.unifiedFollowupTargetRole {
            unifiedFollowupTargetRole = state.unifiedFollowupTargetRole
        }
        if sharePrefillNotice != state.sharePrefillNotice { sharePrefillNotice = state.sharePrefillNotice }
        if localPendingReplyTo != state.localPendingReplyTo { localPendingReplyTo = state.localPendingReplyTo }
        if scopedCloudReply != state.scopedCloudReply { scopedCloudReply = state.scopedCloudReply }
    }

    func switchCloudDialogueToNewMessage(
        currentTargetWorkItemId: String?,
        selectedWorkItemId: inout String?
    ) {
        var copy = localStateSnapshot
        copy.switchCloudDialogueToNewMessage(
            currentTargetWorkItemId: currentTargetWorkItemId,
            selectedWorkItemId: &selectedWorkItemId
        )
        apply(from: copy)
    }

    func takeUnifiedRemoteTarget(
        executionTarget: AmberComposerExecutionTarget = .local
    ) -> (workItemId: String?, role: MacGatewayEndpointRole?) {
        var copy = localStateSnapshot
        let result = copy.takeUnifiedRemoteTarget(executionTarget: executionTarget)
        apply(from: copy)
        return result
    }

    func takeUnifiedMacTarget() -> String? {
        takeUnifiedRemoteTarget().workItemId
    }

    func beginCloudDialogueSubmit(
        text: String,
        targetWorkItemId: String?,
        reply: MacGatewayMessageOriginRef? = nil,
        context: String? = nil
    ) -> (requestId: String, generation: Int, fingerprint: String) {
        var copy = localStateSnapshot
        let result = copy.beginCloudDialogueSubmit(
            text: text,
            targetWorkItemId: targetWorkItemId,
            reply: reply,
            context: context
        )
        apply(from: copy)
        return result
    }

    func finishCloudDialogueSubmit(
        generation: Int,
        submittedText: String,
        submittedTargetWorkItemId: String?,
        submittedFingerprint: String,
        currentReply: MacGatewayMessageOriginRef? = nil,
        currentContext: String? = nil,
        isSubmittedTargetStillActive: Bool = true,
        currentInputText: inout String,
        selectedWorkItemId: inout String?,
        result: Result<MacGatewayCloudDialogueReceipt, Error>
    ) {
        var copy = localStateSnapshot
        copy.finishCloudDialogueSubmit(
            generation: generation,
            submittedText: submittedText,
            submittedTargetWorkItemId: submittedTargetWorkItemId,
            submittedFingerprint: submittedFingerprint,
            currentReply: currentReply,
            currentContext: currentContext,
            isSubmittedTargetStillActive: isSubmittedTargetStillActive,
            currentInputText: &currentInputText,
            selectedWorkItemId: &selectedWorkItemId,
            result: result
        )
        apply(from: copy)
    }

    func exitBackgroundHandoffModePreservingDraft() {
        isBackgroundHandoffMode = false
        isSubmittingHandoff = false
        handoffNeedsRetry = false
        handoffErrorMessage = nil
        handoffFollowupTask = nil
    }
}

@MainActor
@Observable
final class ChatBrowserStateBox {
    var showWebMountDesktopBackends = false
    var focusedRemoteWebMountSessionId: String?
    var collapsedWebMountSessionId: String?
    var expandedWebMountSessionId: String?
}

@MainActor
@Observable
final class ChatAttachmentPickerStateBox {
    typealias ImageSelection = ChatAttachmentPickerState.ImageSelection

    var isImportingSelectedFile = false
    var isCameraPresented = false
    var cameraSelection: ImageSelection?
    @ObservationIgnored var imageAttachmentTask: Task<Void, Never>?
    var isPhotoPickerPresented = false
    var photoPickerItems: [PhotosPickerItem] = []
    @ObservationIgnored var fileImporterConversationId: String?
    var readingCallId: String?
    var isProcessingSelectedFile = false
    @ObservationIgnored var photoSelection: ImageSelection?
}

@MainActor
@Observable
final class ChatViewShellStateBox {
    var composerStopRequestId: String?
    var personalContextPhotoItems: [PhotosPickerItem] = []
    var scrollToBottomTrigger = 0
    var sideRailActive = false
    var scrollToBottomSource: NativeTimelineBottomIntentSource = .button
    var chatSize: CGSize = .zero
    var requestedMessageAnchor: ChatMessageAnchor?
    var islandPresentation: ChatIslandPresentation?
    var chatListSummary = ChatListSummarySnapshot()
    var artifactShelfDismissRevision = 0
    var showsTaskFailure = false
    var failureMessageID: String?
    var topBarRecoverableFailureReason: String?
    var artifactShelfStripHeight: CGFloat = 0
    var messageEditDraft: ChatMessageEditDraft?
    var pendingDeleteMessageId: String?
    var isPresentingDuetTasks = false
    var isPresentingDuetWorkspace = false
    var isPresentingPersonaStudio = false
    var isPresentingEmbodimentHome = false
    var isPresentingCloudGatewaySettings = false
    var editingSpecialistBot: SpecialistBot? = nil
    var isPresentingCreateSpecialistBot = false
    var multiDeviceSettingsInitialTab: AmberMultiDeviceTab? = nil
    var duetSelectedToolTarget: ToolDetailTarget?
    var selectedVoiceCallSheet: VoiceCallTranscriptSheetTarget?
    var activeMacApprovalCard: MacGatewayApprovalCardItem?
    var isPresentingRemoteScreenPeek = false
    var remoteScreenPeekTargetDeviceId: String? = nil

    @ObservationIgnored var observedJevSummaryRunIds: [String: String] = [:]
    @ObservationIgnored var personalContextPhotoLoadID: UUID?
    @ObservationIgnored var islandHoldToken = 0
    @ObservationIgnored var failureNoticeToken = 0
    @ObservationIgnored var lastSyncedSwitchRevision: Int?
    @ObservationIgnored var lastSyncedCurrentRevision: Int?
    @ObservationIgnored var needsAppearRefreshWhenIdle = false
}

private struct ChatTopBarShellLeaf<Dialogue: View>: View {
    let owner: ChatView
    let dialogue: Dialogue

    init(owner: ChatView, @ViewBuilder dialogue: () -> Dialogue) {
        self.owner = owner
        self.dialogue = dialogue()
    }

    var body: some View {
        owner.topBar(wrapping: dialogue)
    }
}

private struct ChatDialogueCanvasLeaf: View {
    let owner: ChatView

    var body: some View {
        ZStack {
            AmberThemePageBackground(surface: .app)
            ChatDialogueHostLeaf(owner: owner)
            ChatStartupSkeletonLeaf(owner: owner)
            ChatVoiceCallBottomGlowLeaf(owner: owner)
            ChatCompactWebMountOverlayLeaf(owner: owner)
            ChatAttachAndPanelScrimLeaf(owner: owner)
        }
        .overlay {
            ChatFloatingOverlaysLeaf(owner: owner)
        }
    }
}

private struct ChatDialogueHostLeaf: View {
    let owner: ChatView

    var body: some View {
        ChatDialogueHostContent(isCloudSelected: owner.isCloudHostActive) {
            ChatLocalMessageListLeaf(owner: owner)
                .modifier(ChatDuetTabVisibilityModifier(composerState: owner.composerState))
        } cloud: {
            ChatCloudDialogueLeaf(owner: owner)
                .modifier(ChatDuetTabVisibilityModifier(composerState: owner.composerState))
        }
        .modifier(ChatDialogueUnderlyingSheetModifier(owner: owner))
    }
}

private struct ChatLocalMessageListLeaf: View {
    let owner: ChatView

    var body: some View {
        owner.messageList
    }
}

private struct ChatCloudDialogueLeaf: View {
    let owner: ChatView

    var body: some View {
        AmberInlineCloudMainDialogueView(
            store: MacGatewayStore.shared,
            topInset: owner.topBarContentClearance,
            isInputFocused: owner.composerState.isInputFocused,
            onOpenPairingSettings: { owner.isPresentingCloudGatewaySettings = true },
            onDismissKeyboard: owner.dismissKeyboard
        )
    }
}

private struct ChatDuetTabVisibilityModifier: ViewModifier {
    let composerState: ChatComposerStateBox

    func body(content: Content) -> some View {
        let isChatTab = composerState.activeDuetTab == .chat
        content
            .opacity(isChatTab ? 1 : 0)
            .allowsHitTesting(isChatTab)
    }
}

private struct ChatDialogueUnderlyingSheetModifier: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        let composerState = owner.composerState
        let isAnyFloatingSheetPresented = owner.isAnyFloatingSheetPresented
        content.environment(
            \.amberIsUnderlyingSheetPresented,
            isAnyFloatingSheetPresented || composerState.activeDuetTab != .chat
        )
    }
}

private struct ChatUnderlyingSheetEnvironmentModifier: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        let isAnyFloatingSheetPresented = owner.isAnyFloatingSheetPresented
        content
            .environment(\.amberIsUnderlyingSheetPresented, isAnyFloatingSheetPresented)
    }
}

private struct ChatCompletionFeedbackVisibilityLeaf: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        content.modifier(ChatCompletionFeedbackVisibility(
            owner: owner.viewModel.completionFeedback,
            isVisible: owner.scenePhase == .active && owner.composerState.activeDuetTab == .chat && !owner.isCloudHostActive
        ))
    }
}

private struct ChatStartupSkeletonLeaf: View {
    let owner: ChatView

    var body: some View {
        // 冷启动：会话历史还没读上来时先顶上与最终页同构的中性骨架，
        // 不先闪欢迎空态再被真实消息替换。顶栏与输入区照常渲染，
        // 因此骨架消失时不会发生布局跳动。
        if owner.awaitsConversationBootstrap {
            ChatStartupSkeleton(statusText: owner.conversationStore.migrationStatusText)
                .padding(.top, owner.topBarContentClearance)
                .zIndex(10)
                .accessibilityHidden(owner.conversationStore.migrationStatusText == nil)
        }
    }
}

private struct ChatVoiceCallBottomGlowLeaf: View {
    let owner: ChatView

    var body: some View {
        if owner.voiceCallSession.keepsCallSurfaceVisible && owner.voiceCallSession.presentationMode == .inlineTalkBar {
            VStack {
                Spacer()
                VoiceCallTimelineBottomGlow(
                    phase: owner.voiceCallSession.phase,
                    isMuted: owner.voiceCallSession.isMuted
                )
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            .transition(.opacity)
            .zIndex(8)
        }
    }
}

private struct ChatCompactWebMountOverlayLeaf: View {
    let owner: ChatView

    var body: some View {
        let record = owner.compactWebMountSession
        Group {
            if let record {
                VStack {
                    Spacer()
                    AgentBrowserTaskCompactBar(
                        record: record,
                        runSummary: owner.viewModel.isGenerationActiveForCurrentConversation
                            ? owner.liveSummaryState.browserTaskTitleCandidate
                            : nil,
                        showsOnlyShortcut: true,
                        onExpand: {
                            owner.browserState.collapsedWebMountSessionId = nil
                            owner.browserState.expandedWebMountSessionId = record.id
                        }
                    )
                    .padding(.horizontal, ChatLayout.contentHorizontalInset)
                    // The bottom inset already reserves the composer and activity bar.
                    .padding(.bottom, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(owner.browserTaskTransition)
                .zIndex(9)
            }
        }
        .animation(owner.browserTaskVisibilityAnimation, value: record?.id)
    }
}

private struct ChatAttachAndPanelScrimLeaf: View {
    let owner: ChatView

    var body: some View {
        // Tap-outside scrim for the attachment glass panel or inline Argon panels (Tasks / Hubs).
        if owner.composerState.isAttachExpanded || owner.composerState.activeDuetTab != .chat {
            (owner.composerState.activeDuetTab != .chat ? AmberTheme.surface : Color.black.opacity(0.06))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if owner.composerState.activeDuetTab != .chat {
                        withAnimation(.snappy(duration: 0.22)) {
                            owner.composerState.activeDuetTab = .chat
                        }
                    } else {
                        withAnimation(.bouncy(duration: 0.38, extraBounce: 0.1)) {
                            owner.composerState.isAttachExpanded = false
                        }
                    }
                }
                .transition(.opacity)
        }
    }
}

private struct ChatFloatingOverlaysLeaf: View {
    let owner: ChatView

    var body: some View {
        // The mounted button stays outside the stack's size calculation.
        ChatScrollToBottomOverlay(
            state: owner.scrollToBottomState,
            hasMessages: owner.chatListSummary.hasMessages,
            sideRailActive: owner.sideRailActive,
            bottomPadding: owner.scrollToBottomBottomPadding
        ) {
            owner.scrollToBottomSource = .button
            owner.scrollToBottomTrigger &+= 1
        }
        PeerScreenPreviewOverlay(
            controller: MacGatewayStore.shared.peerScreenPreviewController,
            topExclusionHeight: 56,
            bottomExclusionHeight: owner.scrollToBottomBottomPadding + 48
        )
    }
}

private struct ChatGeometryAndTapModifier: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: ChatGeometrySample.self) { proxy in
                ChatGeometrySample(
                    size: CGSize(
                        width: proxy.size.width,
                        height: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
                    ),
                    safeAreaTop: proxy.safeAreaInsets.top
                )
            } action: { sample in
                if ChatSheetDismissSmoothnessPolicy.shouldAcceptChatGeometryUpdate(
                    currentSize: owner.chatSize,
                    proposedSize: sample.size,
                    safeAreaTop: sample.safeAreaTop,
                    isModalSheetPresented: owner.isAnyModalSheetPresented
                ) {
                    owner.chatSize = sample.size
                }
            }
            // Measure the parent's proposal, before the bottom inset can grow to its ideal height.
            .onGeometryChange(for: ChatGeometrySample.self) { proxy in
                ChatGeometrySample(size: proxy.size, safeAreaTop: proxy.safeAreaInsets.top)
            } action: { sample in
                if ChatSheetDismissSmoothnessPolicy.shouldAcceptApprovalContainerHeightUpdate(
                    currentHeight: owner.composerState.approvalContainerHeight,
                    proposedHeight: sample.size.height,
                    safeAreaTop: sample.safeAreaTop,
                    isModalSheetPresented: owner.isAnyModalSheetPresented
                ) {
                    owner.composerState.approvalContainerHeight = sample.size.height
                }
            }
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
                // Observe taps alongside the existing controls/scroll views; do not
                // place a full-screen hit-test layer over the timeline.
                if owner.dockTapRegions.isPanelOpen, !owner.dockTapRegions.contains(tap.location) {
                    owner.artifactShelfDismissRevision &+= 1
                }
            })
    }
}

private struct ChatBottomComposerInsetModifier: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        // Composer pinned to the bottom safe area via `.safeAreaInset` (NOT `.safeAreaBar`).
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            ChatBottomComposerDockLeaf(owner: owner)
        }
    }
}

private struct ChatBottomComposerDockLeaf: View {
    let owner: ChatView

    var body: some View {
        VStack(spacing: 0) {
            ChatSubAgentActivityBarLeaf(owner: owner)
            ChatUnifiedMacDelegationDockLeaf(owner: owner)
            owner.inputBar
        }
    }
}

private struct ChatSubAgentActivityBarLeaf: View {
    let owner: ChatView

    var body: some View {
        let collapsed = owner.collapsesComposerForSiteMemoryApproval
        ChatSubAgentActivityBar(
            currentConversationId: owner.currentConversationIdString,
            isInputFocused: owner.composerState.isInputFocused,
            activityStore: owner.activityStore,
            onOpenSource: { sourceConversationId in
                await owner.openSubAgentSourceConversation(sourceConversationId)
            }
        )
        .frame(height: collapsed ? 0 : nil, alignment: .top)
        .clipped()
        .opacity(collapsed ? 0 : 1)
        .allowsHitTesting(!collapsed)
        .accessibilityHidden(collapsed)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(owner.composerState.subAgentActivityBarHeight - height) > 0.5 {
                owner.composerState.subAgentActivityBarHeight = height
            }
            let visible = height > 0
            if owner.composerState.isSubAgentBarVisible != visible {
                owner.composerState.isSubAgentBarVisible = visible
            }
        }
    }
}

private struct ChatUnifiedMacDelegationDockLeaf: View {
    let owner: ChatView

    var body: some View {
        // 不再强制 light:原生 `.glassEffect` 本就按系统外观渲染(深色模式下渲染为深色玻璃),
        // 若把内容强制成 light,前景图标/文字会按浅色调色板解析成深灰,贴在深色玻璃上发暗。
        // 让 composer 跟随真实外观(与顶栏一致),图标与玻璃明暗才匹配。
        if !owner.isCloudHostActive, !owner.collapsesComposerForDuetPanel, !owner.collapsesComposerForSiteMemoryApproval {
            owner.unifiedMacDelegationDock
        }
    }
}

private struct ChatSideRailModifier: ViewModifier {
    let owner: ChatView

    func body(content: Content) -> some View {
        @Bindable var shellState = owner.shellState
        content.amberSideRail(
            isActive: $shellState.sideRailActive,
            top: owner.sideRailTopItems,
            bottom: owner.sideRailBottomItems
        )
    }
}

private struct ChatSheetsAndPickersModifier: ViewModifier {
    let owner: ChatView
    @State private var openBoardAfterDismiss = false

    func body(content: Content) -> some View {
        @Bindable var composerState = owner.composerState
        @Bindable var browserState = owner.browserState
        @Bindable var attachmentPickerState = owner.attachmentPickerState
        @Bindable var shellState = owner.shellState
        let personalContextPicker = IOSPersonalContextPickerCoordinator.shared
        content
            .sheet(isPresented: $composerState.isModelSheetPresented) {
                if owner.isCloudModelTargetActive {
                    CloudConfigSettingsView(sharedSettings: owner.sharedSettings, store: MacGatewayStore.shared)
                        .environment(owner.router)
                        .amberFloatingSheet(detents: [.large])
                } else {
                    ComposerModelSheet(sharedSettings: owner.sharedSettings, currentModel: owner.composerCurrentModelSelection) { model in
                        owner.sharedSettings.setCurrentAssistantChatModelId(model.id)
                        owner.sharedSettings.syncLegacySettingsStoreForCurrentChat(owner.settingsStore)
                        owner.viewModel.reasoningLevel = owner.sharedSettings.currentAssistantReasoningLevel()
                        owner.viewModel.bumpMessageRevision(reason: .settingsRefresh)
                        owner.composerState.isModelSheetPresented = false
                    }
                    .amberFloatingSheet(detents: [.medium, .large])
                }
            }
            .sheet(item: $shellState.messageEditDraft) { draft in
                ChatMessageEditSheet(draft: draft) { messageId, newText in
                    owner.viewModel.editMessage(messageId: messageId, newText: newText) {
                        if owner.messageEditDraft?.messageId == messageId { owner.messageEditDraft = nil }
                    }
                } onCancel: {
                    owner.messageEditDraft = nil
                }
                .alert(item: owner.userVisibleErrorBinding(editingMessage: true), content: owner.userVisibleAlert)
                .amberFloatingSheet(detents: ChatMessageEditSheet.presentationDetents(for: draft.text))
            }
            .sheet(isPresented: $browserState.showWebMountDesktopBackends, onDismiss: {
                owner.browserState.focusedRemoteWebMountSessionId = nil
            }) {
                WebMountDesktopBackendsView(
                    controller: owner.webMountController,
                    focusedSessionId: owner.browserState.focusedRemoteWebMountSessionId
                )
                .amberFloatingSheet(detents: [.large])
            }
            .fileImporter(
                isPresented: $attachmentPickerState.isImportingSelectedFile,
                allowedContentTypes: owner.attachmentPickerState.readingCallId == nil ? [.item] : [.text] +
                    ["md", "markdown", "txt"].compactMap { UTType(filenameExtension: $0) },
                allowsMultipleSelection: false
            ) { result in
                owner.handleSelectedFileImport(result)
            }
            .photosPicker(
                isPresented: $attachmentPickerState.isPhotoPickerPresented,
                selection: $attachmentPickerState.photoPickerItems,
                maxSelectionCount: ChatViewModel.maxImagesPerMessage,
                matching: .any(of: [.images, .videos]),
                preferredItemEncoding: .compatible
            )
            .onChange(of: owner.attachmentPickerState.photoPickerItems) { _, items in
                owner.handlePhotoPickerSelection(items)
            }
            .sheet(isPresented: owner.personalContactPickerPresented) {
                IOSContactPickerView(
                    onSelect: { personalContextPicker.receiveContacts($0) },
                    onCancel: { personalContextPicker.cancelActiveRequest() }
                )
                .ignoresSafeArea()
            }
            .photosPicker(
                isPresented: owner.personalPhotoPickerPresented,
                selection: $shellState.personalContextPhotoItems,
                maxSelectionCount: personalContextPicker.activeRequest?.maxSelectionCount ?? 4,
                matching: .images
            )
            .onChange(of: owner.personalContextPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                let loadID = UUID()
                owner.personalContextPhotoLoadID = loadID
                Task { @MainActor in
                    await personalContextPicker.receivePhotos(items)
                    if owner.personalContextPhotoLoadID == loadID {
                        owner.personalContextPhotoItems = []
                        owner.personalContextPhotoLoadID = nil
                    }
                }
            }
            .iosPersonalContextJournalingPicker(
                isPresented: owner.personalJournalingPickerPresented,
                coordinator: personalContextPicker
            )
            .overlay {
                if personalContextPicker.activeRequest != nil,
                   personalContextPicker.isLoading,
                   personalContextPicker.preview == nil {
                    ZStack {
                        Color.black.opacity(0.08)
                            .ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("正在准备你选择的内容…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("正在准备你选择的内容")
                }
            }
            .sheet(item: owner.personalContextPreviewBinding) { preview in
                IOSPersonalContextHandoffSheet(
                    preview: preview,
                    isLoading: personalContextPicker.isLoading,
                    onCancel: { personalContextPicker.cancelActiveRequest() },
                    onConfirm: { personalContextPicker.confirmHandoff() }
                )
                .amberFloatingSheet(detents: [.medium, .large])
            }
            .fullScreenCover(isPresented: $attachmentPickerState.isCameraPresented, onDismiss: {
                if !owner.attachmentPickerState.isCameraPresented { owner.attachmentPickerState.cameraSelection = nil }
            }) {
                let selection = owner.attachmentPickerState.cameraSelection
                CameraPicker { image in
                    owner.handleCameraImageSelection(image, for: selection)
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $shellState.isPresentingDuetTasks, onDismiss: {
                guard openBoardAfterDismiss else { return }
                openBoardAfterDismiss = false
                owner.router.navigate(to: .macTasks)
            }) {
                AmberDuetTaskCenterSheet(
                    gateway: MacGatewayStore.shared,
                    subAgentStore: owner.activityStore,
                    onOpenFullTaskBoard: {
                        openBoardAfterDismiss = true
                        shellState.isPresentingDuetTasks = false
                    },
                    onOpenTask: { task in owner.openUnifiedTask(task) },
                    onFollowupTask: { task in owner.followupTaskInChat(task) },
                    onOpenConversation: { convId in
                        if MacGatewayStore.shared.isCloudMainDialogueSelected {
                            MacGatewayStore.shared.setCloudMainDialogueSelected(false)
                        }
                        Task { @MainActor in
                            _ = await owner.openSubAgentSourceConversation(convId)
                        }
                    },
                    onDelegateSuggestion: { prompt in
                        await owner.delegatePromptToMainChat(prompt)
                    }
                )
                .amberFloatingSheet(detents: [.medium, .large])
            }
            .sheet(isPresented: $shellState.isPresentingDuetWorkspace) {
                AmberDuetWorkspaceDrawerSheet(
                    conversationStore: owner.conversationStore,
                    gateway: MacGatewayStore.shared,
                    sharedSettings: owner.sharedSettings,
                    specialistBotStore: SpecialistBotStore.shared,
                    runningConversationIds: owner.runningConversationIdSet,
                    onSelectConversation: { id in
                        Task { _ = await owner.openSubAgentSourceConversation(id.toHexDashString()) }
                    },
                    onNewConversation: {
                        owner.startNewChatTopic()
                    },
                    onOpenAllHistory: {
                        owner.router.navigate(to: .home)
                    },
                    onNavigate: { destination in
                        owner.router.navigate(to: destination)
                    },
                    onSelectMain: {
                        Task { await owner.selectMainPersonaConversation() }
                    },
                    onSelectSpecialistBot: { bot in
                        Task { await owner.selectSpecialistBotConversation(bot) }
                    },
                    onCreateSpecialistBot: {
                        owner.isPresentingCreateSpecialistBot = true
                    },
                    onOpenEmbodimentHome: {
                        owner.isPresentingEmbodimentHome = true
                    }
                )
                .amberFloatingSheet(detents: AmberDuetWorkspaceDrawerSheet.preferredPresentationDetents)
            }
            .sheet(isPresented: $shellState.isPresentingCreateSpecialistBot) {
                SpecialistBotEditorSheet(
                    bot: nil,
                    store: SpecialistBotStore.shared,
                    onSaved: { created in
                        Task { await owner.selectSpecialistBotConversation(created) }
                    }
                )
                .amberFloatingSheet(detents: [.large])
            }
            .sheet(item: $shellState.editingSpecialistBot) { bot in
                SpecialistBotEditorSheet(
                    bot: bot,
                    store: SpecialistBotStore.shared,
                    onSaved: { _ in
                        owner.syncIslandPresentation()
                    },
                    canDelete: {
                        owner.viewModel.retryMutationRunId == nil && !owner.conversationStore.isImportingConversationDocuments
                    },
                    onDeleted: { removed in
                        let isViewingRemoved = owner.currentConversationIdString?
                            .caseInsensitiveCompare(removed.conversationId) == .orderedSame
                        if isViewingRemoved {
                            Task { await owner.selectMainPersonaConversation(excluding: removed.conversationId) }
                        }
                    }
                )
                .amberFloatingSheet(detents: [.large])
            }
            .modifier(ChatPersonaAndGatewaySheetsModifier(
                owner: owner,
                isPresentingEmbodimentHome: $shellState.isPresentingEmbodimentHome,
                isPresentingPersonaStudio: $shellState.isPresentingPersonaStudio,
                isPresentingCloudGatewaySettings: $shellState.isPresentingCloudGatewaySettings
            ))
            .sheet(item: $shellState.duetSelectedToolTarget) { target in
                ChatToolDetailSheet(
                    tool: target.initialTool,
                    live: target.initialTool.toolName.contains("subagent_dispatch")
                        ? SubAgentLiveRegistry.shared.model(forToolCallId: target.toolCallId)
                        : nil,
                    onOpenSubagentConversation: { threadId in
                        owner.router.navigate(to: .subAgentConversation(id: threadId))
                    }
                )
                .amberFloatingSheet(detents: [.medium, .large])
            }
            .sheet(item: $shellState.selectedVoiceCallSheet) { target in
                VoiceCallTranscriptSheetView(target: target, viewModel: owner.viewModel)
                    .amberFloatingSheet(detents: [.medium, .large])
            }
            .overlay {
                ChatVoiceCallImmersiveOverlayLeaf(owner: owner)
            }
            .sheet(isPresented: $shellState.isPresentingRemoteScreenPeek) {
                IOSRemoteScreenPeekSheet(
                    store: MacGatewayStore.shared,
                    targetDeviceId: owner.remoteScreenPeekTargetDeviceId
                )
                .amberFloatingSheet(detents: [.large])
            }
            .sheet(item: $shellState.activeMacApprovalCard) { approval in
                MacReadOnlyDiffApprovalSheet(
                    item: approval,
                    store: MacGatewayStore.shared.slot(for: approval.endpointRole),
                    onRequestModification: { card in
                        owner.beginMacModificationFromApproval(card)
                    }
                )
                .amberFloatingSheet(detents: [.medium, .large])
            }
            .alert(item: owner.userVisibleErrorBinding(editingMessage: false), content: owner.userVisibleAlert)
            .confirmationDialog(
                "删除这条消息？",
                isPresented: owner.pendingDeleteMessageBinding,
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let id = owner.pendingDeleteMessageId {
                        owner.viewModel.deleteMessage(messageId: id)
                    }
                    owner.pendingDeleteMessageId = nil
                }
                Button("取消", role: .cancel) { owner.pendingDeleteMessageId = nil }
            } message: {
                Text("删除后不可恢复。")
            }
    }
}

private struct ChatPersonaAndGatewaySheetsModifier: ViewModifier {
    let owner: ChatView
    @Binding var isPresentingEmbodimentHome: Bool
    @Binding var isPresentingPersonaStudio: Bool
    @Binding var isPresentingCloudGatewaySettings: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresentingEmbodimentHome) {
                // 顶部形象点击 → 形象人设（人设/记忆/灵感）；「更换形象」二级进原有配置页。
                AgentEmbodimentHomeSheet(
                    sharedSettings: owner.sharedSettings,
                    onStartConversation: { prompt in
                        owner.viewModel.inputText = prompt
                        owner.viewModel.sendMessage()
                    }
                )
                .amberFloatingSheet(detents: [.large])
            }
            .sheet(isPresented: $isPresentingPersonaStudio) {
                AmberPersonaStudioSheet(
                    sharedSettings: owner.sharedSettings
                )
                .amberFloatingSheet(detents: [.large])
            }
            .sheet(isPresented: $isPresentingCloudGatewaySettings) {
                NavigationStack {
                    AmberMultiDeviceSettingsView(
                        sharedSettings: owner.sharedSettings,
                        conversationStore: owner.conversationStore,
                        initialTab: owner.multiDeviceSettingsInitialTab,
                        onOpenCloudDialogue: {
                            isPresentingCloudGatewaySettings = false
                            owner.selectMainDialogueHost(useCloud: true)
                        }
                    )
                }
                .amberFloatingSheet(detents: [.large])
            }
    }
}

private struct ChatVoiceCallImmersiveOverlayLeaf: View {
    let owner: ChatView

    var body: some View {
        Group {
            if owner.voiceCallSession.isActive && owner.voiceCallSession.presentationMode == .immersiveOrb {
                VoiceCallImmersiveOverlayView(
                    session: owner.voiceCallSession,
                    ttsLevelMeter: IOSTTSPlayer.shared.levelMeter,
                    onPickFile: owner.presentReadingFileImporter,
                    onTakePhoto: owner.presentCamera,
                    onPickPhoto: owner.presentPhotosPicker
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(40)
            }
        }
        .animation(owner.reduceMotion ? nil : .snappy(duration: 0.24), value: owner.voiceCallSession.presentationMode)
        .animation(owner.reduceMotion ? nil : .snappy(duration: 0.22), value: owner.voiceCallSession.isActive)
    }
}

private struct ChatLifecycleObserversLeaf: View {
    let owner: ChatView

    var body: some View {
        ZStack {
            ChatComposerFocusObserverLeaf(owner: owner)
            ChatRouterAndStoreObserverLeaf(owner: owner)
            ChatGenerationObserverLeaf(owner: owner)
            ChatViewSignalObservers(
                viewModel: owner.viewModel,
                onArtifactSignal: { signal in
                    owner.refreshArtifactShelf(reason: signal.reason, messageRevision: signal.revision)
                },
                onRunActivityChange: {
                    owner.refreshChatListSummary()
                    owner.syncIslandPresentation()
                }
            )
            ChatTimelineActivityObserver(activityBox: owner.timelineActivityBox) {
                owner.currentTimelineActivity
            }
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ChatComposerFocusObserverLeaf: View {
    let owner: ChatView

    var body: some View {
        Color.clear
            .onChange(of: owner.composerState.isInputFocused) { wasFocused, isFocused in
                guard !wasFocused, isFocused else { return }
                owner.handleComposerFocusStarted()
            }
            .onChange(of: owner.composerState.activeDuetTab) { oldTab, newTab in
                ChatPanelSwitchPerfProbe.didSwitch(from: oldTab.rawValue, to: newTab.rawValue)
                owner.updateSpecialistBotReadState()
            }
            .onChange(of: owner.composerState.isModelSheetPresented && !owner.composerModelPickerEnabled) { _, becameReadOnly in
                if becameReadOnly { owner.composerState.isModelSheetPresented = false }
            }
            .onChange(of: owner.peerPreviewOccluded) { _, _ in owner.updatePeerPreviewVisibility() }
            .task(id: owner.siteMemoryApprovalLayoutSignal) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                owner.collapseSiteMemoryComposerIfNeeded()
            }
            .task(id: owner.isCloudModelTargetActive) {
                guard owner.isCloudModelTargetActive else { return }
                let cloudStore = MacGatewayStore.shared
                if (cloudStore.cloudConfig == nil || cloudStore.cloudConfigReadIssue != nil), !cloudStore.cloudConfigLoading {
                    await cloudStore.refreshCloudConfig()
                }
            }
    }
}

private struct ChatRouterAndStoreObserverLeaf: View {
    let owner: ChatView

    var body: some View {
        Color.clear
            .onAppear {
                IOSTTSPlayer.shared.attachSettingsStore(owner.sharedSettings)
                owner.topBarDynamicSignals.startObservingScreenshots()
                owner.handleChatAppear()
                owner.rememberJevSummaryRun(owner.viewModel.currentConversationRunId)
            }
            .onDisappear {
                owner.topBarDynamicSignals.stopObservingScreenshots()
                owner.artifactIndexController.cancel()
                IOSPersonalContextPickerCoordinator.shared.cancelActiveRequest()
                SpecialistBotStore.shared.clearActiveViewedConversation(owner.currentConversationIdString)
                MacGatewayStore.shared.peerScreenPreviewController.updateVisibility(
                    conversationId: nil, isChatTabVisible: false, isAppForeground: owner.scenePhase == .active
                )
            }
            .onChange(of: owner.isPresentingCloudGatewaySettings && !owner.router.path.isEmpty) { _, shouldDismissSheet in
                if shouldDismissSheet {
                    owner.isPresentingCloudGatewaySettings = false
                }
            }
            // 仅观察 store 的「切会话」修订号——它只在真正切到另一个会话时 +1，
            // 不受同会话落盘（生成中 tool start/result/complete）影响。
            .onChange(of: owner.router.phoneAutomationChatPresentationRevision) { _, _ in
                owner.composerState.activeDuetTab = .chat
            }
            .onChange(of: owner.router.localTaskPresentationRevision) { _, _ in
                owner.composerState.scopedCloudReply = nil
                _ = owner.composerState.takeUnifiedMacTarget()
                owner.composerState.activeDuetTab = .chat
            }
            .onChange(of: owner.router.sharePrefillRevision) { _, _ in
                _ = owner.composerState.takeUnifiedMacTarget()
                owner.composerState.activeDuetTab = .chat
                owner.composerState.sharePrefillNotice = MacGatewayStore.shared.hasAnyPairedEndpoint
                    ? macGatewayL("来自系统分享 · 可直接发送或切换底栏去向")
                    : macGatewayL("已预填来自系统分享的内容")
                owner.composerState.isInputFocused = true
            }
            .onChange(of: owner.router.duetTabSelectionRevision, initial: true) { _, _ in
                guard let targetTab = owner.router.consumePendingDuetTab() else { return }
                if targetTab != .chat {
                    owner.dismissKeyboard()
                    owner.composerState.isAttachExpanded = false
                }
                owner.composerState.activeDuetTab = targetTab
            }
            .onChange(of: owner.router.shortcutSubmissionRevision, initial: true) { _, _ in
                guard owner.router.consumePendingShortcutSubmission() else { return }
                owner.composerState.activeDuetTab = .chat
                owner.sendComposerMessage()
            }
            .onChange(of: owner.conversationStore.conversationSwitchedRevision) { _, _ in
                owner.handleConversationSwitch()
            }
            .onChange(of: owner.currentConversationIdString) { _, _ in owner.updatePeerPreviewVisibility() }
            .onChange(of: MacGatewayStore.shared.suggestionHostKey, initial: true) { _, host in
                owner.viewModel.setSuggestionHost(host)
                owner.viewModel.refreshCloudSuggestions(gateway: MacGatewayStore.shared)
            }
            .onChange(of: MacGatewayStore.shared.cloudSuggestionReplyID) { _, _ in
                owner.viewModel.refreshCloudSuggestions(gateway: MacGatewayStore.shared)
            }
            .onChange(of: MacGatewayStore.shared.selectedCloudDialogueWorkItemId) { _, _ in
                owner.viewModel.invalidateSuggestionRequest()
            }
            .onChange(of: owner.conversationStore.backgroundContentRevision) { _, _ in
                owner.handleBackgroundContentLanded()
            }
            .onChange(of: owner.displayedWebMountSession?.ownerRunId) { _, _ in
                owner.browserState.expandedWebMountSessionId = nil
            }
            .onChange(of: owner.sharedSettings.revision) { _, _ in
                owner.handleSharedSettingsRevisionChange()
            }
            .onChange(of: ChatEpisodeStore.shared.mutationRevision) { _, _ in
                owner.refreshChatListSummary()
                owner.syncIslandPresentation()
            }
            .onChange(of: owner.scenePhase) { _, newPhase in
                owner.updateSpecialistBotReadState()
                owner.syncIslandPresentation()
                if newPhase == .background {
                    owner.topBarDynamicSignals.noteEnteredBackground()
                } else if newPhase == .active {
                    owner.topBarDynamicSignals.noteReturnedToForeground(isUserTyping: owner.viewModel.hasDraftText)
                }
            }
    }
}

private struct ChatGenerationObserverLeaf: View {
    let owner: ChatView

    var body: some View {
        Color.clear
            .task(id: "\(owner.currentConversationIdString ?? ""): \(owner.viewModel.isGenerationActive)") {
                await owner.viewModel.observeIdleMailboxResults(conversationId: owner.viewModel.currentConversationId)
            }
            .onChange(of: owner.viewModel.pendingWebMountApproval?.id) { _, id in
                if owner.composerState.collapsedSiteMemoryComposerRequestId != nil {
                    owner.composerState.collapsedSiteMemoryComposerRequestId = owner.viewModel.pendingWebMountApproval?.siteMemoryChanges == nil ? nil : id
                }
            }
            .onChange(of: owner.viewModel.currentConversationRunId) { _, runId in
                owner.rememberJevSummaryRun(runId)
            }
            .onChange(of: owner.isHistoryRefreshBlocked) { _, isBlocked in
                if !isBlocked { owner.handleBackgroundContentLanded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .amberChatBackgroundJobDidTerminate)) { notification in
                guard let event = notification.object as? IOSChatBackgroundJobTerminalEvent else { return }
                owner.handleBackgroundJobTerminated(event)
            }
            .onReceive(NotificationCenter.default.publisher(for: .amberChatBackgroundJobStateDidChange)) { notification in
                guard let event = notification.object as? IOSChatBackgroundJobStateEvent,
                      event.conversationId == owner.currentConversationIdString else { return }
                owner.syncIslandPresentation()
            }
            .onChange(of: owner.viewModel.isGenerationActive) { _, generating in
                if generating { owner.topBarDynamicSignals.clearAfterglow() }
                owner.refreshChatListSummary()
                owner.syncIslandPresentation()
            }
            .onChange(of: owner.viewModel.isLoading) { _, _ in
                owner.refreshChatListSummary()
                owner.syncIslandPresentation()
            }
            .onChange(of: owner.viewModel.selectedFollowupRunId) { _, _ in
                owner.refreshChatListSummary()
                owner.syncIslandPresentation()
            }
    }
}


enum ChatAppearReloadDecision: Equatable {
    case fullInitialLoad
    case incrementalRefresh
    case skipReload

    static func resolve(
        storeChanged: Bool,
        lastSyncedSwitchRevision: Int?,
        currentSwitchRevision: Int,
        lastSyncedCurrentRevision: Int?,
        currentRevision: Int
    ) -> Self {
        if storeChanged || lastSyncedSwitchRevision != currentSwitchRevision {
            return .fullInitialLoad
        }
        if lastSyncedCurrentRevision != currentRevision {
            return .incrementalRefresh
        }
        return .skipReload
    }
}

private struct ChatGeometrySample: Equatable {
    let size: CGSize
    let safeAreaTop: CGFloat
}
