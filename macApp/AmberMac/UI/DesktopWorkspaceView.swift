import AppKit
@preconcurrency import GatewayCore
import SwiftUI
import UniformTypeIdentifiers

struct DesktopWorkspaceView: View {
    @Bindable var workspace: DesktopWorkspace
    let searchRequest: Int
    var historyToggleRequest = 0
    var findRequest = 0
    var commandPaletteRequest = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @State private var renameID: UUID?
    @State private var renameTitle = ""
    @State private var searchPresented = false
    @State private var pendingSearchRecord: UUID?
    @State private var highlightedResult: UUID?
    @State private var deferRecord = false

    private var visibleRecord: Binding<DesktopConversationSummary?> {
        Binding(get: { deferRecord ? nil : workspace.recordPreview },
                set: { if !deferRecord { workspace.recordPreview = $0 } })
    }
    @State private var rolesPresented = false
    @State private var titleHovered = false
    @State private var localFindRequest = 0
    @State private var transcriptFocus: DesktopTranscriptFocus?
    @State private var filesPresented = false
    @State private var tasksPresented = false
    @State private var activityRequest = 0
    @State private var commandPalettePresented = false
    @State private var pendingPanel: DesktopCommandPaletteView.Panel?
    @AppStorage("desktop.rail.pinnedViews") private var pinnedViewData = Data()
    @State private var agentSoulPresented = false
    @State private var avatarHandoffs: [UUID: UUID] = [:]
    @State private var botEditorMode: DesktopSpecialistBotEditorMode?
    @State private var botDeletionError: String?
    @State private var deleteBotTarget: DesktopSpecialistBot?
    @State private var knowledgePresented = false
    @State private var backupPresented = false
    @State private var collaborationsPresented = false
    @State private var collaborationToOpen: UUID?
    @State private var recipesPresented = false
    @State private var searchSettingsPresented = false
    @State private var imageGenerationOwner: ImageGenerationOwner?
    @State private var composerFocusRequest = 0
    @AppStorage("desktop.inspector.visible") private var inspectorVisible = true
    @State private var inspectorCanDock = false
    @State private var inspectorPresented = false
    static let railWidth: CGFloat = 62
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

