import AppKit
@preconcurrency import GatewayCore
import SwiftUI
import UniformTypeIdentifiers

struct DesktopWorkspaceView: View {
    @Bindable var workspace: DesktopWorkspace
    let searchRequest: Int
    var findRequest = 0
    var commandPaletteRequest = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.desktopLiquidMorphPreviewProgress) private var morphPreviewProgress
    @FocusState private var searchFocused: Bool
    @State private var renameID: UUID?
    @State private var renameTitle = ""
    @State private var deleteID: UUID?
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var toolbarCapsuleProgress: CGFloat = 0.0
    @State private var transcriptFocus: DesktopTranscriptFocus?
    @State private var insightsPresented = false
    @State private var shelfPresented = false
    @State private var filesPresented = false
    @State private var tasksPresented = false
    @State private var pluginInspectorPresented = false
    @State private var commandPalettePresented = false
    @State private var agentSoulPresented = false
    @State private var avatarHandoffs: [UUID: UUID] = [:]
    @State private var botEditorMode: DesktopSpecialistBotEditorMode?
    @State private var botDeletionError: String?
    @State private var deleteBotTarget: DesktopSpecialistBot?
    @State private var knowledgePresented = false
    @State private var backupPresented = false
    @State private var collaborationsPresented = false
    @State private var recipesPresented = false
    @State private var searchSettingsPresented = false
    @State private var imageGenerationOwner: ImageGenerationOwner?
    @State private var composerFocusRequest = 0
    @State private var hoveredRow: UUID?
    @AppStorage("desktop.inspector.visible") private var inspectorVisible = true
    @State private var inspectorDocked = false
    /// Detail-column width from which the inspector docks beside the transcript (680 column + margins + 300 panel).
    static let inspectorDockWidth: CGFloat = 1080
    @State private var markTaps = 0

    private struct ImageGenerationOwner: Identifiable { let id: UUID }

    private var displayedConversations: [DesktopConversationSearchResult] {
        workspace.sidebarResults
    }

    private var panelAnimation: Animation {
        DesktopLiquidMotion.panelAnimation(reduceMotion: reduceMotion)
    }

    private var toolbarCapsuleAnimation: Animation {
        DesktopLiquidMotion.toolbarCapsuleAnimation(reduceMotion: reduceMotion)
    }

    var body: some View {
        GeometryReader { windowGeometry in
            let sidebarShown = columnVisibility != .detailOnly
            let detailWidth = windowGeometry.size.width - (sidebarShown ? 288 : 0)
            let docked = inspectorVisible && detailWidth >= Self.inspectorDockWidth
            HStack(alignment: .top, spacing: 0) {
                if sidebarShown {
                    sidebar
                        .frame(width: 288, height: windowGeometry.size.height)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .topLeading)).combined(with: .offset(x: -14)),
                                    removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .topLeading)).combined(with: .offset(x: -14))
                                )
                        )
                }
                if workspace.activeSurface == .personalTasks {
                    DesktopPersonalTasksView(
                        workspace: workspace,
                        onOpenConversation: { conversation in
                            workspace.select(conversation)
                        },
                        onFocusComposer: { composerFocusRequest += 1 },
                        onOpenScheduleBoard: (workspace.scheduler != nil && workspace.plugins.isCoreEnabled(.taskBoard))
                            ? { workspace.showsTaskBoard = true }
                            : nil
                    )
                    .transition(.opacity)
                } else if workspace.activeSurface == .notesWall {
                    DesktopNotesWallView(
                        workspace: workspace,
                        onFocusComposer: { composerFocusRequest += 1 }
                    )
                    .transition(.opacity)
                } else if workspace.showsTaskBoard, let scheduler = workspace.scheduler {
                    DesktopBoardView(workspace: workspace, scheduler: scheduler) { conversation in
                        workspace.showsTaskBoard = false
                        workspace.select(conversation)
                    }
                    .transition(.opacity)
                } else if case .pluginView(let pluginID, let viewID) = workspace.activeSurface {
                    DesktopPluginWorkspaceView(
                        workspace: workspace,
                        pluginID: pluginID,
                        viewID: viewID,
                        onFocusComposer: { composerFocusRequest += 1 }
                    )
                    .transition(.opacity)
                } else {
                    VStack(spacing: 0) {
                        dynamicAvatarBadge
                        if let source = workspace.selectedID {
                            let pointer = workspace.handoffSourcePointer(for: source)
                            if let record = workspace.continuityContext(for: source) {
                                DesktopContinuitySourceBar(
                                    record: record,
                                    returnPointer: (workspace.cloudSelf?.connection != nil && workspace.cloudSelf?.cloudFeatureAvailability.handoffSupported == true) ? pointer : nil,
                                    onReturnResult: {
                                        guard let pointer, let store = workspace.cloudSelf else { return }
                                        returnHandoffResult(source: source, pointer: pointer, store: store)
                                    }
                                )
                            } else if let pointer,
                                      let store = workspace.cloudSelf,
                                      store.connection != nil,
                                      store.cloudFeatureAvailability.handoffSupported {
                                handoffReturnResultBar(source: source, pointer: pointer, store: store)
                            }
                        }
                        if workspace.isLoading {
                            ProgressView("正在读取会话…").frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if workspace.isLoadingSelectedConversation {
                            ProgressView("正在读取消息…").frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if workspace.selectedConversationUnavailable {
                            ContentUnavailableView {
                                Label("暂时无法读取会话", systemImage: "exclamationmark.bubble")
                            } description: {
                                Text("原始数据已保留。请检查文件权限后重试。")
                            } actions: {
                                Button("重新读取") { workspace.reloadSelectedConversation() }
                            }
                        } else if workspace.selectedConversationHasMessages {
                            ZStack(alignment: .bottom) {
                                DesktopSelectedTranscript(workspace: workspace, focusRequest: transcriptFocus, findRequest: findRequest)
                                    .id(workspace.selectedID)
                                if workspace.voiceCall.isActive {
                                    DesktopVoiceCallBottomGlow(
                                        phase: workspace.voiceCall.phase,
                                        isMuted: workspace.voiceCall.isMuted
                                    )
                                }
                            }
                            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 10)), removal: .opacity))
                        } else {
                            welcome
                                .transition(.opacity.combined(with: .scale(scale: 0.985)))
                        }
                        if let error = workspace.errorMessage {
                            errorBanner(error)
                        }
                        if let task = workspace.agentTasks.records.first(where: { $0.conversationID == workspace.selectedID && $0.approval != nil }) {
                            DesktopToolApprovalCard(task: task, tasks: workspace.agentTasks)
                                .id(task.approval?.id)
                                .frame(maxWidth: DesktopTheme.contentWidth)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 8)
                        }
                        if let runID = workspace.composerRunID, let run = workspace.collaborations.runs.first(where: { $0.id == runID }) {
                            DesktopCollaborationProgress(run: run, onOpen: { collaborationsPresented = true },
                                onStop: { workspace.collaborations.cancel(runID) })
                                .frame(maxWidth: DesktopTheme.contentWidth)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 8)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        DesktopComposer(workspace: workspace, focusRequest: composerFocusRequest, onOpenCollaborations: { collaborationsPresented = true })
                            .disabled(workspace.isLoading || workspace.isLoadingSelectedConversation || workspace.selectedConversationUnavailable || workspace.isManagingBackup)
                    }
                    .animation(.spring(response: 0.38, dampingFraction: 0.86), value: workspace.selectedID)
                    .frame(maxWidth: .infinity, maxHeight: windowGeometry.size.height)
                }
                if docked, workspace.activeSurface == .chat {
                    DesktopInspector(workspace: workspace,
                        onLocate: { messageID in
                            guard let conversationID = workspace.selectedID else { return }
                            transcriptFocus = DesktopTranscriptFocus(conversationID: conversationID, messageID: messageID)
                        },
                        onOpenFiles: { filesPresented = true },
                        onOpenTasks: { tasksPresented = true },
                        onFocusComposer: { composerFocusRequest += 1 })
                        .frame(width: 324, height: windowGeometry.size.height)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)).combined(with: .offset(x: 12)),
                                    removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing))
                                )
                        )
                }
            }
            .animation(panelAnimation, value: sidebarShown)
            .animation(panelAnimation, value: docked)
            .onChange(of: docked, initial: true) { old, value in
                inspectorDocked = value
                let target: CGFloat = (!value && workspace.activeSurface == .chat) ? 1.0 : 0.0
                if old != value {
                    withAnimation(toolbarCapsuleAnimation) { toolbarCapsuleProgress = target }
                } else {
                    toolbarCapsuleProgress = target
                }
            }
            .onChange(of: workspace.activeSurface) { _, surface in
                let target: CGFloat = (!inspectorDocked && surface == .chat) ? 1.0 : 0.0
                withAnimation(toolbarCapsuleAnimation) { toolbarCapsuleProgress = target }
            }
        }
        .background { DesktopAmbientCanvas() }
        .safeAreaInset(edge: .top, spacing: 0) {
            crossDeviceWave2TopBanners
        }
        .onAppear {
            bindWave2CrossDeviceHooks()
        }
        .navigationTitle(windowTitle)
        .toolbar { toolbar }
        .toolbarBackground(DesktopTheme.paper, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .sheet(isPresented: Binding(
            get: { workspace.cloudDialoguePresented },
            set: { workspace.setCloudDialoguePresented($0) }
        )) {
            if let store = workspace.cloudSelf, let session = store.dialogueSession {
                DesktopCloudDialogueView(
                    store: store, session: session, agentDisplayName: workspace.agentSoul.displayName,
                    specialistBots: workspace.specialistBots.bots, onSelectBot: workspace.selectSpecialistBot
                )
                .id(ObjectIdentifier(session))
            }
        }
        .sheet(item: $botEditorMode) { mode in
            DesktopSpecialistBotEditorSheet(workspace: workspace, mode: mode)
        }
        .sheet(isPresented: $filesPresented) { DesktopWorkspaceFilesView(workspace: workspace) }
        .sheet(isPresented: $tasksPresented) { DesktopAgentTasksView(workspace: workspace) }
        .sheet(isPresented: $backupPresented) { DesktopBackupView(workspace: workspace) }
        .sheet(isPresented: $collaborationsPresented) {
            DesktopCollaborationsView(workspace: workspace) { conversationID, messageID in
                transcriptFocus = DesktopTranscriptFocus(conversationID: conversationID, messageID: messageID)
                workspace.select(conversationID)
                collaborationsPresented = false
            }
        }
        .sheet(isPresented: $recipesPresented) { DesktopRecipesView(workspace: workspace) }
        .sheet(isPresented: $searchSettingsPresented) { DesktopSearchSettingsView(settings: workspace.searchSettings) }
        .sheet(item: $imageGenerationOwner) { owner in
            DesktopImageGenerationView(workspace: workspace, ownerID: owner.id)
        }
        .sheet(isPresented: $agentSoulPresented) {
            DesktopAgentSoulSheet(soulStore: workspace.agentSoul, cloudSelf: workspace.cloudSelf)
        }
        .sheet(isPresented: $knowledgePresented) {
            DesktopKnowledgeView(
                store: workspace.knowledge,
                soulStore: workspace.agentSoul,
                cloudSelf: workspace.cloudSelf,
                conversationIDs: Set(workspace.summaries.map(\.id))
            ) { conversationID, messageID in
                transcriptFocus = messageID.map { DesktopTranscriptFocus(conversationID: conversationID, messageID: $0) }
                workspace.select(conversationID)
                knowledgePresented = false
            }
        }
        .sheet(isPresented: $commandPalettePresented) {
            DesktopCommandPaletteView(
                workspace: workspace,
                onDismiss: { commandPalettePresented = false },
                onFocusComposer: { composerFocusRequest += 1 },
                onOpenAgentSoul: { agentSoulPresented = true },
                onCreateSpecialistBot: { botEditorMode = .create }
            )
        }
        .sheet(item: Binding(
            get: { workspace.plugins.activeModal },
            set: { workspace.plugins.activeModal = $0 }
        )) { modal in
            DesktopPluginModalSheet(workspace: workspace, modal: modal)
        }
        .onChange(of: commandPaletteRequest) {
            commandPalettePresented = true
        }
        .onChange(of: searchRequest) {
            columnVisibility = .all
            searchFocused = true
        }
        .task(id: workspace.scheduler != nil && workspace.plugins.isCoreEnabled(.taskBoard)) {
            guard workspace.scheduler != nil, workspace.plugins.isCoreEnabled(.taskBoard) else { return }
            while !Task.isCancelled {
                workspace.refreshBoardBadge()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .alert("重命名会话", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
            TextField("会话名称", text: $renameTitle)
            Button("取消", role: .cancel) { renameID = nil }
            Button("保存") {
                if let id = renameID { workspace.rename(id, title: renameTitle) }
                renameID = nil
            }
            .disabled(renameTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("删除这个会话？", isPresented: Binding(get: { deleteID != nil }, set: { if !$0 { deleteID = nil } }), titleVisibility: .visible) {
            Button("删除会话", role: .destructive) {
                if let id = deleteID { workspace.delete(id) }
                deleteID = nil
            }
            Button("取消", role: .cancel) { deleteID = nil }
        } message: {
            Text("会话及消息将从这台 Mac 移除。")
        }
        .confirmationDialog("删除专职 Bot？", isPresented: Binding(get: { deleteBotTarget != nil }, set: { if !$0 { deleteBotTarget = nil } }), titleVisibility: .visible) {
            Button("删除 Bot", role: .destructive) {
                if let bot = deleteBotTarget {
                    do { try workspace.deleteSpecialistBot(id: bot.id) }
                    catch { botDeletionError = error.localizedDescription }
                }
                deleteBotTarget = nil
            }
            Button("取消", role: .cancel) { deleteBotTarget = nil }
        } message: {
            if let bot = deleteBotTarget {
                Text("将移除专职 Bot「\(bot.name)」及其独立会话；若当前正在查看该 Bot，会自动回到主对话。")
            }
        }
        .alert("无法删除专职 Bot", isPresented: Binding(
            get: { botDeletionError != nil },
            set: { if !$0 { botDeletionError = nil } }
        )) {
            Button("好", role: .cancel) { botDeletionError = nil }
        } message: {
            Text(botDeletionError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top Brand & New Conversation Header
            HStack(spacing: 10) {
                DesktopAmberMark(size: 22, taps: $markTaps)
                Button {
                    agentSoulPresented = true
                } label: {
                    Text(workspace.agentSoul.isDefault ? "Amber" : workspace.agentSoul.displayName)
                        .font(DesktopTheme.serif(size: 18, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("形象人设")
                .accessibilityLabel("形象人设")
                Spacer()
                if workspace.cloudSelf?.dialogueSession != nil {
                    Button { workspace.setCloudDialoguePresented(true) } label: {
                        Image(systemName: "cloud").accessibilityLabel("云端对话")
                    }
                    .buttonStyle(.borderless)
                    .help("打开云端对话")
                }
                Button { workspace.createConversation() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text("新建")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                }
                .buttonStyle(.desktopActionPill)
                .disabled(workspace.isLoading || workspace.isManagingBackup)
                .help("新建会话 ⌘N")
                .accessibilityLabel("新建会话")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 14)

            // Search Field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                TextField("搜索会话", text: $workspace.searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("conversation-search")
                if workspace.isSearching && !displayedConversations.isEmpty {
                    ProgressView().controlSize(.mini).help("正在搜索所有会话")
                }
                if !workspace.searchText.isEmpty {
                    Button { workspace.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .accessibilityLabel("清空搜索")
                } else {
                    DesktopKeycap(text: "⇧⌘F")
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(DesktopTheme.paper, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(searchFocused ? DesktopTheme.honeyEdge : DesktopTheme.hairline, lineWidth: 1)
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 16)

            // Workspace Apps Section
            Text("工作台")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .padding(.horizontal, 22)
                .padding(.bottom, 6)
            personalTasksRow
            notesWallRow
            if !workspace.plugins.activeWorkspaceViews.isEmpty { pluginWorkspaceRows }

            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 14)

            if let error = workspace.searchErrorMessage {
                HStack(alignment: .top, spacing: 7) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("重试") { workspace.retrySearch() }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            // Conversation Groups ScrollView
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if !workspace.specialistBots.bots.isEmpty {
                        VStack(spacing: 4) {
                            specialistBotsSection
                            Rectangle()
                                .fill(DesktopTheme.hairline)
                                .frame(height: 1)
                        }
                    }
                    ForEach(sidebarGroups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)
                            ForEach(group.items) { conversation in
                                conversationRow(conversation)
                                    .onTapGesture { selectResult(conversation) }
                                    .accessibilityAddTraits(workspace.selectedID == conversation.id ? [.isSelected, .isButton] : .isButton)
                                    .contextMenu {
                                        Button(conversation.isPinned ? "取消置顶" : "置顶", systemImage: conversation.isPinned ? "pin.slash" : "pin") {
                                            workspace.togglePin(conversation.id)
                                        }
                                        Button("重命名", systemImage: "pencil") {
                                            renameID = conversation.id
                                            renameTitle = conversation.title
                                        }
                                        if workspace.titles.activeOwners.contains(conversation.id) {
                                            Button("取消生成标题", systemImage: "stop") { workspace.titles.cancel(conversation.id) }
                                        } else {
                                            Button("生成标题", systemImage: "character.cursor.ibeam") { generateTitle(for: conversation.id) }
                                                .disabled(workspace.isManagingBackup
                                                    || workspace.isConversationMutatingBranch(conversation.id)
                                                    || workspace.isConversationGenerating(conversation.id)
                                                    || conversation.messageCount == 0)
                                        }
                                        Divider()
                                        Button("删除会话", systemImage: "trash", role: .destructive) { deleteID = conversation.id }
                                    }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveSelection(-1) }
            .onKeyPress(.downArrow) { moveSelection(1) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if displayedConversations.isEmpty && (workspace.specialistBots.bots.isEmpty || !workspace.searchText.isEmpty) {
                    if workspace.isSearching {
                        ProgressView("正在搜索…").controlSize(.small)
                    } else {
                        Text(workspace.searchText.isEmpty ? "从一条消息开始" : "没有匹配的会话")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                }
            }

            // Bottom Dock Footer
            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 16)
            HStack(spacing: 12) {
                SettingsLink {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12))
                        Text("设置")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(height: 28)
                }
                .buttonStyle(.borderless)
                .help("设置 ⌘,")

                Menu {
                    Button("命令面板…", systemImage: "command") { commandPalettePresented = true }
                    Divider()
                    Button("形象人设", systemImage: "person.crop.circle.badge.sparkles") { agentSoulPresented = true }
                    Button("新建专职 Bot…", systemImage: "sparkles.rectangle.stack") { botEditorMode = .create }
                    Button("会话文件", systemImage: "folder") { filesPresented = true }
                        .disabled(workspace.selectedID == nil)
                    Button("任务", systemImage: "checklist") { workspace.openPersonalTasksSurface() }
                    Button("动态", systemImage: "note.text") { workspace.openNotesWallSurface() }
                    Button("工具任务记录", systemImage: "terminal") { tasksPresented = true }
                    if workspace.plugins.isCoreEnabled(.knowledge) {
                        Button("知识与偏好", systemImage: "brain") { knowledgePresented = true }
                    }
                    if workspace.plugins.isCoreEnabled(.collaborations) {
                        Button("多模型协作", systemImage: "person.3") { collaborationsPresented = true }
                            .disabled(workspace.selectedID == nil || workspace.selectedConversationUnavailable)
                    }
                    if workspace.plugins.isCoreEnabled(.recipes) {
                        Button("Recipe 自动流程", systemImage: "list.number") { recipesPresented = true }
                    }
                    if workspace.scheduler != nil && workspace.plugins.isCoreEnabled(.taskBoard) {
                        Button("任务看板", systemImage: "clock") { workspace.showsTaskBoard = true }
                    }
                    if workspace.plugins.isCoreEnabled(.imageGeneration) {
                        Button("图片生成", systemImage: "photo.badge.plus") {
                            if let owner = workspace.imageGeneration.isRunning ? workspace.imageGeneration.ownerID : workspace.selectedID {
                                imageGenerationOwner = ImageGenerationOwner(id: owner)
                            }
                        }
                        .disabled(workspace.selectedID == nil || workspace.selectedConversationUnavailable)
                    }
                    if !workspace.plugins.activeWorkspaceViews.isEmpty {
                        Divider()
                        ForEach(workspace.plugins.activeWorkspaceViews) { entry in
                            Button(entry.title, systemImage: entry.symbol) {
                                workspace.openPluginView(pluginID: entry.pluginID, viewID: entry.viewID)
                            }
                        }
                    }
                    Divider()
                    Button("联网搜索设置", systemImage: "globe") { searchSettingsPresented = true }
                    Button("备份与恢复", systemImage: "externaldrive") { backupPresented = true }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 11.5))
                        Text("工作台")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(height: 28)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer()

                Menu {
                    if let store = workspace.cloudSelf,
                       store.connection != nil,
                       store.cloudFeatureAvailability.handoffSupported,
                       workspace.hasSelectedConversation {
                        let otherDevices = store.pairedDeviceListEntries.filter { $0.deviceId != store.connection?.deviceId }
                        if otherDevices.count == 1, let single = otherDevices.first {
                            Button("接力到 \(single.name)", systemImage: "arrow.triangle.branch") {
                                handoffCurrentConversation(to: single.deviceId, store: store)
                            }
                        } else if !otherDevices.isEmpty {
                            Menu("接力当前对话到…", systemImage: "arrow.triangle.branch") {
                                ForEach(otherDevices) { device in
                                    Button("\(device.name)\(device.online ? " · 在线" : "")") {
                                        handoffCurrentConversation(to: device.deviceId, store: store)
                                    }
                                }
                            }
                        }
                        Divider()
                    }
                    Button("导入会话…", systemImage: "square.and.arrow.down") { DesktopFileActions.importConversation(workspace) }
                        .disabled(workspace.isLoading)
                    Menu("导出当前会话", systemImage: "square.and.arrow.up") { exportActions }
                        .disabled(!workspace.hasSelectedConversation)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .frame(width: 28, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("导入与导出")
            }
            .tint(DesktopTheme.inkSecondary)
            .padding(.horizontal, 18)
            .frame(height: 46)
        }
        .desktopGlass(cornerRadius: 20)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    private func moveSelection(_ step: Int) -> KeyPress.Result {
        let ordered = sidebarGroups.flatMap(\.items)
        guard !ordered.isEmpty else { return .ignored }
        let index = ordered.firstIndex { $0.id == workspace.selectedID }.map { $0 + step } ?? 0
        guard ordered.indices.contains(index) else { return .handled }
        selectResult(ordered[index])
        return .handled
    }

    @ViewBuilder
    private var crossDeviceWave2TopBanners: some View {
        if let store = workspace.cloudSelf {
            VStack(spacing: 0) {
                DesktopCrossDeviceApprovalsBanner(store: store)
                DesktopIncomingHandoffBanner(store: store, onAccept: { handoff in
                    Task {
                        guard !workspace.isLoading else { return }
                        let origin = workspace.selectedID
                        let unified = store.unifiedIncomingHandoffs.first(where: { $0.id == handoff.id })
                            ?? DesktopUnifiedHandoffItem(legacy: handoff)
                        guard await workspace.startConversationFromHandoff(unified) != nil else {
                            store.notice = .init(text: "暂时无法载入接力内容，请重试", isError: true)
                            return
                        }
                        _ = await store.dismissIncomingHandoff(handoff)
                        workspace.updateCrossDeviceCardStatus(cardId: "handoff:in:\(handoff.id)", status: .done, conversationID: origin)
                    }
                }, onAcceptCheckpoint: { checkpoint in
                    Task {
                        guard !workspace.isLoading else { return }
                        guard await workspace.startConversationFromCheckpoint(checkpoint) != nil else {
                            store.notice = .init(text: "暂时无法接续该设备进度，请重试", isError: true)
                            return
                        }
                    }
                })
            }
        }
    }

    private func bindWave2CrossDeviceHooks() {
        guard let store = workspace.cloudSelf else { return }
        store.boundPersonalTodoStore = workspace.personalTodos
        store.activeCrossDeviceCardInserter = { [weak workspace] card, conversationId in
            await workspace?.persistCrossDeviceCard(card, conversationIdHex: conversationId) ?? false
        }
        store.activeScreenVideoCardInserter = { [weak workspace] card, video, conversationId in
            await workspace?.persistScreenVideoCard(card, video: video, conversationIdHex: conversationId) ?? false
        }
        store.activeOrchestrationCardInserter = { [weak workspace] card, conversationId in
            await workspace?.persistOrchestrationCard(card, conversationIdHex: conversationId) ?? false
        }
        store.activeReturnResultHandoffHandler = { [weak workspace] handoff in
            await workspace?.applyReturnResultHandoff(handoff) ?? false
        }
        store.activeCrossDeviceCardStatusUpdater = { [weak workspace] cardId, status in
            workspace?.updateCrossDeviceCardStatus(cardId: cardId, status: status)
        }
        store.activeConversationFullHandoffProvider = { [weak workspace, weak store] targetDeviceId, pendingTask, sourceId, kind in
            guard let workspace, let store, let client = store.activeCloudClient else { return nil }
            let conv: DesktopConversation?
            if let sourceId {
                guard let id = UUID(uuidString: sourceId) else { return nil }
                if let loaded = workspace.conversations.first(where: { $0.id == id }) {
                    conv = loaded
                } else {
                    conv = try? await workspace.storage.load(id)
                }
            } else {
                conv = workspace.selectedConversation
            }
            guard let conv else { return nil }
            var messages: [CrossDeviceHandoffMessage] = []
            let selectedMessages: [DesktopMessage]
            if kind == .returnResult {
                guard let pointer = workspace.handoffSourcePointer(for: conv.id),
                      pointer.sourceDeviceId == targetDeviceId, !pointer.sourceConversationId.isEmpty else { return nil }
                selectedMessages = pointer.resultMessages(in: conv.messages)
                guard !selectedMessages.isEmpty else { return nil }
            } else {
                selectedMessages = Array(conv.messages.filter { $0.role == .user || $0.role == .assistant }.suffix(CrossDeviceHandoffBuilder.maxMessageCount))
            }
            for msg in selectedMessages {
                let text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let images = msg.images.compactMap { CrossDeviceHandoffFile(dataURL: $0.url, name: $0.displayTitle) }
                let files = msg.role == .user
                    ? CrossDeviceHandoffFile.preservedFiles(in: text, directory: "AmberMacAttachments") : []
                var attachments: [CrossDeviceHandoffAttachment] = []
                for file in (images + files).prefix(6) {
                    guard store.activeCloudClient === client,
                          let item = try? await client.createRelayItem(.init(
                            kind: file.mimeType.hasPrefix("image/") ? "image" : "file",
                            targetDeviceId: targetDeviceId, targetPlatform: nil, mimeType: file.mimeType,
                            filename: file.name, text: nil, dataBase64: file.data.base64EncodedString(), ttlSeconds: 900
                          )) else { return nil }
                    attachments.append(.init(relayId: item.id, mimeType: item.mimeType, name: file.name))
                }
                if !text.isEmpty || !attachments.isEmpty {
                    messages.append(.init(role: msg.role == .user ? "user" : "assistant", text: text, attachments: attachments))
                }
            }
            guard store.activeCloudClient === client, kind != .returnResult || !messages.isEmpty else { return nil }
            let summaryLines = messages.suffix(3).map {
                "\($0.role == "user" ? "用户" : "助手")：\($0.text.prefix(200))"
            }.joined(separator: "\n")
            let summary = summaryLines.isEmpty ? (pendingTask ?? conv.title) : summaryLines
            return CrossDeviceHandoffBuilder.buildRequest(
                targetDeviceId: targetDeviceId,
                sourceDeviceName: DesktopCloudSelfStore.deviceName,
                sourceConversationId: conv.id.uuidString.lowercased(),
                title: conv.title,
                summary: summary,
                messages: messages,
                pendingTask: pendingTask
            )
        }
        store.activeConversationContinuityProvider = { [weak workspace] sourceId, pendingTask in
            guard let workspace else { return nil }
            let conv: DesktopConversation?
            if let sourceId, let id = UUID(uuidString: sourceId) {
                conv = workspace.conversations.first(where: { $0.id == id })
            } else {
                conv = workspace.selectedConversation
            }
            guard let conv else { return nil }
            return workspace.buildContinuityPacket(for: conv, mode: "explicit_handoff", pendingTask: pendingTask)
        }
        store.activeConversationHandoffProvider = { [weak workspace] in
            guard let workspace, let conv = workspace.selectedConversation else { return nil }
            let recent: [HandoffRecentMessage] = conv.messages
                .filter { ($0.role == .user || $0.role == .assistant) && $0.crossDeviceCard == nil && !$0.isHiddenFromTimeline }
                .suffix(10)
                .compactMap { msg in
                    let role = msg.role == .user ? "user" : "assistant"
                    let text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return HandoffRecentMessage(role: role, text: HandoffStore.sanitizeText(text, maxChars: 800))
                }
            guard !recent.isEmpty else { return nil }
            let continuity = workspace.buildContinuityPacket(for: conv, mode: "explicit_handoff")
            return HandoffCreateRequest(
                conversationId: conv.id.uuidString.lowercased(),
                host: "mac",
                title: conv.title,
                summary: String((continuity.whatJustHappened.isEmpty ? (recent.last?.text ?? conv.title) : continuity.whatJustHappened).prefix(CrossDeviceHandoffBuilder.maxSummaryCharacters)),
                recentMessages: recent,
                continuity: continuity
            )
        }

        let router = DesktopCrossDeviceCardActionRouter.shared
        router.onRefreshScreen = { [weak workspace, weak store] card in
            guard let store, card.canRefreshScreen(activeCardID: store.activeRemoteScreenCardID),
                  let owner = workspace?.selectedID else { return }
            let targetId = card.sourceDeviceId.isEmpty ? nil : card.sourceDeviceId
            if case .success(let snap) = await store.requestRemoteScreenSnapshot(deviceId: targetId) {
                var refreshed = card
                refreshed.status = .done
                refreshed.createdAt = Int64(Date().timeIntervalSince1970 * 1_000)
                refreshed.payload.imageRef = snap.savedPath
                _ = await workspace?.persistCrossDeviceCard(refreshed, conversationIdHex: owner.uuidString)
            }
        }
        router.onLoadFile = { [weak store] card in
            await Self.resolveCrossDeviceFileURL(for: card, store: store)
        }
        router.onLoadMediaRef = { [weak store] ref, mimeType in
            await Self.resolveCrossDeviceMediaRef(ref: ref, fallbackMimeType: mimeType, store: store)
        }
        router.onOpenFile = { [weak store] card in
            Task { @MainActor in
                guard let url = await Self.resolveCrossDeviceFileURL(for: card, store: store) else { return }
                NSWorkspace.shared.open(url)
            }
        }
        router.onSendFileToAgent = { [weak workspace, weak store] card in
            guard let workspace else { return }
            let owner = workspace.selectedID
            guard let url = await Self.resolveCrossDeviceFileURL(for: card, store: store),
                  workspace.selectedID == owner else {
                store?.notice = .init(text: "暂时无法将文件加入对话，请重试", isError: true)
                return
            }
            let previousCount = workspace.pendingAttachments.count
            let importTask = workspace.importAttachments { [try await DesktopDocumentImport.read(url)] }
            await importTask?.value
            if workspace.selectedID == owner, workspace.draft.isEmpty, previousCount == 0,
               workspace.pendingAttachments.count == 1 {
                workspace.send()
            }
        }
        router.onResolveApproval = { [weak workspace, weak store] card, decision in
            let owner = workspace?.selectedID
            guard let store, let requestId = card.payload.requestId else { return }
            if let item = store.pendingCrossDeviceApprovals.first(where: { $0.id == requestId }) {
                let resolved = await store.resolveCrossDeviceApproval(item: item, decision: decision)
                if resolved {
                    workspace?.updateCrossDeviceCardStatus(cardId: card.cardId,
                        status: decision == "approve" ? .done : .failed, conversationID: owner)
                }
            }
        }
        router.onContinueHandoff = { [weak workspace, weak store] card in
            guard let workspace, let store, let client = store.activeCloudClient,
                  let handoffId = card.payload.handoffId else { return }
            let origin = workspace.selectedID
            guard let items = try? await client.fetchUnifiedHandoffs(),
                  store.activeCloudClient === client,
                  let item = items.first(where: { $0.id == handoffId }),
                  await workspace.startConversationFromHandoff(item) != nil else {
                store.notice = .init(text: "暂时无法载入接力内容，请重试", isError: true)
                return
            }
            _ = await store.dismissUnifiedIncomingHandoff(id: handoffId)
            workspace.updateCrossDeviceCardStatus(cardId: card.cardId, status: .done, conversationID: origin)
        }
        if NSApp.isActive { store.startForegroundCrossDeviceInboxPolling() }
    }

    private static func resolveCrossDeviceFileURL(for card: CrossDeviceCard, store: DesktopCloudSelfStore?) async -> URL? {
        if let path = card.payload.localPath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        guard let relayId = card.payload.relayId, !relayId.isEmpty,
              let client = store?.activeCloudClient,
              let full = try? await client.getRelayItem(id: relayId) else {
            return nil
        }
        let data: Data?
        if let b64 = full.dataBase64, !b64.isEmpty {
            data = Data(base64Encoded: b64)
        } else if let text = full.text {
            data = Data(text.utf8)
        } else {
            data = nil
        }
        guard let data else { return nil }
        let path = DesktopCloudSelfStore.persistCrossDeviceMedia(
            data: data,
            mimeType: full.mimeType,
            preferredName: full.filename ?? card.payload.name ?? "cross-device-file"
        )
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private static func resolveCrossDeviceMediaRef(
        ref: String,
        fallbackMimeType: String,
        store: DesktopCloudSelfStore?
    ) async -> URL? {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if FileManager.default.fileExists(atPath: trimmed) {
            return URL(fileURLWithPath: trimmed)
        }
        guard let client = store?.activeCloudClient,
              let full = try? await client.getRelayItem(id: trimmed) else {
            return nil
        }
        let data = full.dataBase64.flatMap { Data(base64Encoded: $0) }
        guard let data, !data.isEmpty else { return nil }
        let mime = full.mimeType.isEmpty ? fallbackMimeType : full.mimeType
        let path = DesktopCloudSelfStore.persistCrossDeviceMedia(
            data: data,
            mimeType: mime,
            preferredName: full.filename ?? "media-\(trimmed.prefix(8))"
        )
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private func handoffCurrentConversation(to targetDeviceId: String?, store: DesktopCloudSelfStore) {
        guard let source = workspace.selectedID else { return }
        Task {
            let avatarRun = UUID()
            avatarHandoffs[avatarRun] = source
            defer { avatarHandoffs[avatarRun] = nil }
            guard let base = await store.activeConversationFullHandoffProvider?(targetDeviceId, nil, source.uuidString.lowercased(), .continue) else {
                store.notice = .init(text: "暂时无法准备当前对话的接力内容", isError: true)
                return
            }
            let continuity = store.activeConversationContinuityProvider?(source.uuidString.lowercased(), nil)
            let req = DesktopPhase2HandoffCreateRequest(
                from: base,
                kind: .continue,
                targetConversationId: nil,
                continuity: continuity
            )
            _ = await store.createPhase2ConversationHandoff(req)
        }
    }

    private func returnHandoffResult(source: UUID, pointer: DesktopHandoffSourcePointer, store: DesktopCloudSelfStore) {
        Task {
            let avatarRun = UUID()
            avatarHandoffs[avatarRun] = source
            defer { avatarHandoffs[avatarRun] = nil }
            guard let base = await store.activeConversationFullHandoffProvider?(pointer.sourceDeviceId, nil, source.uuidString.lowercased(), .returnResult) else {
                store.notice = .init(text: "暂时无法整理结果，请重试", isError: true)
                return
            }
            let continuity = store.activeConversationContinuityProvider?(source.uuidString.lowercased(), nil)
            let req = DesktopPhase2HandoffCreateRequest(
                from: base,
                kind: .returnResult,
                targetConversationId: pointer.sourceConversationId.isEmpty ? nil : pointer.sourceConversationId,
                continuity: continuity
            )
            _ = await store.createPhase2ConversationHandoff(req)
        }
    }

    @ViewBuilder
    private func handoffReturnResultBar(source: UUID, pointer: DesktopHandoffSourcePointer, store: DesktopCloudSelfStore) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.accent)
            Text("来自 \(pointer.sourceDeviceName)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
            Spacer()
            Button("把结果带回 \(pointer.sourceDeviceName)") {
                returnHandoffResult(source: source, pointer: pointer, store: store)
            }
            .buttonStyle(.desktopTintedPill)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DesktopTheme.card.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
        )
        .frame(maxWidth: DesktopTheme.contentWidth)
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var dynamicAvatarBadge: some View {
        let store = DesktopAvatarStore.shared
        if !store.assets.isEmpty {
            let conversationID = workspace.selectedID
            let active = conversationID.map { workspace.activeTasks(in: $0) } ?? []
            let activities = active.compactMap { workspace.avatarToolActivities[$0.token] }
            let waitsForInput = conversationID != nil && workspace.agentTasks.records.contains {
                $0.conversationID == conversationID && $0.approval != nil
            }
            let blocked = workspace.errorMessage != nil
            let isHandoff = avatarHandoffs.values.contains(where: { $0 == conversationID })
            let slot: DesktopAvatarSlot = if waitsForInput || blocked {
                .idle
            } else if isHandoff || activities.contains(.handoff) {
                .handoff
            } else if activities.contains(.searching) {
                .searching
            } else if conversationID.map(workspace.isConversationGenerating) == true || workspace.voiceCall.isActive {
                .working
            } else {
                .idle
            }
            if let asset = store.asset(for: slot) ?? ((waitsForInput || blocked) ? store.asset(for: .working) : nil) {
                Button { agentSoulPresented = true } label: {
                    DesktopDynamicAvatarView(asset: asset, slot: slot, size: 44, freeze: waitsForInput || blocked)
                        .overlay {
                            Circle().strokeBorder(blocked ? DesktopTheme.danger : waitsForInput ? DesktopTheme.accent : DesktopTheme.hairline)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("形象人设")
                .accessibilityValue(blocked ? "遇到问题" : waitsForInput ? "等待确认" : slot.title)
                .help("形象人设")
                .padding(.vertical, 6)
            }
        }
    }

    private var windowTitle: String {
        switch workspace.activeSurface {
        case .chat:
            workspace.selectedConversationTitle
        case .personalTasks:
            "任务"
        case .notesWall:
            "动态"
        case .taskBoard:
            "定时看板"
        case .pluginView(let pluginID, let viewID):
            workspace.plugins.activeWorkspaceViews.first(where: { $0.pluginID == pluginID && $0.viewID == viewID })?.title ?? "插件视图"
        }
    }

    private var pluginWorkspaceRows: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(workspace.plugins.activeWorkspaceViews) { entry in
                let selected = workspace.activeSurface == .pluginView(pluginID: entry.pluginID, viewID: entry.viewID)
                let craftGlyph: DesktopCraftGlyph = entry.viewID.contains("bot") ? .botPlane : .calendar
                let craftTone: DesktopCraftTone = entry.viewID.contains("bot") ? .jade : .terracotta
                DesktopSelectableRow(selected: selected, action: {
                    workspace.openPluginView(pluginID: entry.pluginID, viewID: entry.viewID)
                }) {
                    HStack(spacing: 10) {
                        DesktopCraftIcon(glyph: craftGlyph, tone: craftTone, size: 22)
                        Text(entry.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if entry.badgeCount > 0 {
                            Text(entry.pluginID == "feishu_calendar" && entry.viewID != "bot_studio"
                                ? "今日 \(entry.badgeCount)"
                                : "\(entry.badgeCount)")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(DesktopTheme.accentInk)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 1.5)
                                .background(DesktopTheme.honeySoft, in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// Compact single-line Specialist Bot rows (0 bots = completely hidden).
    /// Strictly displays circular Emoji avatar + Bot name (with current indicator) + unread/running badge;
    /// never renders instructions/rolePrompt or last message preview underneath the name.
    private var specialistBotsSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("专职 Bot")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Spacer(minLength: 0)
                Button {
                    botEditorMode = .create
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("新建专职 Bot")
                .accessibilityLabel("新建专职 Bot")
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 2)

            ForEach(workspace.specialistBots.bots) { bot in
                specialistBotRow(bot)
            }
        }
        .padding(.bottom, 4)
    }

    private func specialistBotRow(_ bot: DesktopSpecialistBot) -> some View {
        let isCurrent = workspace.activeSurface == .chat && workspace.selectedID == bot.conversationID
        let isRunning = workspace.isConversationGenerating(bot.conversationID)
        return DesktopSelectableRow(selected: isCurrent, action: {
            workspace.selectSpecialistBot(bot.id)
        }, verticalPadding: 3) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isCurrent ? DesktopTheme.honeySoft : DesktopTheme.paperDeep)
                        .frame(width: 22, height: 22)
                    Circle()
                        .strokeBorder(isCurrent ? DesktopTheme.honeyEdge : DesktopTheme.hairline, lineWidth: 0.75)
                        .frame(width: 22, height: 22)
                    Text(bot.avatarEmoji)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .frame(width: 22)
                }
                Text(bot.name)
                    .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if isCurrent {
                    Text("当前")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(DesktopTheme.honeySoft, in: Capsule())
                        .fixedSize()
                }
                Spacer(minLength: 0)
                if isRunning {
                    DesktopPulse()
                        .help("正在运行")
                } else if bot.unreadCount > 0 {
                    Text(bot.unreadCount > 99 ? "99+" : "\(bot.unreadCount)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(DesktopTheme.accent, in: Capsule())
                        .fixedSize()
                }
            }
            .frame(height: 24)
        }
        .contextMenu {
            Button("编辑专职 Bot…", systemImage: "pencil") {
                botEditorMode = .edit(bot)
            }
            Divider()
            Button("删除专职 Bot…", systemImage: "trash", role: .destructive) {
                deleteBotTarget = bot
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isCurrent ? "\(bot.name)，当前专职 Bot" : bot.name)
        .accessibilityValue(isRunning ? "正在运行" : bot.unreadCount > 0 ? "\(bot.unreadCount) 条未读" : "")
    }

    /// 「任务」: opens the Action Inbox & Recap view; badge syncs live uncompleted count.
    private var personalTasksRow: some View {
        let badgeCount = workspace.taskInboxProjection().badgeCount
        return DesktopSelectableRow(selected: workspace.activeSurface == .personalTasks || workspace.showsTaskBoard, action: {
            workspace.openPersonalTasksSurface()
        }) {
            HStack(spacing: 10) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .frame(width: 22, height: 22)
                    .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 6))
                Text("任务").font(.system(size: 13, weight: .medium)).foregroundStyle(DesktopTheme.ink)
                Spacer(minLength: 0)
                if badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(DesktopTheme.accent, in: Capsule())
                        .accessibilityLabel("\(badgeCount) 项未完成任务")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 3)
    }

    /// 「动态」: opens the warm-paper Markdown sticky-note wall; badge shows unread note count.
    private var notesWallRow: some View {
        let unreadCount = workspace.notesWallProjection().unreadCount
        return DesktopSelectableRow(selected: workspace.activeSurface == .notesWall, action: {
            workspace.openNotesWallSurface()
        }) {
            HStack(spacing: 10) {
                DesktopCraftIcon(glyph: .editorialPen, tone: .terracotta, size: 22)
                Text("动态").font(.system(size: 13, weight: .medium)).foregroundStyle(DesktopTheme.ink)
                Spacer(minLength: 0)
                if unreadCount > 0 {
                    Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(DesktopTheme.accent, in: Capsule())
                        .accessibilityLabel("\(unreadCount) 条未读动态")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func selectResult(_ result: DesktopConversationSearchResult) {
        workspace.showsTaskBoard = false
        if let messageID = result.messageID {
            transcriptFocus = DesktopTranscriptFocus(conversationID: result.conversationID, messageID: messageID)
        } else {
            transcriptFocus = nil
        }
        workspace.select(result.conversationID)
    }

    private func generateTitle(for id: UUID) {
        workspace.select(id)
        Task {
            guard workspace.selectedID == id else { return }
            await workspace.waitUntilSelectedConversationLoaded()
            guard workspace.selectedID == id else { return }
            workspace.generateTitle(id)
        }
    }

    private var sidebarGroups: [(title: String, items: [DesktopConversationSearchResult])] {
        if !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [("搜索结果", displayedConversations)]
        }
        let calendar = Calendar.current
        let pinned = displayedConversations.filter(\.isPinned)
        let rest = displayedConversations.filter { !$0.isPinned }
        let today = rest.filter { calendar.isDateInToday($0.updatedAt) }
        // Interval comparisons: `Date.>` / `Date.<=` trap on this Xcode 27 SDK/runtime pairing.
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: .now) ?? .distantPast
        let week = rest.filter { !calendar.isDateInToday($0.updatedAt) && $0.updatedAt.timeIntervalSince(weekAgo) > 0 }
        let older = rest.filter { $0.updatedAt.timeIntervalSince(weekAgo) <= 0 }
        return [("置顶", pinned), ("今天", today), ("本周", week), ("更早", older)].filter { !$0.1.isEmpty }
    }

    private func conversationRow(_ conversation: DesktopConversationSearchResult) -> some View {
        let selected = workspace.activeSurface == .chat && workspace.selectedID == conversation.id
        let generating = workspace.isConversationGenerating(conversation.id)
        let searching = !workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title)
                    .font(.system(size: 14, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                    .lineLimit(1)
                if searching {
                    highlightedSnippet(conversation)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if generating {
                DesktopPulse()
                    .help("这个会话正在生成")
            } else if workspace.agentTasks.records.contains(where: { $0.conversationID == conversation.id && $0.approval != nil }) {
                Text("待批准").font(.system(size: 12, weight: .medium)).foregroundStyle(DesktopTheme.accent)
            } else if workspace.titles.activeOwners.contains(conversation.id) {
                ProgressView().controlSize(.mini).help("正在生成会话标题")
            } else {
                Text(Self.sidebarTime(conversation.updatedAt))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 34)
        .padding(.vertical, searching ? 6 : 0)
        .background {
            if selected {
                DesktopTheme.glow(RoundedRectangle(cornerRadius: 8))
            } else if hoveredRow == conversation.id {
                RoundedRectangle(cornerRadius: 8).fill(DesktopTheme.hover)
            }
        }
        .onHover { hoveredRow = $0 ? conversation.id : (hoveredRow == conversation.id ? nil : hoveredRow) }
        .animation(.easeOut(duration: 0.15), value: selected)
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .help("\(conversation.title)\n\(conversation.messageCount) 条消息 · \(conversation.updatedAt.formatted(date: .abbreviated, time: .shortened))")
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(conversation.messageCount) 条消息")
    }

    private static func sidebarTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }

    private func highlightedSnippet(_ result: DesktopConversationSearchResult) -> Text {
        guard let range = result.matchRange else { return Text(result.snippet) }
        return Text(String(result.snippet[..<range.lowerBound]))
            + Text(String(result.snippet[range])).bold()
            + Text(String(result.snippet[range.upperBound...]))
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                withAnimation(panelAnimation) {
                    columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                }
            } label: {
                Image(systemName: "sidebar.left")
            }
            .help(columnVisibility == .detailOnly ? "显示左侧面板" : "隐藏左侧面板")
            .accessibilityLabel("左侧面板")
        }
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                trailingToolbarCluster
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                trailingToolbarCluster
            }
        }
    }

    private var trailingToolbarCluster: some View {
        let effectiveCapsuleProgress = morphPreviewProgress ?? toolbarCapsuleProgress
        return HStack(spacing: 8) {
            modelPickerPill
            DesktopToolbarLiquidCapsule(
                workspace: workspace,
                extensionProgress: effectiveCapsuleProgress,
                reduceMotion: reduceMotion,
                inspectorVisible: inspectorVisible,
                insightsPresented: $insightsPresented,
                shelfPresented: $shelfPresented,
                filesPresented: $filesPresented,
                tasksPresented: $tasksPresented,
                pluginInspectorPresented: $pluginInspectorPresented,
                commandPalettePresented: $commandPalettePresented,
                onLocateArtifact: { messageID in
                    guard let conversationID = workspace.selectedID else { return }
                    transcriptFocus = DesktopTranscriptFocus(conversationID: conversationID, messageID: messageID)
                    shelfPresented = false
                },
                onFocusComposer: { composerFocusRequest += 1 },
                onToggleInspector: {
                    withAnimation(panelAnimation) {
                        inspectorVisible.toggle()
                    }
                }
            )
        }
        .frame(width: 452, height: 36, alignment: .trailing)
    }

    private var modelPickerPill: some View {
        Menu {
            Picker("服务商与模型", selection: Binding(
                get: { workspace.settings.selectedModelID },
                set: { if let id = $0 { workspace.settings.selectModel(id) } })) {
                if workspace.settings.selectedModelID == nil { Text("选择模型").tag(Optional<UUID>.none) }
                ForEach(workspace.settings.modelSelections) { model in
                    Text("\(model.providerName) · \(model.modelName)").tag(Optional(model.id))
                        .help(model.modelID)
                }
            }
            Divider()
            SettingsLink { Label("管理服务商…", systemImage: "slider.horizontal.3") }
        } label: {
            Text(workspace.settings.selectedProvider?.selectedModel?.displayName ?? "选择模型")
                .font(.system(size: 13))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(DesktopTheme.card.opacity(0.95))
                .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1)
        )
        .help(workspace.settings.selectedModelID == nil ? "在设置中添加服务商与模型"
            : workspace.settings.selectedProvider.map { "\($0.name) · \($0.modelID)" } ?? "在设置中添加服务商与模型")
        .accessibilityLabel("选择服务商与模型")
    }

    @ViewBuilder private var exportActions: some View {
        Button("完整会话 JSON…") { DesktopFileActions.exportConversation(workspace) }
        Divider()
        Button("Markdown…") { DesktopFileActions.exportReadableConversation(workspace, format: .markdown) }
        Button("PDF…") { DesktopFileActions.exportReadableConversation(workspace, format: .pdf) }
    }

    @ViewBuilder
    private var welcome: some View {
        if let bot = workspace.activeSpecialistBot {
            VStack(spacing: 0) {
                Spacer()
                ZStack {
                    Circle()
                        .fill(DesktopTheme.paperDeep)
                        .frame(width: 58, height: 58)
                    Circle()
                        .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 1)
                        .frame(width: 58, height: 58)
                    Text(bot.avatarEmoji)
                        .font(.system(size: 28))
                }
                .padding(.bottom, 16)
                Text(bot.name)
                    .font(DesktopTheme.serif(size: 28, weight: .medium))
                    .foregroundStyle(DesktopTheme.ink)
                    .padding(.bottom, 6)
                if !bot.tagline.isEmpty {
                    Text(bot.tagline)
                        .font(.system(size: 14))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 20)
                } else {
                    Text("专职 Bot 独立会话 · 共享全局核心记忆与本机工具")
                        .font(.system(size: 13.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 20)
                }
                HStack(spacing: 10) {
                    Button {
                        botEditorMode = .edit(bot)
                    } label: {
                        Label("编辑职责", systemImage: "pencil")
                    }
                    .buttonStyle(.desktopActionPill)
                    Button {
                        workspace.selectMainConversation()
                    } label: {
                        Label("返回主对话", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.desktopActionPill)
                }
                Spacer()
                Spacer()
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
        VStack(spacing: 0) {
            Spacer()
            DesktopAmberMark(size: 52, taps: $markTaps, breathes: true)
                .padding(.bottom, 22)
            Text(Self.greeting)
                .font(DesktopTheme.serif(size: 32, weight: .medium))
                .foregroundStyle(DesktopTheme.ink)
                .padding(.bottom, 8)
            Text("从一个问题开始，Amber 会在需要时读文件、查资料，并在动手前问你。")
                .font(.system(size: 14))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 32)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 12) {
                welcomeSuggestion("梳理一个想法", subtitle: "从核心目标、边界条件与执行步骤拆解", prompt: "帮我梳理一个想法，先从目标与关键问题开始。", glyph: .ideaBulb, tone: .amber)
                welcomeSuggestion("分析一份资料", subtitle: "提炼核心结论、关键依据与待确认点", prompt: "帮我分析一份资料，提炼重点、依据与待确认的问题。", glyph: .docLens, tone: .terracotta)
                welcomeSuggestion("整理一段文字", subtitle: "润色结构与语气，消除冗余表达", prompt: "帮我整理一段文字，让逻辑更清晰、表达更准确。", glyph: .editorialPen, tone: .jade)
                welcomeSuggestion("查一查最新进展", subtitle: "联网检索权威来源并汇总对比结论", prompt: "帮我联网查一查这个话题的最新进展，并给出来源。", glyph: .meridianGlobe, tone: .ocean)
            }
            .frame(maxWidth: DesktopTheme.contentWidth)
            if workspace.settings.selectedProvider?.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                SettingsLink { Label("配置服务商", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.desktopProminent)
                    .padding(.top, 24)
            }
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Easter egg: the greeting follows the hour (and keeps a night owl company).
    private static var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case 0..<5: "夜深了，还在想什么？"
        case 5..<11: "早上好，今天想推进什么？"
        case 11..<14: "中午好，先把哪件事理清？"
        case 14..<18: "下午好，今天想推进什么？"
        default: "晚上好，慢慢来。"
        }
    }

    private func welcomeSuggestion(_ title: String, subtitle: String, prompt: String, glyph: DesktopCraftGlyph, tone: DesktopCraftTone) -> some View {
        WelcomeSuggestionButton(
            title: title,
            subtitle: subtitle,
            glyph: glyph,
            tone: tone,
            disabled: workspace.isLoading || workspace.isManagingBackup
        ) {
            workspace.draft = prompt
            composerFocusRequest += 1
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(DesktopTheme.accent)
            Text(error).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if !workspace.isSelectedConversationGenerating, !workspace.isSelectedConversationMutatingBranch,
               let last = workspace.selectedConversation?.messages.last,
               last.role == .assistant, last.state == .failed || last.state == .cancelled {
                Button("重试") { workspace.retry() }.buttonStyle(.borderless)
            }
            Button { workspace.errorMessage = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("关闭错误提示")
        }
        .padding(12)
        .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.5))
        .frame(maxWidth: DesktopTheme.contentWidth)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
    }
}

/// Plan A Phase 1: Compact collapsible source bar shown at the top of a conversation resumed
/// from another device's explicit handoff or passive active-session checkpoint.
private struct DesktopContinuitySourceBar: View {
    let record: DesktopContinuityContextRecord
    let returnPointer: DesktopHandoffSourcePointer?
    let onReturnResult: () -> Void

    @State private var isExpanded = false

    private var summaryLine: String {
        let what = record.continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !what.isEmpty { return what }
        let sum = record.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return sum.isEmpty ? (record.title ?? "已载入跨端上下文") : sum
    }

    private var badgeSummary: String {
        var parts: [String] = []
        if let count = record.continuity?.workingMemories.count, count > 0 { parts.append("记忆 \(count)") }
        if let count = record.continuity?.artifactRefs.count, count > 0 { parts.append("产物 \(count)") }
        if let count = record.continuity?.toolSummaries.count, count > 0 { parts.append("工具 \(count)") }
        if let count = record.continuity?.openLoops.count, count > 0 { parts.append("待办 \(count)") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accent)
                        Text("接续自 \(record.sourceDeviceName)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                        if !badgeSummary.isEmpty {
                            Text(badgeSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .lineLimit(1)
                        } else {
                            Text(summaryLine)
                                .font(.system(size: 11.5))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .lineLimit(1)
                        }
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if let returnPointer {
                    Button("把结果带回 \(returnPointer.sourceDeviceName)", action: onReturnResult)
                        .buttonStyle(.desktopTintedPill)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    Text(summaryLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let tools = record.continuity?.toolSummaries, !tools.isEmpty {
                        Text("近期工具：\(tools.prefix(3).map { "\($0.toolName)[\($0.status)]" }.joined(separator: "、"))")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(2)
                    }
                    if let artifacts = record.continuity?.artifactRefs, !artifacts.isEmpty {
                        Text("附带产物：\(artifacts.prefix(3).map(\.title).joined(separator: "、"))")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(2)
                    }
                    if let memories = record.continuity?.workingMemories, !memories.isEmpty {
                        Text("关联记忆：\(memories.prefix(3).joined(separator: "；"))")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(2)
                    }
                    if let loops = record.continuity?.openLoops, !loops.isEmpty {
                        Text("未闭环事项：\(loops.prefix(3).joined(separator: "；"))")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(2)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DesktopTheme.card.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
        )
        .frame(maxWidth: DesktopTheme.contentWidth)
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }
}
