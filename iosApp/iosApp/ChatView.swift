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
    @State var browserState = ChatBrowserLocalState()
    @State var attachmentPickerState = ChatAttachmentPickerState()
    @State var composerState = ChatComposerLocalState()
    @State var composerStopRequestId: String?
    @State private var observedJevSummaryRunIds: [String: String] = [:]
    @State private var personalContextPicker = IOSPersonalContextPickerCoordinator.shared
    @State private var personalContextPhotoItems: [PhotosPickerItem] = []
    @State private var personalContextPhotoLoadID: UUID?
    @State private var artifactPinHandler = ChatArtifactPinHandler()
    @State private var toolUndoHandler = ChatToolUndoHandler()
    @Environment(RouterPath.self)  var router
    private var followGeneration: Bool { IOSChatRenderPreferences.shared.followGeneration }
    @State var scrollToBottomState = ChatScrollToBottomState()
    @State var timelineScrollActivity = ChatTimelineScrollActivityState()
    @State var latestViewportState = ChatViewportStateBox()
    @State var scrollToBottomTrigger = 0
    /// iPhone Duo 外屏右侧竖条是否承载了返回 / 新对话等操作。
    @State var sideRailActive = false
    @State var scrollToBottomSource: NativeTimelineBottomIntentSource = .button
    @State var chatSize: CGSize = .zero
    @State var requestedMessageAnchor: ChatMessageAnchor?
    @State var islandPresentation: ChatIslandPresentation?
    @State var islandHoldToken = 0
    @State var composerInputController = ComposerInputController()
    @State var chatListSummary = ChatListSummarySnapshot()
    @State var liveSummaryState = ChatLiveSummaryState()
    @State var timelineActivityBox = ChatTimelineActivityBox()
    @State var summaryHistoryCache = ChatListSummaryHistoryCache()
    @State var taskCountCache = ChatTaskCountCache()
    @State var artifactShelf = ChatArtifactShelfBox()
    /// 产物架索引的正文图片与生成式 UI 解析缓存；引用类型，命中与淘汰不触发视图刷新。
    @State var artifactContentCache = ConversationArtifactContentCache()
    @State var artifactIndexController = ChatArtifactIndexTaskController()
    @State var artifactShelfDismissRevision = 0
    @State var failureNoticeToken = 0
    @State var showsTaskFailure = false
    @State var failureMessageID: String?
    @State var topBarRecoverableFailureReason: String?
    @State var dockTapRegions = ChatDockTapRegions()
    @State var artifactShelfStripHeight: CGFloat = 0
    @State var messageEditDraft: ChatMessageEditDraft?
    @State var pendingDeleteMessageId: String?
    @State var isPresentingDuetTasks = false
    @State var isPresentingDuetWorkspace = false
    @State var isPresentingPersonaStudio = false
    @State var isPresentingEmbodimentHome = false
    @State var isPresentingCloudGatewaySettings = false
    @State var editingSpecialistBot: SpecialistBot? = nil
    @State var isPresentingCreateSpecialistBot = false
    @State var multiDeviceSettingsInitialTab: AmberMultiDeviceTab? = nil
    @State var duetSelectedToolTarget: ToolDetailTarget?
    @State var selectedVoiceCallSheet: VoiceCallTranscriptSheetTarget?
    @State var activeMacApprovalCard: MacGatewayApprovalCardItem?
    @State var topBarDynamicSignals = ChatTopBarDynamicSignalController()
    @State var isPresentingRemoteScreenPeek = false
    @State var remoteScreenPeekTargetDeviceId: String? = nil
    @State var voiceCallSession = VoiceCallSession.appSession
    @State private var lastSyncedSwitchRevision: Int?
    @State private var lastSyncedCurrentRevision: Int?
    @State private var needsAppearRefreshWhenIdle = false
    @Environment(IOSConversationStore.self)  var conversationStore
    @Environment(ConversationActivityCenter.self) var conversationActivityCenter
    @Environment(\.accessibilityReduceMotion)  var reduceMotion
    @Environment(\.scenePhase)  var scenePhase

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
        self._composerState = State(initialValue: initialComposerState)
    }

    var activeSpecialistBot: SpecialistBot? {
        SpecialistBotStore.shared.findByConversationId(currentConversationIdString)
    }

    private var specialistBotSlotCount: Int {
        1 + SpecialistBotStore.shared.bots.count
    }

    private var activeSpecialistBotSlotIndex: Int {
        guard let active = activeSpecialistBot,
              let idx = SpecialistBotStore.shared.bots.firstIndex(where: { $0.id == active.id }) else {
            return 0
        }
        return idx + 1
    }

    private var runningConversationIdSet: Set<String> {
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

    private var topBarContentClearance: CGFloat {
        ChatTopBarLayout.controlsHeight + ChatTopBarLayout.softEdgeExtension
            + artifactShelfStripHeight - ChatTopBarLayout.toolbarHeight
    }

    private var chatContent: some View {
        topBar(wrapping: ZStack {
            AmberThemePageBackground(surface: .app)
            ChatDialogueHostContent(isCloudSelected: isCloudHostActive) {
                messageList
                    .opacity(composerState.activeDuetTab == .chat ? 1 : 0)
                    .allowsHitTesting(composerState.activeDuetTab == .chat)
            } cloud: {
                AmberInlineCloudMainDialogueView(
                    store: MacGatewayStore.shared,
                    topInset: topBarContentClearance,
                    isInputFocused: composerState.isInputFocused,
                    onOpenPairingSettings: { isPresentingCloudGatewaySettings = true },
                    onDismissKeyboard: dismissKeyboard
                )
                .opacity(composerState.activeDuetTab == .chat ? 1 : 0)
                .allowsHitTesting(composerState.activeDuetTab == .chat)
            }
            .environment(
                \.amberIsUnderlyingSheetPresented,
                isAnyFloatingSheetPresented || composerState.activeDuetTab != .chat
            )

            // 冷启动：会话历史还没读上来时先顶上与最终页同构的中性骨架，
            // 不先闪欢迎空态再被真实消息替换。顶栏与输入区照常渲染，
            // 因此骨架消失时不会发生布局跳动。
            if awaitsConversationBootstrap {
                ChatStartupSkeleton(statusText: conversationStore.migrationStatusText)
                    .padding(.top, topBarContentClearance)
                    .zIndex(10)
                    .accessibilityHidden(conversationStore.migrationStatusText == nil)
            }

            if voiceCallSession.keepsCallSurfaceVisible && voiceCallSession.presentationMode == .inlineTalkBar {
                VStack {
                    Spacer()
                    VoiceCallTimelineBottomGlow(
                        phase: voiceCallSession.phase,
                        isMuted: voiceCallSession.isMuted
                    )
                }
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
                .transition(.opacity)
                .zIndex(8)
            }

            if let record = compactWebMountSession {
                VStack {
                    Spacer()
                    AgentBrowserTaskCompactBar(
                        record: record,
                        runSummary: viewModel.isGenerationActiveForCurrentConversation
                            ? liveSummaryState.browserTaskTitleCandidate
                            : nil,
                        showsOnlyShortcut: true,
                        onExpand: {
                            browserState.collapsedWebMountSessionId = nil
                            browserState.expandedWebMountSessionId = record.id
                        }
                    )
                    .padding(.horizontal, ChatLayout.contentHorizontalInset)
                    // The bottom inset already reserves the composer and activity bar.
                    .padding(.bottom, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(browserTaskTransition)
                .zIndex(9)
            }

            // Tap-outside scrim for the attachment glass panel or inline Argon panels (Tasks / Hubs).
            if composerState.isAttachExpanded || composerState.activeDuetTab != .chat {
                (composerState.activeDuetTab != .chat ? AmberTheme.surface : Color.black.opacity(0.06))
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if composerState.activeDuetTab != .chat {
                            withAnimation(.snappy(duration: 0.22)) {
                                composerState.activeDuetTab = .chat
                            }
                        } else {
                            withAnimation(.bouncy(duration: 0.38, extraBounce: 0.1)) {
                                composerState.isAttachExpanded = false
                            }
                        }
                    }
                    .transition(.opacity)
            }
        }
        .overlay {
            // The mounted button stays outside the stack's size calculation.
            ChatScrollToBottomOverlay(
                state: scrollToBottomState,
                hasMessages: chatListSummary.hasMessages,
                sideRailActive: sideRailActive,
                bottomPadding: scrollToBottomBottomPadding
            ) {
                scrollToBottomSource = .button
                scrollToBottomTrigger &+= 1
            }
            PeerScreenPreviewOverlay(
                controller: MacGatewayStore.shared.peerScreenPreviewController,
                topExclusionHeight: 56,
                bottomExclusionHeight: scrollToBottomBottomPadding + 48
            )
        })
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
                currentSize: chatSize,
                proposedSize: sample.size,
                safeAreaTop: sample.safeAreaTop,
                isModalSheetPresented: isAnyModalSheetPresented
            ) {
                chatSize = sample.size
            }
        }
        .animation(browserTaskVisibilityAnimation, value: compactWebMountSession?.id)
        .onChange(of: composerState.activeDuetTab) { oldTab, newTab in
            ChatPanelSwitchPerfProbe.didSwitch(from: oldTab.rawValue, to: newTab.rawValue)
            updateSpecialistBotReadState()
        }
        .onChange(of: peerPreviewOccluded) { _, _ in updatePeerPreviewVisibility() }
        .onChange(of: currentConversationIdString) { _, _ in updatePeerPreviewVisibility() }
        .onChange(of: displayedWebMountSession?.ownerRunId) { _, _ in
            browserState.expandedWebMountSessionId = nil
        }
        // Composer pinned to the bottom safe area via `.safeAreaInset` (NOT `.safeAreaBar`).
        // safeAreaBar added an adaptive Liquid Glass bar, but it caused two problems: (a) it
        // flipped to its dark variant over the terracotta backdrop, and (b) its under-bar
        // scrolling content overlapped the composer, so the expanding model / thinking / context
        // controls were clipped and the keyboard-dismiss tap could resign the field's focus the
        // moment it gained it — hiding those controls. safeAreaInset keeps the composer correctly
        // sized on its own crisp surfaces and does not overlap the scroll content.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ChatSubAgentActivityBar(
                    currentConversationId: currentConversationIdString,
                    isInputFocused: composerState.isInputFocused,
                    activityStore: activityStore,
                    onOpenSource: { sourceConversationId in
                        await openSubAgentSourceConversation(sourceConversationId)
                    }
                )
                .frame(height: collapsesComposerForSiteMemoryApproval ? 0 : nil, alignment: .top)
                .clipped()
                .opacity(collapsesComposerForSiteMemoryApproval ? 0 : 1)
                .allowsHitTesting(!collapsesComposerForSiteMemoryApproval)
                .accessibilityHidden(collapsesComposerForSiteMemoryApproval)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(composerState.subAgentActivityBarHeight - height) > 0.5 {
                        composerState.subAgentActivityBarHeight = height
                    }
                    let visible = height > 0
                    if composerState.isSubAgentBarVisible != visible { composerState.isSubAgentBarVisible = visible }
                }

                // 不再强制 light:原生 `.glassEffect` 本就按系统外观渲染(深色模式下渲染为深色玻璃),
                // 若把内容强制成 light,前景图标/文字会按浅色调色板解析成深灰,贴在深色玻璃上发暗。
                // 让 composer 跟随真实外观(与顶栏一致),图标与玻璃明暗才匹配。
                if !isCloudHostActive, !collapsesComposerForDuetPanel, !collapsesComposerForSiteMemoryApproval {
                    unifiedMacDelegationDock
                }
                inputBar
            }
        }
        .onChange(of: viewModel.pendingWebMountApproval?.id) { _, id in
            if composerState.collapsedSiteMemoryComposerRequestId != nil {
                composerState.collapsedSiteMemoryComposerRequestId = viewModel.pendingWebMountApproval?.siteMemoryChanges == nil ? nil : id
            }
        }
        .task(id: siteMemoryApprovalLayoutSignal) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            collapseSiteMemoryComposerIfNeeded()
        }
        .task(id: isCloudModelTargetActive) {
            guard isCloudModelTargetActive else { return }
            let cloudStore = MacGatewayStore.shared
            if (cloudStore.cloudConfig == nil || cloudStore.cloudConfigReadIssue != nil), !cloudStore.cloudConfigLoading {
                await cloudStore.refreshCloudConfig()
            }
        }
        .onChange(of: composerState.isModelSheetPresented && !composerModelPickerEnabled) { _, becameReadOnly in
            if becameReadOnly { composerState.isModelSheetPresented = false }
        }
        .sheet(isPresented: $composerState.isModelSheetPresented) {
            if isCloudModelTargetActive {
                CloudConfigSettingsView(sharedSettings: sharedSettings, store: MacGatewayStore.shared)
                    .environment(router)
                    .amberFloatingSheet(detents: [.large])
            } else {
                ComposerModelSheet(sharedSettings: sharedSettings, currentModel: composerCurrentModelSelection) { model in
                    sharedSettings.setCurrentAssistantChatModelId(model.id)
                    sharedSettings.syncLegacySettingsStoreForCurrentChat(settingsStore)
                    viewModel.reasoningLevel = sharedSettings.currentAssistantReasoningLevel()
                    viewModel.bumpMessageRevision(reason: .settingsRefresh)
                    composerState.isModelSheetPresented = false
                }
                .amberFloatingSheet(detents: [.medium, .large])
            }
        }
        .sheet(item: $messageEditDraft) { draft in
            ChatMessageEditSheet(draft: draft) { messageId, newText in
                viewModel.editMessage(messageId: messageId, newText: newText) {
                    if messageEditDraft?.messageId == messageId { messageEditDraft = nil }
                }
            } onCancel: {
                messageEditDraft = nil
            }
            .alert(item: userVisibleErrorBinding(editingMessage: true), content: userVisibleAlert)
            .amberFloatingSheet(detents: ChatMessageEditSheet.presentationDetents(for: draft.text))
        }
        .sheet(isPresented: $browserState.showWebMountDesktopBackends, onDismiss: {
            browserState.focusedRemoteWebMountSessionId = nil
        }) {
            WebMountDesktopBackendsView(
                controller: webMountController,
                focusedSessionId: browserState.focusedRemoteWebMountSessionId
            )
            .amberFloatingSheet(detents: [.large])
        }
        .fileImporter(
            isPresented: $attachmentPickerState.isImportingSelectedFile,
            allowedContentTypes: attachmentPickerState.readingCallId == nil ? [.item] : [.text] +
                ["md", "markdown", "txt"].compactMap { UTType(filenameExtension: $0) },
            allowsMultipleSelection: false
        ) { result in
            handleSelectedFileImport(result)
        }
        .photosPicker(
            isPresented: $attachmentPickerState.isPhotoPickerPresented,
            selection: $attachmentPickerState.photoPickerItems,
            maxSelectionCount: ChatViewModel.maxImagesPerMessage,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .compatible
        )
        .onChange(of: attachmentPickerState.photoPickerItems) { _, items in
            handlePhotoPickerSelection(items)
        }
        .sheet(isPresented: personalContactPickerPresented) {
            IOSContactPickerView(
                onSelect: { personalContextPicker.receiveContacts($0) },
                onCancel: { personalContextPicker.cancelActiveRequest() }
            )
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: personalPhotoPickerPresented,
            selection: $personalContextPhotoItems,
            maxSelectionCount: personalContextPicker.activeRequest?.maxSelectionCount ?? 4,
            matching: .images
        )
        .onChange(of: personalContextPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let loadID = UUID()
            personalContextPhotoLoadID = loadID
            Task { @MainActor in
                await personalContextPicker.receivePhotos(items)
                if personalContextPhotoLoadID == loadID {
                    personalContextPhotoItems = []
                    personalContextPhotoLoadID = nil
                }
            }
        }
        .iosPersonalContextJournalingPicker(
            isPresented: personalJournalingPickerPresented,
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
        .sheet(item: personalContextPreviewBinding) { preview in
            IOSPersonalContextHandoffSheet(
                preview: preview,
                isLoading: personalContextPicker.isLoading,
                onCancel: { personalContextPicker.cancelActiveRequest() },
                onConfirm: { personalContextPicker.confirmHandoff() }
            )
            .amberFloatingSheet(detents: [.medium, .large])
        }
        .fullScreenCover(isPresented: $attachmentPickerState.isCameraPresented, onDismiss: {
            if !attachmentPickerState.isCameraPresented { attachmentPickerState.cameraSelection = nil }
        }) {
            let selection = attachmentPickerState.cameraSelection
            CameraPicker { image in
                handleCameraImageSelection(image, for: selection)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $isPresentingDuetTasks) {
            AmberDuetTaskCenterSheet(
                gateway: MacGatewayStore.shared,
                subAgentStore: activityStore,
                onOpenTask: { task in openUnifiedTask(task) },
                onFollowupTask: { task in followupTaskInChat(task) },
                onOpenConversation: { convId in
                    if MacGatewayStore.shared.isCloudMainDialogueSelected {
                        MacGatewayStore.shared.setCloudMainDialogueSelected(false)
                    }
                    Task { @MainActor in
                        _ = await openSubAgentSourceConversation(convId)
                    }
                },
                onDelegateSuggestion: { prompt in
                    await delegatePromptToMainChat(prompt)
                }
            )
            .amberFloatingSheet(detents: [.medium, .large])
        }
        .sheet(isPresented: $isPresentingDuetWorkspace) {
            AmberDuetWorkspaceDrawerSheet(
                conversationStore: conversationStore,
                gateway: MacGatewayStore.shared,
                sharedSettings: sharedSettings,
                specialistBotStore: SpecialistBotStore.shared,
                runningConversationIds: runningConversationIdSet,
                onSelectConversation: { id in
                    Task { _ = await openSubAgentSourceConversation(id.toHexDashString()) }
                },
                onNewConversation: {
                    startNewChatTopic()
                },
                onOpenAllHistory: {
                    router.navigate(to: .home)
                },
                onNavigate: { destination in
                    router.navigate(to: destination)
                },
                onSelectMain: {
                    Task { await selectMainPersonaConversation() }
                },
                onSelectSpecialistBot: { bot in
                    Task { await selectSpecialistBotConversation(bot) }
                },
                onCreateSpecialistBot: {
                    isPresentingCreateSpecialistBot = true
                },
                onOpenEmbodimentHome: {
                    isPresentingEmbodimentHome = true
                }
            )
            .amberFloatingSheet(detents: AmberDuetWorkspaceDrawerSheet.preferredPresentationDetents)
        }
        .sheet(isPresented: $isPresentingCreateSpecialistBot) {
            SpecialistBotEditorSheet(
                bot: nil,
                store: SpecialistBotStore.shared,
                onSaved: { created in
                    Task { await selectSpecialistBotConversation(created) }
                }
            )
            .amberFloatingSheet(detents: [.large])
        }
        .sheet(item: $editingSpecialistBot) { bot in
            SpecialistBotEditorSheet(
                bot: bot,
                store: SpecialistBotStore.shared,
                onSaved: { _ in
                    syncIslandPresentation()
                },
                canDelete: {
                    viewModel.retryMutationRunId == nil && !conversationStore.isImportingConversationDocuments
                },
                onDeleted: { removed in
                    let isViewingRemoved = currentConversationIdString?
                        .caseInsensitiveCompare(removed.conversationId) == .orderedSame
                    if isViewingRemoved {
                        Task { await selectMainPersonaConversation(excluding: removed.conversationId) }
                    }
                }
            )
            .amberFloatingSheet(detents: [.large])
        }
        .sheet(isPresented: $isPresentingEmbodimentHome) {
            // 顶部形象点击 → 形象人设（人设/记忆/灵感）；「更换形象」二级进原有配置页。
            AgentEmbodimentHomeSheet(
                sharedSettings: sharedSettings,
                onStartConversation: { prompt in
                    viewModel.inputText = prompt
                    viewModel.sendMessage()
                }
            )
            .amberFloatingSheet(detents: [.large])
        }
        .sheet(isPresented: $isPresentingPersonaStudio) {
            AmberPersonaStudioSheet(
                sharedSettings: sharedSettings
            )
            .amberFloatingSheet(detents: [.large])
        }
        .sheet(isPresented: $isPresentingCloudGatewaySettings) {
            NavigationStack {
                AmberMultiDeviceSettingsView(
                    sharedSettings: sharedSettings,
                    conversationStore: conversationStore,
                    initialTab: multiDeviceSettingsInitialTab,
                    onOpenCloudDialogue: {
                        isPresentingCloudGatewaySettings = false
                        selectMainDialogueHost(useCloud: true)
                    }
                )
            }
            .amberFloatingSheet(detents: [.large])
        }
        .onChange(of: isPresentingCloudGatewaySettings && !router.path.isEmpty) { _, shouldDismissSheet in
            if shouldDismissSheet {
                isPresentingCloudGatewaySettings = false
            }
        }
        .sheet(item: $duetSelectedToolTarget) { target in
            ChatToolDetailSheet(
                tool: target.initialTool,
                live: target.initialTool.toolName.contains("subagent_dispatch")
                    ? SubAgentLiveRegistry.shared.model(forToolCallId: target.toolCallId)
                    : nil,
                onOpenSubagentConversation: { threadId in
                    router.navigate(to: .subAgentConversation(id: threadId))
                }
            )
            .amberFloatingSheet(detents: [.medium, .large])
        }
        .sheet(item: $selectedVoiceCallSheet) { target in
            VoiceCallTranscriptSheetView(target: target, viewModel: viewModel)
                .amberFloatingSheet(detents: [.medium, .large])
        }
        .overlay {
            if voiceCallSession.isActive && voiceCallSession.presentationMode == .immersiveOrb {
                VoiceCallImmersiveOverlayView(
                    session: voiceCallSession,
                    ttsLevelMeter: IOSTTSPlayer.shared.levelMeter,
                    onPickFile: presentReadingFileImporter,
                    onTakePhoto: presentCamera,
                    onPickPhoto: presentPhotosPicker
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(40)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: voiceCallSession.presentationMode)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: voiceCallSession.isActive)
        .onAppear {
            IOSTTSPlayer.shared.attachSettingsStore(sharedSettings)
            topBarDynamicSignals.startObservingScreenshots()
        }
        .onDisappear {
            topBarDynamicSignals.stopObservingScreenshots()
        }
        .sheet(isPresented: $isPresentingRemoteScreenPeek) {
            IOSRemoteScreenPeekSheet(
                store: MacGatewayStore.shared,
                targetDeviceId: remoteScreenPeekTargetDeviceId
            )
            .amberFloatingSheet(detents: [.large])
        }
        .sheet(item: $activeMacApprovalCard) { approval in
            MacReadOnlyDiffApprovalSheet(
                item: approval,
                store: MacGatewayStore.shared.slot(for: approval.endpointRole),
                onRequestModification: { card in
                    beginMacModificationFromApproval(card)
                }
            )
            .amberFloatingSheet(detents: [.medium, .large])
        }
    }

    var isAnyModalSheetPresented: Bool {
        isAnyFloatingSheetPresented
    }

    private var isAnyFloatingSheetPresented: Bool {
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
        chatContent
            .environment(\.chatToolUndoHandler, toolUndoHandler)
            .environment(\.amberIsUnderlyingSheetPresented, isAnyFloatingSheetPresented)
        // Measure the parent's proposal, before the bottom inset can grow to its ideal height.
        .onGeometryChange(for: ChatGeometrySample.self) { proxy in
            ChatGeometrySample(size: proxy.size, safeAreaTop: proxy.safeAreaInsets.top)
        } action: { sample in
            if ChatSheetDismissSmoothnessPolicy.shouldAcceptApprovalContainerHeightUpdate(
                currentHeight: composerState.approvalContainerHeight,
                proposedHeight: sample.size.height,
                safeAreaTop: sample.safeAreaTop,
                isModalSheetPresented: isAnyModalSheetPresented
            ) {
                composerState.approvalContainerHeight = sample.size.height
            }
        }
        .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
            // Observe taps alongside the existing controls/scroll views; do not
            // place a full-screen hit-test layer over the timeline.
            if dockTapRegions.isPanelOpen, !dockTapRegions.contains(tap.location) {
                artifactShelfDismissRevision &+= 1
            }
        })
        .amberSideRail(isActive: $sideRailActive, top: sideRailTopItems, bottom: sideRailBottomItems)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear {
            artifactIndexController.cancel()
            personalContextPicker.cancelActiveRequest()
            SpecialistBotStore.shared.clearActiveViewedConversation(currentConversationIdString)
            MacGatewayStore.shared.peerScreenPreviewController.updateVisibility(
                conversationId: nil, isChatTabVisible: false, isAppForeground: scenePhase == .active
            )
        }
        .alert(item: userVisibleErrorBinding(editingMessage: false), content: userVisibleAlert)
        .confirmationDialog(
            "删除这条消息？",
            isPresented: pendingDeleteMessageBinding,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let id = pendingDeleteMessageId {
                    viewModel.deleteMessage(messageId: id)
                }
                pendingDeleteMessageId = nil
            }
            Button("取消", role: .cancel) { pendingDeleteMessageId = nil }
        } message: {
            Text("删除后不可恢复。")
        }
        .onAppear {
            handleChatAppear()
            rememberJevSummaryRun(viewModel.currentConversationRunId)
        }
        .task(id: "\(currentConversationIdString ?? ""): \(viewModel.isGenerationActive)") {
            await viewModel.observeIdleMailboxResults(conversationId: viewModel.currentConversationId)
        }
        // 仅观察 store 的「切会话」修订号——它只在真正切到另一个会话时 +1，
        // 不受同会话落盘（生成中 tool start/result/complete）影响。
        // 这样落盘不再触发重灌历史 + 重建 ScrollView，消除抖动和「上滑看历史被甩回锚点」。
        // 消息内容同步由 generation 链路的 setMessages 负责，不靠这里。
        .onChange(of: router.phoneAutomationChatPresentationRevision) { _, _ in
            composerState.activeDuetTab = .chat
        }
        .onChange(of: router.localTaskPresentationRevision) { _, _ in
            composerState.scopedCloudReply = nil
            _ = composerState.takeUnifiedMacTarget()
            composerState.activeDuetTab = .chat
        }
        .onChange(of: router.sharePrefillRevision) { _, _ in
            _ = composerState.takeUnifiedMacTarget()
            composerState.activeDuetTab = .chat
            composerState.sharePrefillNotice = MacGatewayStore.shared.hasAnyPairedEndpoint
                ? macGatewayL("来自系统分享 · 可直接发送或切换底栏去向")
                : macGatewayL("已预填来自系统分享的内容")
            composerState.isInputFocused = true
        }
        .onChange(of: router.duetTabSelectionRevision, initial: true) { _, _ in
            guard let targetTab = router.consumePendingDuetTab() else { return }
            if targetTab != .chat {
                dismissKeyboard()
                composerState.isAttachExpanded = false
            }
            composerState.activeDuetTab = targetTab
        }
        .onChange(of: router.shortcutSubmissionRevision, initial: true) { _, _ in
            guard router.consumePendingShortcutSubmission() else { return }
            composerState.activeDuetTab = .chat
            sendComposerMessage()
        }
        .onChange(of: conversationStore.conversationSwitchedRevision) { _, _ in
            handleConversationSwitch()
        }
        .onChange(of: MacGatewayStore.shared.suggestionHostKey, initial: true) { _, host in
            viewModel.setSuggestionHost(host)
            viewModel.refreshCloudSuggestions(gateway: MacGatewayStore.shared)
        }
        .onChange(of: MacGatewayStore.shared.cloudSuggestionReplyID) { _, _ in
            viewModel.refreshCloudSuggestions(gateway: MacGatewayStore.shared)
        }
        .onChange(of: MacGatewayStore.shared.selectedCloudDialogueWorkItemId) { _, _ in
            viewModel.invalidateSuggestionRequest()
        }
        .onChange(of: viewModel.currentConversationRunId) { _, runId in
            rememberJevSummaryRun(runId)
        }
        .onChange(of: conversationStore.backgroundContentRevision) { _, _ in
            handleBackgroundContentLanded()
        }
        .onChange(of: isHistoryRefreshBlocked) { _, isBlocked in
            if !isBlocked { handleBackgroundContentLanded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .amberChatBackgroundJobDidTerminate)) { notification in
            guard let event = notification.object as? IOSChatBackgroundJobTerminalEvent else { return }
            handleBackgroundJobTerminated(event)
        }
        .onReceive(NotificationCenter.default.publisher(for: .amberChatBackgroundJobStateDidChange)) { notification in
            guard let event = notification.object as? IOSChatBackgroundJobStateEvent,
                  event.conversationId == currentConversationIdString else { return }
            syncIslandPresentation()
        }
        .onChange(of: composerState.isInputFocused) { wasFocused, isFocused in
            guard !wasFocused, isFocused else { return }
            handleComposerFocusStarted()
        }
        .background {
            ChatViewSignalObservers(
                viewModel: viewModel,
                onArtifactSignal: { signal in
                    refreshArtifactShelf(reason: signal.reason, messageRevision: signal.revision)
                },
                onRunActivityChange: {
                    refreshChatListSummary()
                    syncIslandPresentation()
                }
            )
            ChatTimelineActivityObserver(activityBox: timelineActivityBox) {
                currentTimelineActivity
            }
        }
        .onChange(of: sharedSettings.revision) { _, _ in
            handleSharedSettingsRevisionChange()
        }
        .onChange(of: viewModel.isGenerationActive) { _, generating in
            if generating { topBarDynamicSignals.clearAfterglow() }
            refreshChatListSummary()
            syncIslandPresentation()
        }
        .onChange(of: viewModel.isLoading) { _, _ in
            refreshChatListSummary()
            syncIslandPresentation()
        }
        .onChange(of: viewModel.selectedFollowupRunId) { _, _ in
            refreshChatListSummary()
            syncIslandPresentation()
        }
        .onChange(of: ChatEpisodeStore.shared.mutationRevision) { _, _ in
            refreshChatListSummary()
            syncIslandPresentation()
        }
        .onChange(of: scenePhase) { _, newPhase in
            updateSpecialistBotReadState()
            syncIslandPresentation()
            if newPhase == .background {
                topBarDynamicSignals.noteEnteredBackground()
            } else if newPhase == .active {
                topBarDynamicSignals.noteReturnedToForeground(isUserTyping: !viewModel.inputText.isEmpty)
            }
        }
    }

    private var personalContactPickerPresented: Binding<Bool> {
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

    private var personalPhotoPickerPresented: Binding<Bool> {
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

    private var personalJournalingPickerPresented: Binding<Bool> {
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

    private var personalContextPreviewBinding: Binding<IOSPersonalContextPreview?> {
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

    private func handleChatAppear() {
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

    private var isHistoryRefreshBlocked: Bool {
        viewModel.isGenerationActive || viewModel.isLoading || viewModel.currentRun.state.routingTail != nil
    }

    private func updateSpecialistBotReadState() {
        let store = SpecialistBotStore.shared
        store.rememberMainConversationIfApplicable(currentConversationIdString)
        let isViewingChat = scenePhase == .active && composerState.activeDuetTab == .chat
        store.setActiveViewedConversation(isViewingChat ? currentConversationIdString : nil)
        updatePeerPreviewVisibility()
    }

    private var peerPreviewOccluded: Bool {
        isAnyModalSheetPresented || browserState.expandedWebMountSessionId != nil || isCloudHostActive || composerState.isAttachExpanded
    }

    private func updatePeerPreviewVisibility() {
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
        let bots = SpecialistBotStore.shared.bots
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

    private func handleBackgroundJobTerminated(_ event: IOSChatBackgroundJobTerminalEvent) {
        guard let currentConversationId = currentConversationIdString,
              event.conversationId == currentConversationId else { return }
        handleBackgroundContentLanded(forceReload: true)
        _ = viewModel.reconcileOrphanSteerQueueIfIdle(state: viewModel.currentRun.state)
    }

    /// 后台生成/工具回填落盘后的定向上屏:三重门控,绝不打扰进行中的前台流式,
    /// 也绝不因别的会话的后台完成而重灌当前会话。
    private func handleBackgroundContentLanded(forceReload: Bool = false) {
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

    private func handleComposerFocusStarted() {
        guard Self.shouldFollowBottomOnComposerFocus(viewportState: latestViewportState.value) else { return }
        scrollToBottomSource = .composerFocus
        scrollToBottomTrigger &+= 1
    }

    static func shouldFollowBottomOnComposerFocus(viewportState: ChatViewportState) -> Bool {
        viewportState.isAtBottom && !viewportState.followPaused
    }

    private func handleSharedSettingsRevisionChange() {
        repairCurrentChatModelIfNeeded()
        viewModel.bumpMessageRevision(reason: .settingsRefresh)
        // 关闭/开启生成式 UI 后，产物架与气泡同步增减 HTML 条目。
        refreshArtifactShelf(reason: .settingsRefresh)
    }

    private func userVisibleAlert(_ error: IOSUserVisibleError) -> Alert {
        Alert(
            title: Text(error.title),
            message: Text(error.message),
            dismissButton: .default(Text("好")) { conversationStore.clearUserVisibleError() }
        )
    }

    private func userVisibleErrorBinding(editingMessage: Bool) -> Binding<IOSUserVisibleError?> {
        Binding(
            get: { (messageEditDraft != nil) == editingMessage ? conversationStore.lastUserVisibleError : nil },
            set: { newValue in
                if newValue == nil {
                    conversationStore.clearUserVisibleError()
                }
            }
        )
    }

    private var pendingDeleteMessageBinding: Binding<Bool> {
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

    private func rememberJevSummaryRun(_ runId: String?) {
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

    private var sideRailTopItems: [AmberSideRailItem] {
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
    private var sideRailBottomItems: [AmberSideRailItem] {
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
    private var awaitsConversationBootstrap: Bool {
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

    private func topBar(wrapping dialogue: some View) -> some View {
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
            dialogue: AnyView(dialogue)
        )
            .onAppear { syncIslandPresentation() }
            .onChange(of: topIslandState) { _, _ in syncIslandPresentation() }
    }

    @ViewBuilder
    private var unifiedMacDelegationDock: some View {
        let macGateway = MacGatewayStore.shared
        if macGateway.hasAnyPairedEndpoint {
            UnifiedMacStandaloneApprovalDock(
                conversationId: currentConversationIdString,
                onOpenApproval: { approval in
                    activeMacApprovalCard = approval
                }
            )
            .id(currentConversationIdString)
        }
    }

    // MARK: - Message List

    private var messageList: some View {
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
            .modifier(ChatCompletionFeedbackVisibility(
                owner: viewModel.completionFeedback,
                isVisible: scenePhase == .active && composerState.activeDuetTab == .chat && !isCloudHostActive
            ))
            .id(NativeChatTimelineSessionIdentity.viewID(conversationId: conversationStore.currentConversationID))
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