    var body: some View {
        GeometryReader { windowGeometry in
            let canDock = windowGeometry.size.width - Self.railWidth >= Self.inspectorDockWidth
            let docked = inspectorVisible && canDock && workspace.activeSurface == .chat
            HStack(alignment: .top, spacing: 0) {
                navigationRail
                if workspace.activeSurface == .personalTasks {
                    DesktopPersonalTasksView(
                        workspace: workspace,
                        onOpenConversation: { conversation in
                            workspace.openConversationRecord(conversation)
                        },
                        onJump: { target in
                            transcriptFocus = target
                            workspace.openConversationRecord(target.conversationID)
                            workspace.cloudDialoguePresented = false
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
                        workspace.openConversationRecord(conversation)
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
                                DesktopSelectedTranscript(workspace: workspace, focusRequest: transcriptFocus, findRequest: findRequest &+ localFindRequest)
                                    .id(workspace.selectedID)
                                if workspace.voiceCall.isActive {
                                    DesktopVoiceCallBottomGlow(
                                        phase: workspace.voiceCall.phase,
                                        isMuted: workspace.voiceCall.isMuted
                                    )
                                }
                            }
                            .transition(.identity)
                        } else {
                            welcome
                                .transition(.opacity)
                        }
                        if let error = workspace.errorMessage {
                            errorBanner(error)
                        }
                        if let run = workspace.collaborations.runs.last(where: {
                            !$0.status.isTerminal && $0.parentConversationID == workspace.selectedID &&
                                (!$0.isCouncil || $0.id == workspace.composerRunID)
                        }) {
                            DesktopCollaborationProgress(run: run, onOpen: {
                                collaborationToOpen = run.id
                                collaborationsPresented = true
                            }, onStop: { workspace.collaborations.cancel(run.id) })
                                .frame(maxWidth: DesktopTheme.contentWidth)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 8)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        DesktopComposer(
                            workspace: workspace,
                            focusRequest: composerFocusRequest,
                            onOpenCollaborations: { collaborationsPresented = true },
                            onOpenPersona: { agentSoulPresented = true },
                            onOpenCommandPalette: { commandPalettePresented = true }
                        )
                            .disabled(workspace.isLoading || workspace.isLoadingSelectedConversation || workspace.selectedConversationUnavailable || workspace.isManagingBackup)
                    }
                    .frame(maxWidth: .infinity, maxHeight: windowGeometry.size.height)
                }
                if docked {
                    inspector
                        .frame(width: 324, height: windowGeometry.size.height)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(panelAnimation, value: docked)
            .onChange(of: canDock, initial: true) { _, value in
                inspectorCanDock = value
                if value { inspectorPresented = false }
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
        .toolbar(removing: .title)
        .toolbar { toolbar }
        .toolbarBackground(DesktopTheme.paper, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .sheet(isPresented: Binding(
            get: { workspace.cloudDialoguePresented },
            set: { workspace.setCloudDialoguePresented($0) }
        )) {
            if let store = workspace.cloudSelf, let session = store.dialogueSession {
                DesktopCloudDialogueView(
                    workspace: workspace, store: store, session: session, agentDisplayName: workspace.agentSoul.displayName,
                    specialistBots: workspace.specialistBots.list(), onSelectBot: workspace.selectSpecialistBot
                )
                .id(ObjectIdentifier(session))
            }
        }
        .sheet(item: $botEditorMode) { mode in
            DesktopSpecialistBotEditorSheet(workspace: workspace, mode: mode)
        }
        .sheet(isPresented: $filesPresented) { DesktopWorkspaceFilesView(workspace: workspace) }
        .sheet(isPresented: $tasksPresented, onDismiss: { deferRecord = false }) {
            DesktopAgentTasksView(workspace: workspace).onAppear { deferRecord = true }
        }
        .sheet(isPresented: $backupPresented, onDismiss: { deferRecord = false }) {
            DesktopBackupView(workspace: workspace).onAppear { deferRecord = true }
        }
        .sheet(isPresented: $collaborationsPresented, onDismiss: {
            collaborationToOpen = nil
            deferRecord = false
        }) {
            DesktopCollaborationsView(workspace: workspace, initialRunID: collaborationToOpen) { conversationID, messageID in
                transcriptFocus = DesktopTranscriptFocus(conversationID: conversationID, messageID: messageID)
                workspace.openConversationRecord(conversationID)
                collaborationsPresented = false
            }.onAppear { deferRecord = true }
        }
        .sheet(isPresented: $recipesPresented) { DesktopRecipesView(workspace: workspace) }
        .sheet(isPresented: $searchSettingsPresented) { DesktopSearchSettingsView(settings: workspace.searchSettings) }
        .sheet(item: $imageGenerationOwner) { owner in
            DesktopImageGenerationView(workspace: workspace, ownerID: owner.id)
        }
        .sheet(isPresented: $agentSoulPresented) {
            DesktopAgentSoulSheet(soulStore: workspace.agentSoul, cloudSelf: workspace.cloudSelf,
                                  legacySystemPrompt: workspace.settings.systemPrompt)
        }
        .sheet(isPresented: $knowledgePresented, onDismiss: { deferRecord = false }) {
            DesktopKnowledgeView(
                store: workspace.knowledge,
                soulStore: workspace.agentSoul,
                cloudSelf: workspace.cloudSelf,
                legacySystemPrompt: workspace.settings.systemPrompt,
                conversationIDs: Set(workspace.summaries.map(\.id))
            ) { conversationID, messageID in
                transcriptFocus = messageID.map { DesktopTranscriptFocus(conversationID: conversationID, messageID: $0) }
                workspace.openConversationRecord(conversationID)
                knowledgePresented = false
            }.onAppear { deferRecord = true }
        }
        .sheet(isPresented: $commandPalettePresented, onDismiss: openPendingPanel) {
            DesktopCommandPaletteView(
                workspace: workspace,
                onDismiss: { commandPalettePresented = false },
                onFocusComposer: { composerFocusRequest += 1 },
                onOpenPanel: { pendingPanel = $0 },
                pinnedViews: Binding(get: { pinnedViewIDs }, set: { pinnedViewIDs = $0 })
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
            rolesPresented = false
            searchPresented = true
        }
        .sheet(isPresented: $searchPresented, onDismiss: {
            deferRecord = false
            highlightedResult = nil
            workspace.searchText = ""
            if let id = pendingSearchRecord {
                pendingSearchRecord = nil
                workspace.openConversationRecord(id)
            }
        }) {
            historySearch
                .onAppear { deferRecord = true }
                .onChange(of: workspace.recordPreview?.id) { _, id in
                    if id != nil { searchPresented = false }
                }
        }
        .sheet(item: visibleRecord) { record in
            DesktopRecordDetail(workspace: workspace, record: record)
        }
        .onChange(of: historyToggleRequest) { rolesPresented.toggle() }
        .alert("重命名会话", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
            TextField("会话名称", text: $renameTitle)
            Button("取消", role: .cancel) { renameID = nil }
            Button("保存") {
                if let id = renameID { workspace.rename(id, title: renameTitle) }
                renameID = nil
            }
            .disabled(renameTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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

    private var pinnedViewIDs: Set<String> {
        get { (try? JSONDecoder().decode(Set<String>.self, from: pinnedViewData)) ?? [] }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { pinnedViewData = data }
        }
    }

    private var navigationRail: some View {
        let bots = workspace.specialistBots.list()
        let pins = pinnedViewIDs
        let pinnedViews = workspace.plugins.activeWorkspaceViews.filter { pins.contains($0.id) }
        return VStack(spacing: 6) {
            railAvatar(nil)
            if !bots.isEmpty {
                railDivider
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(bots) { bot in
                            railAvatar(bot).contextMenu { botActions(bot) }
                        }
                    }
                    .padding(.vertical, 3)
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: CGFloat(bots.count) * 50)
            }

            railDivider
            railButton("动态", symbol: "note.text", selected: workspace.activeSurface == .notesWall,
                       badge: workspace.notesWallUnreadCount) {
                workspace.openNotesWallSurface()
            }
            railButton("任务", symbol: "checklist",
                       selected: workspace.activeSurface == .personalTasks || workspace.activeSurface == .taskBoard,
                       badge: workspace.tasksBadgeCount) {
                workspace.openPersonalTasksSurface()
            }
            if !pinnedViews.isEmpty {
                railDivider
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(pinnedViews) { entry in
                            let surface = DesktopWorkspaceSurface.pluginView(pluginID: entry.pluginID, viewID: entry.viewID)
                            railButton(entry.title, symbol: entry.symbol, selected: workspace.activeSurface == surface,
                                       badge: entry.badgeCount) {
                                workspace.openPluginView(pluginID: entry.pluginID, viewID: entry.viewID)
                            }
                            .contextMenu {
                                Button("取消固定", systemImage: "pin.slash") { pinnedViewIDs.remove(entry.id) }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: CGFloat(pinnedViews.count) * 42)
            }

            Spacer(minLength: 8)
            railButton("命令面板 ⌘K", symbol: "command", selected: commandPalettePresented) {
                commandPalettePresented = true
            }
            railButton("角色 ⌘\\", symbol: "person.2", selected: rolesPresented) {
                rolesPresented.toggle()
            }
            .popover(isPresented: $rolesPresented, arrowEdge: .trailing) { sidebar }
            railButton("新建专职 Bot", symbol: "plus", selected: false) { botEditorMode = .create }
            SettingsLink {
                DesktopRailIcon(symbol: "gearshape")
            }
            .buttonStyle(DesktopQuietButtonStyle())
            .help("设置 ⌘,")
            .accessibilityLabel("设置")
        }
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(width: Self.railWidth)
        .frame(maxHeight: .infinity)
        .background(DesktopTheme.paperSide.opacity(0.48))
        .overlay(alignment: .trailing) {
            Rectangle().fill(DesktopTheme.hairline).frame(width: 1).allowsHitTesting(false)
        }
    }

    private var railDivider: some View {
        Divider().padding(.horizontal, 14).padding(.vertical, 4)
    }

    private func railAvatar(_ bot: DesktopSpecialistBot?) -> some View {
        let selected = workspace.activeSurface == .chat && (bot.map { workspace.selectedID == $0.conversationID }
            ?? (workspace.selectedID == workspace.resolvedMainConversationID))
        let title = bot?.name ?? "主对话"
        let unread = bot?.unreadCount ?? 0
        let running = bot.map { workspace.isConversationGenerating($0.conversationID) } ?? false
        let status = unread > 0 ? "\(unread) 条未读" : (running ? "正在运行" : "")
        return Button {
            if let bot { workspace.selectSpecialistBot(bot.id) }
            else { workspace.selectMainConversation() }
        } label: {
            ZStack {
                if let bot {
                    DesktopBotAvatar(bot: bot, size: 32)
                } else if let asset = DesktopAvatarStore.shared.asset(for: .idle) {
                    DesktopDynamicAvatarView(asset: asset, slot: .idle, size: 34, freeze: true)
                } else {
                    DesktopAmberEmblem(size: 32)
                }
            }
            .frame(width: 44, height: 44)
            .background(selected ? DesktopTheme.honeySoft : .clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .leading) {
                if selected { Capsule().fill(DesktopTheme.accent).frame(width: 2, height: 16) }
            }
            .overlay(alignment: .topTrailing) {
                if unread > 0 {
                    Text(unread > 99 ? "99+" : String(unread))
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 3).frame(minWidth: 14, minHeight: 14)
                        .background(DesktopTheme.accentInk, in: Capsule())
                } else if running {
                    DesktopPulse()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(DesktopQuietButtonStyle())
        .help(status.isEmpty ? title : "\(title) · \(status)")
        .accessibilityLabel(title)
        .accessibilityValue(status)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func railButton(_ title: String, symbol: String, selected: Bool, badge: Int = 0,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            DesktopRailIcon(symbol: symbol, selected: selected, badge: badge)
        }
        .buttonStyle(DesktopQuietButtonStyle())
        .help(badge > 0 ? "\(title) · \(badge)" : title)
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? "\(badge)" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // Wait until the palette sheet has closed before presenting another sheet on this window.
    private func openPendingPanel() {
        guard let panel = pendingPanel else { return }
        pendingPanel = nil
        switch panel {
        case .agentSoul: agentSoulPresented = true
        case .newBot: botEditorMode = .create
        case .files: filesPresented = true
        case .taskHistory: tasksPresented = true
        case .knowledge: knowledgePresented = true
        case .collaboration: collaborationsPresented = true
        case .recipes: recipesPresented = true
        case .imageGeneration:
            if let owner = workspace.imageGeneration.isRunning ? workspace.imageGeneration.ownerID : workspace.selectedID {
                imageGenerationOwner = ImageGenerationOwner(id: owner)
            }
        case .searchSettings: searchSettingsPresented = true
        case .backup: backupPresented = true
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            DesktopSelectableRow(selected: workspace.activeSurface == .chat && !workspace.isViewingSpecialistBot, action: {
                workspace.selectMainConversation()
                rolesPresented = false
            }, verticalPadding: 6) {
                HStack(spacing: 8) {
                    if let asset = DesktopAvatarStore.shared.asset(for: .idle) {
                        DesktopDynamicAvatarView(asset: asset, slot: .idle, size: 24, freeze: true)
                    } else { DesktopAmberEmblem(size: 24) }
                    Text(workspace.agentSoul.isDefault ? "Amber" : workspace.agentSoul.displayName).font(.headline)
                    Spacer()
                    Text("主助手").foregroundStyle(.secondary)
                }
            }
            .contextMenu {
                Button("形象人设…") { agentSoulPresented = true }
                if workspace.cloudSelf?.dialogueSession != nil {
                    Button("云端对话") {
                        rolesPresented = false
                        workspace.setCloudDialoguePresented(true)
                    }
                }
            }
            .padding(12)
            Divider()
            ScrollView { specialistBotsSection.padding(12) }
            Divider()
            HStack {
                Button("查找历史记录", systemImage: "magnifyingglass") {
                    rolesPresented = false
                    searchPresented = true
                }
                Spacer()
                DesktopKeycap(text: "⌘F")
            }.buttonStyle(.plain).padding(14)
        }
        .frame(width: 280, height: 400)
        .background(DesktopTheme.card)
    }

    private var historySearch: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("历史记录").font(.headline)
                Spacer()
                Button("完成") { searchPresented = false }.keyboardShortcut(.cancelAction)
            }.padding()
            // Search Field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                TextField("搜索会话", text: $workspace.searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { openHighlightedResult() }
                    .onKeyPress(.upArrow) { moveSelection(-1) }
                    .onKeyPress(.downArrow) { moveSelection(1) }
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
                    DesktopKeycap(text: "⌘F")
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

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(sidebarGroups, id: \.title) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 2)
                                ForEach(group.items) { conversation in
                                    conversationRow(conversation)
                                        .id(conversation.id)
                                        .onTapGesture { selectResult(conversation) }
                                        .accessibilityAction { selectResult(conversation) }
                                        .accessibilityAddTraits(.isButton)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                }
                .onChange(of: highlightedResult) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .onChange(of: workspace.searchText) { highlightedResult = nil }
            .scrollIndicators(.never)
            .focusable()
            .onKeyPress(.return) { openHighlightedResult(); return .handled }
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveSelection(-1) }
            .onKeyPress(.downArrow) { moveSelection(1) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if displayedConversations.isEmpty {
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
                Spacer()
                Menu {
                    handoffActions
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
        .frame(width: 500, height: 520)
        .background(DesktopTheme.card)
        .defaultFocus($searchFocused, true)
    }

    private func moveSelection(_ step: Int) -> KeyPress.Result {
        let ordered = sidebarGroups.flatMap(\.items)
        guard !ordered.isEmpty else { return .ignored }
        let current = ordered.firstIndex { $0.id == highlightedResult }
        let next = current.map { $0 + step } ?? (step > 0 ? 0 : ordered.count - 1)
        if ordered.indices.contains(next) { highlightedResult = ordered[next].id }
        return .handled
    }

    private func openHighlightedResult() {
        let ordered = sidebarGroups.flatMap(\.items)
        if let result = ordered.first(where: { $0.id == highlightedResult }) ?? ordered.first { selectResult(result) }
    }

    @ViewBuilder
    private var crossDeviceWave2TopBanners: some View {
        if let store = workspace.cloudSelf {
            VStack(spacing: 0) {
                DesktopCrossDeviceApprovalsBanner(store: store)
                DesktopIncomingHandoffBanner(store: store, onAccept: { handoff in
                    Task {
                        guard !workspace.isLoading else { return }
                        let unified = store.unifiedIncomingHandoffs.first(where: { $0.id == handoff.id })
                            ?? DesktopUnifiedHandoffItem(legacy: handoff)
                        let accepted: UUID? = unified.isUnifiedRoundtrip
                            ? await workspace.ingestCrossDeviceRoundtripMessage(unified, switchToChatSurface: true)
                            : await workspace.continueFromHandoffInCurrentConversation(unified, autoGreet: true, switchToChatSurface: true)
                        guard accepted != nil else {
                            store.notice = .init(text: "暂时无法载入消息内容，请重试", isError: true)
                            return
                        }
                    }
                }, onAcceptCheckpoint: { checkpoint in
                    Task {
                        guard !workspace.isLoading else { return }
                        guard await workspace.continueFromCheckpointInCurrentConversation(checkpoint, autoGreet: true, switchToChatSurface: true) != nil else {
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
        store.activeReturnResultConversationBusy = { [weak workspace] conversationId in
            workspace?.isConversationBusyForReturnResult(conversationIdHex: conversationId) ?? false
        }
        store.activeIncomingHandoffAutoAcceptor = { [weak workspace] handoff in
            guard let workspace else { return false }
            await workspace.waitUntilLoaded()
            if handoff.isUnifiedRoundtrip {
                return await workspace.ingestCrossDeviceRoundtripMessage(handoff, switchToChatSurface: false) != nil
            }
            return await workspace.continueFromHandoffInCurrentConversation(handoff, autoGreet: true, switchToChatSurface: false) != nil
        }
        store.activeConversationRecentContextProvider = { [weak workspace] sourceId, limit in
            guard let workspace else { return [] }
            await workspace.waitUntilLoaded()
            return await workspace.recentCrossDeviceContextMessages(for: sourceId, limit: limit)
        }
        store.activeRoundtripResumeHandler = { [weak workspace] in
            guard let workspace else { return }
            await workspace.waitUntilLoaded()
            await workspace.resumePendingCrossDeviceRoundtrips()
        }
        store.collabAnchor = { [weak workspace] id in workspace?.collabOrigin(id) }
        store.collabSummarizer = { [weak workspace] body in
            guard let workspace else { throw CancellationError() }
            return try await workspace.summarizeCollaboration(body)
        }
        store.activeRemoteAssistantMessageInserter = { [weak workspace] resultID, sourceLabel, text, images, conversationId in
            await workspace?.persistRemoteAssistantReply(
                resultID: resultID,
                sourceLabel: sourceLabel,
                text: text,
                images: images,
                conversationIdHex: conversationId
            ) ?? false
        }
        store.activeCrossDeviceCardStatusUpdater = { [weak workspace] cardId, status in
            await workspace?.persistCrossDeviceCardStatus(cardId: cardId, status: status)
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
                    await workspace?.persistCrossDeviceCardStatus(cardId: card.cardId,
                        status: decision == "approve" ? .done : .failed, conversationID: owner)
                }
            }
        }
        router.onContinueHandoff = { [weak workspace, weak store] card in
            guard let workspace, let store, let client = store.activeCloudClient,
                  let handoffId = card.payload.handoffId else { return }
            guard let items = try? await client.fetchUnifiedHandoffs(),
                  store.activeCloudClient === client,
                  let item = items.first(where: { $0.id == handoffId }),
                  await workspace.continueFromHandoffInCurrentConversation(item, autoGreet: true, switchToChatSurface: true) != nil else {
                store.notice = .init(text: "暂时无法载入接力内容，请重试", isError: true)
                return
            }
        }
        router.canReturnHandoffResult = { [weak workspace, weak store] card in
            guard let workspace, let store,
                  store.connection != nil,
                  store.cloudFeatureAvailability.handoffSupported,
                  let source = workspace.selectedID,
                  let pointer = workspace.handoffSourcePointer(for: source),
                  !pointer.sourceDeviceId.isEmpty,
                  !pointer.sourceConversationId.isEmpty else { return false }
            if let cardHandoffId = card.payload.handoffId, !cardHandoffId.isEmpty {
                return pointer.handoffId == cardHandoffId
            }
            return true
        }
        router.onReturnHandoffResult = { [weak workspace, weak store] _ in
            guard let workspace, let store,
                  let source = workspace.selectedID,
                  let pointer = workspace.handoffSourcePointer(for: source) else { return }
            returnHandoffResult(source: source, pointer: pointer, store: store)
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
            let rawSlot: DesktopAvatarSlot = if waitsForInput || blocked {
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
            if rawSlot != .idle {
                DesktopStabilizedAvatarBadge(
                    rawSlot: rawSlot, isExplicitHandoff: isHandoff,
                    waitsForInput: waitsForInput, blocked: blocked, size: 18
                )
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

    /// Compact single-line Specialist Bot rows (0 bots = completely hidden).
    /// Displays the configured portrait and name with current/unread/running state;
    /// never renders instructions/rolePrompt or last message preview underneath the name.
    private var specialistBotsSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("专职 Bot")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Spacer(minLength: 0)
                Button {
                    rolesPresented = false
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

            ForEach(workspace.specialistBots.list()) { bot in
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
            rolesPresented = false
        }, verticalPadding: 3) {
            HStack(spacing: 8) {
                DesktopBotAvatar(bot: bot, size: 22)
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
        .contextMenu { botActions(bot) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isCurrent ? "\(bot.name)，当前专职 Bot" : bot.name)
        .accessibilityValue(isRunning ? "正在运行" : bot.unreadCount > 0 ? "\(bot.unreadCount) 条未读" : "")
    }

    @ViewBuilder private func botActions(_ bot: DesktopSpecialistBot) -> some View {
        Button("编辑专职 Bot…", systemImage: "pencil") { botEditorMode = .edit(bot) }
        Divider()
        Button("删除专职 Bot…", systemImage: "trash", role: .destructive) { deleteBotTarget = bot }
    }

    private func selectResult(_ result: DesktopConversationSearchResult) {
        searchPresented = false
        guard workspace.isChatDestination(result.conversationID) else {
            pendingSearchRecord = result.conversationID
            return
        }
        workspace.showsTaskBoard = false
        if let messageID = result.messageID {
            transcriptFocus = DesktopTranscriptFocus(conversationID: result.conversationID, messageID: messageID)
        } else {
            transcriptFocus = nil
        }
        workspace.openConversationRecord(result.conversationID)
    }

    private func generateTitle(for id: UUID) {
        workspace.openConversationRecord(id)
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
        DesktopSidebarConversationRow(conversation: conversation, workspace: workspace, selected: conversation.id == highlightedResult)
    }

    private var inspector: some View {
        let conversationID = workspace.selectedID
        let isHandoff = conversationID != nil && avatarHandoffs.values.contains(where: { $0 == conversationID })
        return DesktopInspector(workspace: workspace,
            onLocate: { messageID in
                guard let conversationID = workspace.selectedID else { return }
                transcriptFocus = DesktopTranscriptFocus(conversationID: conversationID, messageID: messageID)
                inspectorPresented = false
            },
            onOpenFiles: {
                inspectorPresented = false
                filesPresented = true
            },
            onOpenTasks: {
                inspectorPresented = false
                tasksPresented = true
            },
            onFocusComposer: {
                inspectorPresented = false
                composerFocusRequest += 1
            },
            onOpenPersona: {
                inspectorPresented = false
                if let bot = workspace.activeSpecialistBot {
                    botEditorMode = .edit(bot)
                } else {
                    agentSoulPresented = true
                }
            },
            onOpenKnowledge: {
                inspectorPresented = false
                knowledgePresented = true
            },
            onOpenScheduleBoard: {
                inspectorPresented = false
                workspace.showsTaskBoard = true
            },
            onOpenNotesWall: {
                inspectorPresented = false
                workspace.openNotesWallSurface()
            },
            onOpenSearchSettings: {
                inspectorPresented = false
                searchSettingsPresented = true
            },
            onCreateSpecialistBot: {
                inspectorPresented = false
                botEditorMode = .create
            },
            avatarHandoffActive: isHandoff, activityRequest: activityRequest)
    }

    @ViewBuilder private func conversationActions(_ conversation: DesktopConversationSearchResult) -> some View {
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
    }

    @ViewBuilder private var handoffActions: some View {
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
                        Button("\(device.name)\(device.presenceState == .offline ? "" : " · \(device.statusDisplayText)")") {
                            handoffCurrentConversation(to: device.deviceId, store: store)
                        }
                    }
                }
            }
            Divider()
        }
    }

    private var inspectorExpanded: Bool {
        inspectorCanDock ? inspectorVisible : inspectorPresented
    }

    private var needsCallControl: Bool {
        workspace.voiceCall.isActive && (workspace.activeSurface != .chat || workspace.isLoading
            || workspace.isLoadingSelectedConversation || workspace.selectedConversationUnavailable || workspace.isManagingBackup)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .principal) { toolbarTitle }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) { toolbarTitle }
        }
        if needsCallControl {
            ToolbarItem(placement: .primaryAction) {
                Menu("通话中", systemImage: "phone.fill") {
                    Button("返回通话") {
                        if let owner = workspace.voiceCall.callOwnerID { workspace.openConversationRecord(owner) }
                        workspace.openChatSurface()
                    }
                    Button("挂断", role: .destructive) { workspace.voiceCall.endCall() }
                }
            }
        }
        if workspace.activeSurface == .chat {
            ToolbarItem(placement: .primaryAction) { trailingToolbar }
        }
    }

    @ViewBuilder private var toolbarTitle: some View {
        if workspace.activeSurface == .chat, workspace.hasSelectedConversation {
            conversationTitleMenu
        } else {
            Text(windowTitle).font(.headline).lineLimit(1)
        }
    }

    private var conversationTitleMenu: some View {
        Menu {
            Button("开启新话题", systemImage: "plus.message") { workspace.startNewTopic() }
                .disabled(!workspace.canStartNewTopic)
            Divider()
            if let bot = workspace.activeSpecialistBot {
                Button("编辑当前 Bot…", systemImage: "pencil") { botEditorMode = .edit(bot) }
            } else if let summary = workspace.summaries.first(where: { $0.id == workspace.selectedID }) {
                conversationActions(summary.presentation)
            }
            Divider()
            Button("会话文件…", systemImage: "folder") { filesPresented = true }
            handoffActions
            Menu("导出", systemImage: "square.and.arrow.up") { exportActions }
        } label: {
            HStack(spacing: 5) {
                if let bot = workspace.activeSpecialistBot {
                    DesktopBotAvatar(bot: bot, size: 18)
                } else if !inspectorExpanded {
                    dynamicAvatarBadge
                }
                Text(windowTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink).lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            .padding(.horizontal, 8).frame(maxWidth: 380, minHeight: 28)
            .background(titleHovered ? DesktopTheme.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { titleHovered = $0 }
        .help(windowTitle)
        .accessibilityLabel("当前会话，\(windowTitle)")
    }

    private var trailingToolbar: some View {
        let expanded = inspectorExpanded
        let inspectorHelp = expanded ? "隐藏右侧面板" : "显示右侧面板"
        return HStack(spacing: 3) {
            DesktopToolbarIconButton(
                systemName: "doc.text.magnifyingglass", help: "在会话中查找 ⇧⌘F",
                accessibilityLabel: "在会话中查找", disabled: !workspace.selectedConversationHasMessages,
                action: { localFindRequest += 1 }
            )
            DesktopToolbarIconButton(
                systemName: "sidebar.right",
                help: inspectorHelp,
                accessibilityLabel: "右侧面板",
                isActive: expanded,
                action: {
                    if !expanded, !workspace.inspectorRuns.isEmpty { activityRequest += 1 }
                    if inspectorCanDock {
                        inspectorVisible.toggle()
                    } else {
                        inspectorPresented.toggle()
                    }
                }
            )
            .overlay(alignment: .bottom) {
                if !expanded, let first = workspace.inspectorRuns.first {
                    DesktopRunClock(started: first.started, waiting: first.waiting, badge: true)
                        .offset(y: 4).allowsHitTesting(false)
                }
            }
            .background(DesktopToolbarSubframeProbe(identifier: "amber.toolbar.inspectorToggle", toolTip: inspectorHelp))
            .popover(isPresented: $inspectorPresented, arrowEdge: .bottom) {
                inspector.frame(width: 324, height: 540)
            }
        }
        .background(DesktopToolbarSubframeProbe(identifier: "amber.toolbar.actions", toolTip: nil))
    }

    @ViewBuilder private var exportActions: some View {
        Button("完整会话 JSON…") { DesktopFileActions.exportConversation(workspace) }
        if let owner = workspace.selectedID, workspace.hasOlderMessages(for: owner) {
            Button("仅导出已加载的消息 JSON…") { DesktopFileActions.exportConversation(workspace, loadedOnly: true) }
        }
        Divider()
        Button("Markdown…") { DesktopFileActions.exportReadableConversation(workspace, format: .markdown) }
        Button("PDF…") { DesktopFileActions.exportReadableConversation(workspace, format: .pdf) }
    }

    @ViewBuilder
    private var welcome: some View {
        if let bot = workspace.activeSpecialistBot {
            VStack(spacing: 0) {
                Spacer()
                DesktopBotAvatar(bot: bot, size: 58)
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

private struct DesktopSidebarConversationRow: View {
    let conversation: DesktopConversationSearchResult
    let workspace: DesktopWorkspace
    let selected: Bool
    @State private var hovered = false

    var body: some View {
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
            } else if hovered {
                RoundedRectangle(cornerRadius: 8).fill(DesktopTheme.hover)
            }
        }
        .onHover { hovered = $0 }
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

}
