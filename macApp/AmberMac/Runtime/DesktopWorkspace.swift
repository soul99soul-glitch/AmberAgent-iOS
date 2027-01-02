import Foundation
#if canImport(AppKit)
import AppKit
#endif
import Observation
@preconcurrency import GatewayCore

enum DesktopWorkspaceSurface: Equatable, Sendable {
    case chat
    case personalTasks
    case notesWall
    case taskBoard
    case pluginView(pluginID: String, viewID: String)
}

/// A short-lived ticket is issued at insertion, never by scrolling a row into view.
/// Keep consumed parts across lazy view recreation, including the last streaming -> final update.
@MainActor final class DesktopBubbleArrivals {
    enum Slot: Hashable {
        case local(UUID, UUID)
        case topicDivider(UUID, UUID)
        case cloud(DesktopMessageOriginRef)
    }
    enum Part: Hashable {
        case row, timestamp, header, replyQuote, reasoning, toolBar, status, terminalNotice, topicDivider, retryAction
        case text(Int, Int)
        case media(Int)
    }
    final class Ticket {
        let localSend: Bool
        var updated: ContinuousClock.Instant
        private var shown = Set<Part>()

        init(localSend: Bool, now: ContinuousClock.Instant) {
            self.localSend = localSend
            updated = now
        }

        func pending(_ part: Part, now: ContinuousClock.Instant = .now) -> Bool {
            now < updated + .milliseconds(1500) && shown.count < 512 && !shown.contains(part)
        }

        func claim(_ part: Part) -> Bool {
            pending(part) && shown.insert(part).inserted
        }

        func markShown(_ parts: some Sequence<Part>) {
            for part in parts where shown.count < 512 {
                shown.insert(part)
            }
        }

        func inheritShown(_ parts: [Part], from other: Ticket?) {
            guard let other else { return }
            for part in parts where other.shown.contains(part) {
                if shown.count < 512 { shown.insert(part) }
            }
        }
    }

    private var tickets: [Slot: Ticket] = [:]

    func insert(_ slot: Slot, localSend: Bool = false) {
        guard tickets[slot] == nil else { return }
        if tickets.count >= 128, let oldest = tickets.min(by: { $0.value.updated < $1.value.updated }) {
            tickets.removeValue(forKey: oldest.key)
        }
        tickets[slot] = Ticket(localSend: localSend, now: .now)
    }

    subscript(slot: Slot) -> Ticket? { tickets[slot] }
    func clear() { tickets.removeAll() }
}

@MainActor @Observable
final class DesktopWorkspace {
    let bubbleArrivals = DesktopBubbleArrivals()
    // Only a direct submission may reclaim scrolling. Queue delivery and replay can arrive while reading.
    var lastLocalSendID: UUID?

    func announceInsertion(_ message: DesktopMessage, in owner: UUID, localSend: Bool = false) {
        guard owner == selectedID, !message.isHiddenFromTimeline else { return }
        bubbleArrivals.insert(.local(owner, message.rowIdentity), localSend: localSend)
    }

    var conversations: [DesktopConversation] = [] {
        didSet {
            transcriptRevision &+= 1
            transcriptTailChange = nil
        }
    }
    @ObservationIgnored private(set) var transcriptRevision: UInt64 = 0
    @ObservationIgnored private(set) var transcriptTailChange: TranscriptTailChange?

    struct TranscriptTailChange {
        let messageID: UUID
        let sinceRevision: UInt64
    }

    func noteTranscriptTailUpdate(from previous: DesktopMessage, to current: DesktopMessage,
        priorRevision: UInt64, priorChange: TranscriptTailChange?) {
        guard current.state == .streaming, current.role == .assistant,
              !current.isHiddenFromTimeline, !current.isCrossDeviceCard,
              !current.isVoiceCallTranscript, !current.isVoiceCallSummary,
              current.remoteSourceLabel == nil else { return }
        var unchanged = current
        unchanged.text = previous.text
        unchanged.reasoning = previous.reasoning
        unchanged.canonicalJSON = previous.canonicalJSON
        guard unchanged == previous, !previous.isCrossDeviceCard, !previous.isVoiceCallTranscript,
              !previous.isVoiceCallSummary, previous.remoteSourceLabel == nil else { return }
        let from = priorChange?.messageID == current.id ? priorChange?.sinceRevision ?? priorRevision : priorRevision
        transcriptTailChange = .init(messageID: current.id, sinceRevision: from)
    }
    /// Set by the transcript while the reader drags or flicks it. Snapshots then reach the UI ~4×/s instead of ~30×/s
    /// so scrolling keeps the main thread; drain() still delivers every event, and normal pace resumes on release.
    @ObservationIgnored var transcriptIsUserScrolling = false
    private(set) var loadedConversationIDs: Set<UUID> = []
    private(set) var nonEmptyConversationIDs: Set<UUID> = []
    private(set) var contextHistoryVersions: [UUID: Int] = [:]
    @ObservationIgnored private var contextMessageCounts: [UUID: Int] = [:]
    @ObservationIgnored private var contextPresentationCache: (ContextPresentationKey, ContextPresentation)?
    var selectedID: UUID? {
        didSet {
            guard oldValue != selectedID else { return }
            bubbleArrivals.clear()
            for active in activeTasks.values where active.conversationID == oldValue {
                active.replyTools?.discard()
            }
        }
    }
    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            draftTokenTask?.cancel()
            if draft.isEmpty {
                draftTokenTask = nil
                if draftTokenWeight != 0 { draftTokenWeight = 0 }
                return
            }
            draftTokenTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                let weight = DesktopContextBudget.textWeight(self.draft)
                if self.draftTokenWeight != weight { self.draftTokenWeight = weight }
            }
        }
    }
    @ObservationIgnored private var draftTokenTask: Task<Void, Never>?
    private(set) var draftTokenWeight = 0
    var pendingReplyDrafts: [UUID: DesktopReplyTo] = [:]
    var reactionLedger = DesktopReactionFoldingLedger()
    var animatedReactionSequences: [String: [String: Int64]] = [:]
    var pendingReplyTo: DesktopReplyTo? { selectedID.flatMap { pendingReplyDrafts[$0] } }
    /// Composer mode: plain chat, or send the draft to the model council, which reports back into this conversation.
    var composerMode = DesktopComposerMode.chat
    var composerRunID: UUID?
    var searchText = "" { didSet { if searchText != oldValue { scheduleSearch() } } }
    var summaries: [DesktopConversationSummary] = [] {
        // New default-workspace folders are named after the conversation.
        didSet { for summary in summaries { files.locations.noteTitle(summary.title, for: summary.id) } }
    }
    var sidebarResults: [DesktopConversationSearchResult] = []
    var isSearching = false
    var searchErrorMessage: String?
    struct ConversationWindowState: Equatable {
        var windowStartSeq: Int64
        var hasOlder: Bool
        var totalNodeCount: Int
    }

    var loadingConversationIDs: Set<UUID> = []
    var conversationWindows: [UUID: ConversationWindowState] = [:]
    var loadingOlderConversationIDs: Set<UUID> = []
    var isStorageReadOnlyLegacyFallback = false
    static let readOnlyMessage = "会话迁移校验未通过，当前只能阅读和导出。请保留原文件，重启 Amber 后重试。"

    func allowConversationWrite() -> Bool {
        guard !isStorageReadOnlyLegacyFallback else {
            errorMessage = Self.readOnlyMessage
            return false
        }
        return true
    }

    @ObservationIgnored var olderConversationLoads: [UUID: Task<Int, Never>] = [:]
    struct PendingDelegatedMiniRunResult: Sendable {
        let callID: String
        let taskName: String
        let toolName: String
        let outcome: String
        let result: String
    }
    @ObservationIgnored private var pendingDelegatedMiniRunResults: [UUID: [PendingDelegatedMiniRunResult]] = [:]
    @ObservationIgnored private var deliveredDelegatedMiniRunCallIDs: Set<String> = []
    var errorMessage: String?
    /// Active interactive chat generations by conversation ID (sorted by start order via `generationOrder`).
    static let defaultMaxConcurrentTasks = 2
    static let defaultMaxTotalConcurrentTasks = 4
    var maxConcurrentTasks: Int = DesktopWorkspace.defaultMaxConcurrentTasks
    var maxTotalConcurrentTasks: Int = DesktopWorkspace.defaultMaxTotalConcurrentTasks
    var generatingConversationIDs: Set<UUID> = []
    var stoppingConversationIDs: Set<UUID> = []
    var generatingTaskIDs: Set<UUID> = []
    var stoppingTaskIDs: Set<UUID> = []
    var supplementTargets: [UUID: UUID] = [:]
    @ObservationIgnored var generationOrder: [UUID] = []
    @ObservationIgnored var activeTaskOrder: [UUID] = []
    var isGenerating: Bool { !generatingConversationIDs.isEmpty }
    var isStopping: Bool {
        if let selectedID, stoppingConversationIDs.contains(selectedID) { return true }
        return !stoppingConversationIDs.isEmpty && selectedID == nil
    }
    var isSelectedConversationStopping: Bool { selectedID.map(stoppingConversationIDs.contains) ?? false }
    var isLoading = true
    var attachmentLoadCounts: [UUID: Int] = [:]
    var isReadingAttachments: Bool { selectedID.map { (attachmentLoadCounts[$0] ?? 0) > 0 } ?? false }
    var mutatingBranchConversationIDs: Set<UUID> = []
    var isMutatingBranch: Bool { !mutatingBranchConversationIDs.isEmpty }
    var isSelectedConversationMutatingBranch: Bool { selectedID.map(mutatingBranchConversationIDs.contains) ?? false }
    var isManagingBackup = false
    var backupStatusMessage: String?
    var backupErrorMessage: String?
    @ObservationIgnored var backupTask: Task<Void, Never>?
    @ObservationIgnored var backupDataTasks: [UUID: Task<Data, Error>] = [:]
    var pendingAttachments: [DesktopImportedDocument] = []
    var generationConversationID: UUID? {
        if let selectedID, generatingConversationIDs.contains(selectedID) { return selectedID }
        return generationOrder.last { generatingConversationIDs.contains($0) }
    }
    var instructionQueue: [DesktopQueuedInstruction] = []
    let settings: DesktopSettings
    let insights: DesktopConversationInsights
    let artifactShelf: DesktopArtifactShelf
    let files: DesktopWorkspaceFiles
    let agentTasks: DesktopAgentTasks
    let workDecisions: DesktopWorkDecisionStore
    let knowledge: DesktopKnowledgeStore
    let agentSoul: DesktopAgentSoulStore
    let specialistBots: DesktopSpecialistBotStore
    let personalTodos: DesktopPersonalTodoStore
    let agentNotes: DesktopAgentNotesStore
    private(set) var botCollaboration: DesktopBotCollaborationCoordinator!
    var preferredMainHost: DesktopChatHostRoute = .local
    var cloudDialoguePresented = false
    static let primaryConversationKey = "desktop.primaryConversationID.v1"
    var primaryConversationID: UUID? {
        didSet {
            if let primaryConversationID {
                settings.defaults.set(primaryConversationID.uuidString, forKey: Self.primaryConversationKey)
            }
        }
    }
    var recordPreview: DesktopConversationSummary?
    @ObservationIgnored var botDispatchQueues: [UUID: [DesktopPendingBotDispatch]] = [:]
    @ObservationIgnored var botCompletionCallbacks: [UUID: @MainActor (String?, UUID?) async -> Void] = [:]
    @ObservationIgnored private var botDispatcher: DesktopWorkspaceBotDispatcher!
    let mcp: DesktopMCPManager
    let collaborations: DesktopCollaborations
    let recipes: DesktopRecipeRuns
    let webDAV: DesktopWebDAVManager
    let notifications: DesktopNotifications
    let storageUsageSources: [DesktopStorageUsage.Source]
    let imageGeneration: DesktopImageGeneration
    let speech: DesktopSpeechPlayer
    let voiceCall: DesktopVoiceCallSession
    let searchSettings: DesktopSearchSettings
    let plugins: DesktopPluginStore
    /// DeepSeek 专属 `/boost` 的会话级开关。
    let boost: DesktopDeepSeekBoostStore
    let intelligentUIStateStore: IOSIntelligentUIStateStore
    private(set) var intelligentUIHost: DesktopIntelligentUIHost!
    private(set) var genUINativeHost: GenUINativeHost!
    @ObservationIgnored lazy var generativeWidgetActionHandler: DesktopGenerativeWidgetActionHandler = DesktopGenerativeWidgetActionHandler { [weak self] prompt, owner in
        self?.sendWidgetAction(prompt, owner: owner)
    }
    let titles = DesktopTitleGeneration()
    /// Set by the live app; previews and tests run without one.
    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    var autonomy: DesktopAutonomy?
    #endif
    var scheduler: DesktopScheduler?
    var scheduleTriggers: DesktopScheduleTriggers?
    var gateway: DesktopGateway?
    var gatewayReporter: DesktopGatewayReporter?
    var gatewayControl: DesktopGatewayControl?
    @ObservationIgnored var remoteMacUIAccess: (@MainActor @Sendable (_ workItem: String, _ call: String) -> MacUIAccess?)?
    var macDialogue: DesktopMacDialogueCoordinator?
    var externalConversationIDs = Set<UUID>()
    var externalLetters: [DesktopExternalLetter] = []
    var archivedExternalLetters: [DesktopExternalLetter] = []
    enum TaskSection { case todos, crossDevice }
    var taskSection: TaskSection = .todos
    var collabFilter: DesktopCollabFilter = .active
    var collabUnreadCount: Int { externalUnreadCount + (cloudSelf?.unreadCollabTasks.count ?? 0) }
    var collabBadgeCount: Int {
        let tasks = cloudSelf.map { $0.unreadCollabTasks.union($0.pendingCollabTasks).count } ?? 0
        return tasks + externalLetters.count { !$0.archived && ($0.pending || !$0.isRead) }
    }
    var tasksBadgeCount: Int { personalTasksBadgeCount + collabBadgeCount }
    var externalUnreadCount: Int { externalLetters.count { !$0.isRead } }

    func openExternalInbox() {
        macDialogue?.markExternalRead()
        openCollabCenter()
        collabFilter = .mail
    }

    func refreshExternalInbox() {
        archivedExternalLetters = macDialogue?.inboxLetters(archived: true) ?? []
        externalLetters = macDialogue?.externalLetters ?? []
    }
    var boardWriter: DesktopBoardWriter?
    var delegatedApprover: DesktopDelegatedApprover?
    /// Outbound pairing to a cloud amberd; a different slot from the local `gateway` server above.
    var cloudSelf: DesktopCloudSelfStore?
    @ObservationIgnored nonisolated(unsafe) var appDidBecomeActiveObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) var gatewayControlKeepAliveTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var workspaceRefreshTask: Task<Void, Never>?
    @ObservationIgnored var memoryPressureCoordinator: DesktopMemoryPressureCoordinator?

    deinit {
        if let observer = appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        gatewayControlKeepAliveTask?.cancel()
        workspaceRefreshTask?.cancel()
    }

    @ObservationIgnored var registryCache: (modified: Date, sessions: [SessionRecord])?

    /// The gateway's sessions, re-read only when registry.json changed (the board and badge poll every few seconds).
    func gatewaySessions() -> [SessionRecord] {
        let url = GatewayPaths.resolve().registry
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let registryCache, registryCache.modified == modified { return registryCache.sessions }
        let sessions = Array(RegistryStore(url: url).load().sessions.values)
        registryCache = (modified, sessions)
        return sessions
    }

    /// The 「生成会话标题」 model and key for DesktopBoardWriter; nil when none resolves.
    func boardWriterRequest() -> (DesktopProviderConfiguration, String)? { try? requestConfiguration(.title) }

    /// The 「审批模型」 configuration and key for unattended delegated approval; defaults to following `runConfiguration`.
    func delegatedReviewerRequest(for runConfiguration: DesktopProviderConfiguration) -> (DesktopProviderConfiguration, String)? {
        guard let config = settings.configuration(for: .approvalReview, chat: runConfiguration) else { return nil }
        return try? validatedRequest(config)
    }

    /// Appends a concise result message after a user-approved delegated mini-run finishes.
    /// If the conversation is busy, queues once per `callID` and flushes when idle (P2-3).
    func appendDelegatedMiniRunResult(
        to conversationID: UUID,
        callID: String = UUID().uuidString,
        taskName: String,
        toolName: String,
        outcome: String = "succeeded",
        result: String
    ) {
        guard !deliveredDelegatedMiniRunCallIDs.contains(callID) else { return }
        let item = PendingDelegatedMiniRunResult(
            callID: callID, taskName: taskName, toolName: toolName, outcome: outcome, result: result
        )
        if generatingConversationIDs.contains(conversationID)
            || scheduledRunConversationIDs.contains(conversationID)
            || mutatingBranchConversationIDs.contains(conversationID)
            || hasBackgroundWriter(conversationID) {
            var queue = pendingDelegatedMiniRunResults[conversationID] ?? []
            if !queue.contains(where: { $0.callID == callID }) {
                queue.append(item)
                pendingDelegatedMiniRunResults[conversationID] = queue
            }
            return
        }
        deliverDelegatedMiniRunResult(item, to: conversationID)
    }

    func flushPendingDelegatedMiniRunResultsIfIdle(for conversationID: UUID) {
        guard !generatingConversationIDs.contains(conversationID),
              !scheduledRunConversationIDs.contains(conversationID),
              !mutatingBranchConversationIDs.contains(conversationID),
              !hasBackgroundWriter(conversationID),
              let queued = pendingDelegatedMiniRunResults.removeValue(forKey: conversationID),
              !queued.isEmpty else { return }
        for item in queued {
            guard !deliveredDelegatedMiniRunCallIDs.contains(item.callID) else { continue }
            deliverDelegatedMiniRunResult(item, to: conversationID)
        }
    }

    private func deliverDelegatedMiniRunResult(_ item: PendingDelegatedMiniRunResult, to conversationID: UUID) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        deliveredDelegatedMiniRunCallIDs.insert(item.callID)
        let excerpt = DesktopDelegatedApprover.redactedPreview(item.result)
        let headline: String
        switch item.outcome {
        case "succeeded":
            headline = "「\(item.taskName)」待确认操作（\(item.toolName)）已按你的批准执行完毕。"
        case "unknown":
            headline = "「\(item.taskName)」待确认操作（\(item.toolName)）执行结果未知，请先核对状态，避免重复执行。"
        default:
            headline = "「\(item.taskName)」待确认操作（\(item.toolName)）执行失败。"
        }
        let body = excerpt.isEmpty ? headline : "\(headline)\n\n\(excerpt)"
        conversations[index].messages.append(DesktopMessage(role: .assistant, text: body, state: .complete))
        conversations[index].updatedAt = Date()
        persist(conversations[index])
    }

    /// Amber scheduled tasks, their runs and delegated work.
    func boardItems(now: Date = Date(), includePrivateDetails: Bool = false) -> [AmberControl.BoardItem] {
        guard let scheduler else { return [] }
        let live = scheduledRunTaskConversations.map { taskID, conversation in
            DesktopBoard.LiveRun(taskID: taskID, sessionKey: gatewayReporter?.sessionKey(forConversation: conversation),
                approval: agentTasks.records.first { $0.conversationID == conversation && $0.status == .waiting }?.approval,
                conversationID: conversation)
        }
        let sessions = gateway?.isEnabled == true || (gateway != nil && GatewayPaths.resolve().daemonRunning) ? gatewaySessions() : []
        let backgroundRuns = agentTasks.records.filter { $0.background != nil }
        let waitingRunIDs = Set(agentTasks.records.filter { $0.status == .waiting && $0.approval != nil }.map(\.id))
        let watches = scheduler.taskWatches?.watches ?? []
        return DesktopBoard.build(
            tasks: scheduler.tasks,
            live: live,
            paused: scheduler.isPaused,
            sessions: sessions,
            now: now,
            backgroundRuns: backgroundRuns,
            watches: watches,
            decisions: workDecisions.reminders,
            waitingRunIDs: waitingRunIDs,
            includePrivateDetails: includePrivateDetails
        )
    }
    /// Active main column surface: conversation transcript, task board, or an Obsidian-style plugin workspace view.
    var activeSurface: DesktopWorkspaceSurface = .chat {
        didSet {
            guard activeSurface != oldValue else { return }
            specialistBots.setActiveViewedConversation(activeSurface == .chat ? activeSpecialistBot?.conversationID : nil)
        }
    }
    /// The main window shows the task board instead of a conversation (sidebar 「任务」, menu bar, notifications).
    var showsTaskBoard: Bool {
        get { activeSurface == .taskBoard && plugins.isCoreEnabled(.taskBoard) }
        set {
            if newValue {
                guard plugins.isCoreEnabled(.taskBoard) else { return }
                activeSurface = .taskBoard
            } else {
                activeSurface = .chat
            }
        }
    }

    func openChatSurface() {
        activeSurface = .chat
    }

    func openPersonalTasksSurface() {
        taskSection = .todos
        collabFilter = .active
        activeSurface = .personalTasks
    }

    func openNotesWallSurface() {
        activeSurface = .notesWall
    }

    func openPluginView(pluginID: String, viewID: String) {
        guard plugins.activeWorkspaceViews.contains(where: { $0.pluginID == pluginID && $0.viewID == viewID }) else { return }
        activeSurface = .pluginView(pluginID: pluginID, viewID: viewID)
    }

    private var taskInboxAgentRecords: [DesktopAgentTask] {
        let external = externalConversationIDs
        return external.isEmpty ? agentTasks.records : agentTasks.records.filter { !external.contains($0.conversationID) }
    }

    func taskInboxProjection() -> DesktopTaskInboxProjection {
        DesktopTaskInboxBuilder.build(
            todoState: personalTodos.state,
            agentTasks: taskInboxAgentRecords,
            collaborations: collaborations.runs,
            mainConversationId: resolvedMainConversationID,
            specialistBots: specialistBots.bots
        )
    }

    var personalTasksBadgeCount: Int {
        DesktopTaskInboxBuilder.badgeCount(todoState: personalTodos.state, agentTasks: taskInboxAgentRecords,
            collaborations: collaborations.runs)
    }

    var notesWallUnreadCount: Int {
        DesktopNotesWallBuilder.unreadCount(notesState: agentNotes.state,
            cloudCards: cloudSelf?.proactiveCards ?? [])
    }

    func notesWallProjection() -> DesktopNotesWallProjection {
        DesktopNotesWallBuilder.build(
            notesState: agentNotes.state,
            cloudCards: cloudSelf?.proactiveCards ?? [],
            mainConversationId: resolvedMainConversationID,
            mainPersonaName: agentSoul.displayName,
            specialistBots: specialistBots.bots
        )
    }

    /// Executes resident `todo_*` tools for the given conversation.
    func executeTodoTool(name: String, argumentsJSON: String, conversationID: UUID, userText: String? = nil) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let sourceLabel = DesktopTaskInboxBuilder.resolveReadableSource(
            conversationId: conversationID,
            mainConversationId: resolvedMainConversationID,
            specialistBots: specialistBots.bots
        )
        return DesktopPersonalTodoTools.execute(
            name: name,
            arguments: args,
            store: personalTodos,
            conversationID: conversationID,
            sourceLabel: sourceLabel,
            userText: userText
        )
    }

    /// Executes resident `leave_note` tool, distinguishing main persona vs specialist bot authorship.
    func executeNoteTool(argumentsJSON: String, conversationID: UUID) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let author: DesktopNoteAuthorDescriptor
        if let bot = specialistBots.find(conversationID: conversationID) {
            author = DesktopNoteAuthorDescriptor(
                botId: bot.id,
                name: bot.name,
                avatarEmoji: bot.avatarEmoji,
                isMainPersona: false
            )
        } else {
            author = DesktopNoteAuthorDescriptor(
                botId: nil,
                name: agentSoul.displayName,
                avatarEmoji: nil,
                isMainPersona: true
            )
        }
        return DesktopLeaveNoteTool.execute(
            arguments: args,
            store: agentNotes,
            conversationID: conversationID,
            author: author
        )
    }

    /// Adopts a "为你发现" suggested item into active execution and prepares a follow-up draft in the main conversation.
    func delegateSuggestedTodo(_ item: DesktopPersonalTodoItem) throws -> Bool {
        if resolvedMainConversationID == nil { createConversation() }
        guard let targetID = resolvedMainConversationID,
              let adopted = try personalTodos.adoptAndAttachConversation(
            id: item.id,
            conversationId: targetID.uuidString.lowercased(),
            sourceLabel: "主对话"
        ) else { return false }
        select(targetID)
        cloudDialoguePresented = false
        var prompt = "请帮我处理这项待办：\(adopted.title)"
        let cleanNote = adopted.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNote.isEmpty {
            prompt += "\n补充背景：\(cleanNote)"
        }
        draft = prompt
        return true
    }

    /// Opens the source conversation (or main conversation) from a sticky note and seeds a natural follow-up draft.
    func continueNoteInChat(_ entry: DesktopNotesWallEntry) {
        let cleanExcerpt = DesktopNoteMarkdownPreview.stripSyntax(entry.body)
        let clippedExcerpt = cleanExcerpt.count > 160 ? String(cleanExcerpt.prefix(159)) + "…" : cleanExcerpt
        let prompt: String
        if let checkPrompt = entry.cloudCard?.checkPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !checkPrompt.isEmpty {
            prompt = checkPrompt
        } else if !clippedExcerpt.isEmpty && clippedExcerpt != entry.title {
            prompt = "关于便签「\(entry.title)」，我们接着聊聊：\n\(clippedExcerpt)"
        } else {
            prompt = "关于便签「\(entry.title)」，我们接着聊聊。"
        }

        if entry.isCloudCard, let session = cloudSelf?.dialogueSession {
            selectMainConversation()
            session.select(DesktopCloudDialogueProjection.primaryConversationID)
            session.draft = prompt
            setPreferredMainHost(.cloud)
            return
        }
        if let botId = entry.authorBotId, specialistBots.find(id: botId) != nil {
            selectSpecialistBot(botId)
        } else if let convID = entry.conversationId, isChatDestination(convID) {
            select(convID)
        } else {
            selectMainConversation()
        }
        cloudDialoguePresented = false
        draft = prompt
        activeSurface = .chat
    }

    func reconcilePluginState() {
        recipes.store.registeredTools = plugins.activeRecipeRegisteredTools()
        switch activeSurface {
        case .chat, .personalTasks, .notesWall:
            break
        case .taskBoard:
            if !plugins.isCoreEnabled(.taskBoard) { activeSurface = .chat }
        case .pluginView(let pluginID, let viewID):
            if !plugins.activeWorkspaceViews.contains(where: { $0.pluginID == pluginID && $0.viewID == viewID }) {
                activeSurface = .chat
            }
        }
        if !plugins.isCoreEnabled(.collaborations), composerMode != .chat {
            composerMode = .chat
        }
    }
    var savingCollaborationRuns: Set<UUID> = []
    var savedCollaborationRuns: Set<UUID> = []
    var collaborationSaveErrors: [UUID: String] = [:]
    @ObservationIgnored var collaborationSaveTasks: [UUID: Task<Void, Never>] = [:]
    var selectedFiles: [DesktopWorkspaceFile] = []
    var selectedFilesTruncated = false
    /// Bumped when a workspace folder choice changes, so views showing locations re-read them.
    var workspaceLocationVersion = 0
    var fileErrorMessage: String?
    var fileStatusMessage: String?
    var isLoadingFiles = false
    var filePreview: DesktopImportedDocument?
    var filePreviewErrorMessage: String?
    var isLoadingFilePreview = false
    @ObservationIgnored var filesToken = UUID()
    @ObservationIgnored var fileTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var filePreviewToken = UUID()
    @ObservationIgnored var fileErrors: [UUID: String] = [:]
    @ObservationIgnored var fileReadFailures: Set<UUID> = []

    struct ActiveGeneration {
        var startedAt = Date()
        var replyTools: DesktopReplyTools?
        let token: UUID
        let conversationID: UUID
        let title: String
        let userMessageID: UUID?
        let initialAssistantID: UUID
        var trailingStatusRowID: UUID? = nil
        /// Dedicated synthetic row ID used only when a trailing status row is rendered outside
        /// `conversation.messages`, so it never collides with an existing assistant row's `rowIdentity`.
        let detachedStatusRowID: UUID = UUID()
        var effectiveTrailingStatusRowID: UUID { trailingStatusRowID ?? initialAssistantID }
        var voiceCallID: String?
        let run: DesktopGeneration
        var assistantID: UUID?
        var prefixIDs: [UUID]
        var ownedMessageIDs: [UUID]
        var onVoiceReplyFinished: ((DesktopMessage?) -> Void)?
        let usesTools: Bool
        var acceptsComposerFollowups = false
        var suppressAutoDequeueOnCancel = false
        var pendingPreflightRollback: (draft: DesktopQueuedInstruction.OriginalDraft?, replyTo: DesktopReplyTo?, userMessageID: UUID)? = nil
        var failedInputCheckpoint: Set<UUID> = []
        var task: Task<Void, Never>?
        var lastCheckpoint: Date
        var personaStatus: DesktopPersonaStatus?
        var immediateAckEnabled: Bool = false
        var immediateAckDomains: [String] = []
        var emittedImmediateAckText: String? = nil
        var hasMainVisibleBodyArrived: Bool = false
        var isPluginWake = false
        var autoGreetContinuityId: String? = nil
        var roundtripId: String? = nil
        var roundtripSourceDeviceName: String? = nil
        var toolHeadline: String? = nil
        var genUIPolicy: DesktopGenUIRunPolicy = .disabled
        var generativeUiRequirement: DesktopGenerativeUiRequirement = .none
        var generativeUiRepairAttempted: Bool = false
        var generativeUiRepairNoticeID: UUID? = nil
        var generativeUiConfiguration: DesktopProviderConfiguration? = nil
        var generativeUiApiKey: String? = nil
        var generativeUiOriginalHistory: [DesktopMessage]? = nil
        var roundtripRepairOriginalAssistantIDs: Set<UUID> = []
    }

    @ObservationIgnored let storage: any DesktopConversationStorage
    @ObservationIgnored var statusProvider: (any DesktopTextProvider)?
    var dialoguePersonaStatus: [UUID: DesktopPersonaStatus] = [:]
    @ObservationIgnored let provider: any DesktopTextProvider
    @ObservationIgnored var collabWrites: [UUID: [DesktopCollabWrite]] = [:]
    @ObservationIgnored var persistence: Task<Void, Never>?
    @ObservationIgnored var activeTasks: [UUID: ActiveGeneration] = [:]
    var failedQueuedNewTaskIDs: Set<UUID> = []
    @ObservationIgnored var detaching = Set<UUID>()
    @ObservationIgnored var backgroundTokens: [UUID: UUID] = [:]
    @ObservationIgnored var backgroundGenerations: [UUID: DesktopGeneration] = [:]
    @ObservationIgnored var backgroundResults: [UUID: [DesktopMessage]] = [:]
    @ObservationIgnored var backgroundConsumers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var backgroundDeadlines: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var suspendingBackground = Set<UUID>()
    #if DEBUG
    @ObservationIgnored var beforeHandoffCommit: (() async -> Void)?
    #endif
    @ObservationIgnored var backgroundDeliveries = Set<UUID>()
    var activeToolHeadlines: [UUID: String] = [:]
    var activeModelWaitPhrases: [UUID: String] = [:]
    var activeModelWaitRetrying: Set<UUID> = []
    var avatarToolActivities: [UUID: DesktopAvatarSlot] = [:]
    var activeGenerations: [UUID: ActiveGeneration] {
        var result: [UUID: ActiveGeneration] = [:]
        for token in activeTaskOrder {
            if let task = activeTasks[token] {
                result[task.conversationID] = task
            }
        }
        return result
    }
    @ObservationIgnored var isTerminating = false
    @ObservationIgnored var queuedRequestTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    var readySupplementRuns: [UUID: [UUID]] = [:]
    @ObservationIgnored var inFlightHandoffAcceptIds: Set<String> = []
    @ObservationIgnored var inFlightAutoGreetKeys: Set<String> = []
    @ObservationIgnored var pendingAutoGreetByConversation: [UUID: (continuityId: String, sourceDeviceName: String)] = [:]
    @ObservationIgnored var inFlightRoundtripReplyIds: Set<String> = []
    @ObservationIgnored var inFlightRoundtripReturnIds: Set<String> = []
    @ObservationIgnored var pendingRoundtripQueueByConversation: [UUID: [String]] = [:]
    /// Exponential backoff delays for `return_result` delivery retries (§4.2: 2s / 6s / 15s); injectable for tests.
    @ObservationIgnored var roundtripReturnRetryDelaysSeconds: [TimeInterval] = [2, 6, 15]
    @ObservationIgnored var drafts: [UUID: String] = [:]
    @ObservationIgnored var attachments: [UUID: [DesktopImportedDocument]] = [:]
    @ObservationIgnored var attachmentDraftAnchors: [UUID: [UUID: String]] = [:]
    @ObservationIgnored var loadingTask: Task<Void, Never>?
    @ObservationIgnored var attachmentTasks: [UUID: (owner: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var conversationErrors: [UUID: String] = [:]
    @ObservationIgnored var autoCompaction = DesktopAutoCompactionPolicy()
    /// Request-time context notices (budget trimming) shown next to the context panel.
    var contextNotices: [UUID: String] = [:]
    /// Fingerprint of the last request's turn-invariant prefix per conversation: equal values mean a provider
    /// that supports prefix caching can reuse it.
    var contextPrefixFingerprints: [UUID: UInt64] = [:]
    @ObservationIgnored var unsavedConversationIDs: Set<UUID> = []
    @ObservationIgnored var unsavedMetadataIDs: Set<UUID> = []
    @ObservationIgnored var pendingConversationWrites: [UUID: Int] = [:]
    @ObservationIgnored var lastStreamingCheckpoints: [UUID: DesktopConversation] = [:]
    @ObservationIgnored private var recentLoadedConversations: [UUID] = []
    @ObservationIgnored var durableConversationIDs: Set<UUID> = []
    @ObservationIgnored private var evictsLoadedConversations = false
    @ObservationIgnored var branchMutationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var branchGenerationCancelled: Set<UUID> = []
    /// Conversations a scheduled task is writing into right now; the composer and branch edits stay off them.
    var scheduledRunConversationIDs: Set<UUID> = []
    /// Scheduled runs in flight: task id → the conversation it writes into (task board).
    var scheduledRunTaskConversations: [UUID: UUID] = [:]
    @ObservationIgnored var scheduledGenerations: [UUID: DesktopGeneration] = [:]
    /// Conversations a remote Mac dialogue work item is writing into right now.
    var dialogueRunConversationIDs: Set<UUID> = []
    func hasBackgroundWriter(_ id: UUID) -> Bool {
        scheduledRunConversationIDs.contains(id) || dialogueRunConversationIDs.contains(id)
    }
    @ObservationIgnored var dialogueGenerations: [String: (run: DesktopGeneration, conversationID: UUID, startedAt: Date)] = [:]
    @ObservationIgnored var dialogueRunTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var dialogueConversationByRemoteKey: [String: UUID] = [:]
    @ObservationIgnored var dialogueWorkItemByConversation: [UUID: String] = [:]

    @ObservationIgnored var conversationLoads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored var searchToken = UUID()
    @ObservationIgnored var storedSearchResults: [DesktopConversationSearchResult] = []

    enum WriteKind { case messages, metadata }
    static let saveFailureMessage = "会话保存失败，当前内容仍在窗口中。请导出备份并检查磁盘空间或文件权限。"

    init(settings: DesktopSettings, storage: any DesktopConversationStorage,
         provider: any DesktopTextProvider, initialConversations: [DesktopConversation]? = nil,
         insights: DesktopConversationInsights? = nil, files: DesktopWorkspaceFiles = DesktopWorkspaceFiles(),
         agentTasks: DesktopAgentTasks? = nil,
         workDecisions: DesktopWorkDecisionStore? = nil,
         knowledge: DesktopKnowledgeStore? = nil,
         agentSoul: DesktopAgentSoulStore? = nil,
         specialistBots: DesktopSpecialistBotStore? = nil,
         personalTodos: DesktopPersonalTodoStore? = nil,
         agentNotes: DesktopAgentNotesStore? = nil,
         mcp: DesktopMCPManager? = nil, collaborations: DesktopCollaborations? = nil, recipes: DesktopRecipeRuns? = nil,
         webDAV: DesktopWebDAVManager? = nil, notifications: DesktopNotifications? = nil,
         storageUsageSources: [DesktopStorageUsage.Source]? = nil,
         imageGeneration: DesktopImageGeneration? = nil, speech: DesktopSpeechPlayer? = nil,
         voiceCall: DesktopVoiceCallSession? = nil,
         searchSettings: DesktopSearchSettings? = nil, artifactShelf: DesktopArtifactShelf? = nil,
         plugins: DesktopPluginStore? = nil, boost: DesktopDeepSeekBoostStore? = nil,
         intelligentUIStateStore: IOSIntelligentUIStateStore? = nil,
         intelligentUIReceiptsFileURL: URL? = nil) {
        self.settings = settings
        self.insights = insights ?? DesktopConversationInsights()
        self.artifactShelf = artifactShelf ?? DesktopArtifactShelf()
        self.files = files
        self.agentTasks = agentTasks ?? DesktopAgentTasks()
        self.workDecisions = workDecisions ?? DesktopWorkDecisionStore()
        self.boost = boost ?? DesktopDeepSeekBoostStore()
        self.intelligentUIStateStore = intelligentUIStateStore ?? IOSIntelligentUIStateStore()
        self.knowledge = knowledge ?? DesktopKnowledgeStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-preview-knowledge-" + UUID().uuidString, isDirectory: true))
        self.agentSoul = agentSoul ?? DesktopAgentSoulStore(knowledge: self.knowledge)
        self.specialistBots = specialistBots ?? DesktopSpecialistBotStore(storageFile: nil)
        self.knowledge.specialistBots = self.specialistBots
        self.personalTodos = personalTodos ?? DesktopPersonalTodoStore(storageFile: nil)
        self.agentNotes = agentNotes ?? DesktopAgentNotesStore(storageFile: nil)
        self.mcp = mcp ?? DesktopMCPManager(store: DesktopMCPStore(
            defaults: UserDefaults(suiteName: "amber.preview.mcp." + UUID().uuidString)!, credentials: DesktopMemoryCredentials()))
        self.collaborations = collaborations ?? DesktopCollaborations(settings: settings, provider: provider)
        self.plugins = plugins ?? DesktopPluginStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("amber-preview-plugins-" + UUID().uuidString, isDirectory: true),
            defaults: UserDefaults(suiteName: "amber.preview.plugins." + UUID().uuidString)!,
            credentials: DesktopMemoryCredentials()
        )
        let defaultRecipeStore = DesktopRecipeStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("amber-preview-recipes-" + UUID().uuidString),
            registeredTools: self.plugins.activeRecipeRegisteredTools()
        )
        if let recipes {
            self.recipes = recipes
        } else {
            #if !AMBER_MAC_PREVIEW && canImport(Shared)
            if let agentProvider = provider as? DesktopAgentProvider {
                self.recipes = DesktopRecipeRuns(store: defaultRecipeStore, tasks: self.agentTasks) {
                    try await agentProvider.performRecipeTool(runID: $0, owner: $1, name: $2, argumentsJSON: $3)
                }
            } else {
                self.recipes = DesktopRecipeRuns(store: defaultRecipeStore, tasks: self.agentTasks)
            }
            #else
            self.recipes = DesktopRecipeRuns(store: defaultRecipeStore, tasks: self.agentTasks)
            #endif
        }
        self.webDAV = webDAV ?? DesktopWebDAVManager(defaults: UserDefaults(suiteName: "amber.preview.webdav." + UUID().uuidString)!,
            credentials: DesktopMemoryCredentials())
        self.notifications = notifications ?? DesktopNotifications(settings: settings)
        self.imageGeneration = imageGeneration ?? DesktopImageGeneration(settings: settings, files: files)
        let resolvedSpeech = speech ?? DesktopSpeechPlayer(settings: settings)
        self.speech = resolvedSpeech
        self.voiceCall = voiceCall ?? DesktopVoiceCallSession(speechPlayer: resolvedSpeech)
        self.searchSettings = searchSettings ?? DesktopSearchSettings(
            defaults: UserDefaults(suiteName: "amber.preview.search." + UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        self.storageUsageSources = storageUsageSources ?? [
            .init(id: "conversations", title: "会话与辅助记录", directories: [], note: "会话保存在内存中，不计为磁盘文件。"),
            .init(id: "workspaces", title: "会话文件与成果", directories: nil, note: "界面预览的独立临时工作区未统计。"),
            .init(id: "knowledge", title: "知识资料与记忆", directories: [self.knowledge.directory]),
            .init(id: "tasks", title: "工具任务记录", directories: nil, note: "界面预览的任务记录未统计。"),
            .init(id: "collaborations", title: "协作记录", directories: nil, note: "界面预览的协作记录未统计。"),
            .init(id: "recipes", title: "Recipe", directories: [self.recipes.store.directory.appendingPathComponent("recipes")])
        ]
        self.storage = storage
        self.provider = provider
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        if let agent = provider as? DesktopAgentProvider {
            agent.blocks = DesktopBlockCatalog(recipes: self.recipes.store, plugins: self.plugins)
        }
        #endif
        let dispatcher = DesktopWorkspaceBotDispatcher()
        self.botDispatcher = dispatcher
        self.botCollaboration = DesktopBotCollaborationCoordinator(
            specialistBotStore: self.specialistBots,
            agentSoul: self.agentSoul,
            mainConversationIDProvider: { [weak self] in self?.resolvedMainConversationID },
            ensureConversationForBot: { [weak self] bot in _ = self?.ensureSpecialistBotConversation(bot) },
            dispatcher: dispatcher,
            files: self.files
        )
        dispatcher.workspace = self
        self.agentTasks.onApprovalResolved = { [weak self] record, approval, allow, answer, actorDeviceID, isRemote in
            guard let self else { return }
            let workItemID = self.dialogueWorkItemByConversation[record.conversationID]
                ?? self.scheduler?.taskWatches?.watches.first(where: { $0.id == record.id })?.binding.workItemID
            let resolvedActor: String
            if let actor = actorDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines), !actor.isEmpty {
                resolvedActor = actor
            } else if isRemote {
                resolvedActor = "remote:unknown"
            } else {
                resolvedActor = self.cloudSelf?.connection?.deviceId ?? self.localExecutionDeviceName
            }
            self.workDecisions.recordApprovalResolution(
                taskID: record.id,
                workItemID: workItemID,
                approval: approval,
                allow: allow,
                answer: answer,
                actorDeviceID: resolvedActor
            )
            self.cloudSelf?.macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.2)
        }
        self.agentTasks.isOriginSessionValid = { [weak self] originID in
            guard let self else { return false }
            return !self.archivedConversationIDs.contains(originID) && self.summaries.contains(where: { $0.id == originID })
        }
        self.agentTasks.onTaskFinished = { [weak self] runID, status in
            guard let self, status != .interrupted else { return }
            self.workDecisions.clearReminders(for: runID)
        }
        self.agentTasks.answeredDecisionLookup = { [weak self] runID, explicitKey, question in
            guard let self else { return nil }
            let record = self.agentTasks.records.first { $0.id == runID }
            let workItemID = record.flatMap { self.dialogueWorkItemByConversation[$0.conversationID] }
                ?? self.scheduler?.taskWatches?.watches.first(where: { $0.id == runID })?.binding.workItemID
            return self.workDecisions.answeredDecision(
                taskID: runID,
                workItemID: workItemID,
                explicitKey: explicitKey,
                question: question
            )?.answer
        }
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        (provider as? DesktopAgentProvider)?.recipeContext = { [weak self] owner in
            guard let self else { throw CancellationError() }
            return self.toolRunContext(conversationID: owner, toolsEnabled: true,
                subagentsEnabled: self.agentTasks.subagentsEnabled)
        }
        #endif
        self.intelligentUIHost = DesktopIntelligentUIHost(
            stateStore: self.intelligentUIStateStore,
            receiptsFileURL: intelligentUIReceiptsFileURL,
            submitAction: { [weak self] submission in
                guard let self else { return .failure("工作区已释放。") }
                return await self.submitIntelligentUI(submission)
            },
            insertDraftAction: { [weak self] submission in
                guard let self else { return .failure("工作区已释放。") }
                return self.insertIntelligentUIDraft(submission)
            }
        )
        self.genUINativeHost = GenUINativeHost(
            stateStore: self.intelligentUIStateStore,
            submitHandler: { [weak self] source, surface, receipt, naturalText in
                guard let self else { return .failure("工作区已释放。") }
                return await self.submitGenUINativeEvent(
                    source: source,
                    surface: surface,
                    receipt: receipt,
                    naturalText: naturalText
                )
            }
        )
        self.plugins.history = DesktopPluginHistory(storage: storage, insights: self.insights)
        self.insights.onArchived = { [weak self] owner, checkpoint in
            self?.plugins.dispatchHook("conversation.archived", metadata: .archived(
                conversationId: owner.uuidString, episodeId: checkpoint.id.uuidString, messageCount: checkpoint.coveredMessageIDs.count))
        }
        self.plugins.onStateChanged = { [weak self] in
            self?.reconcilePluginState()
        }
        self.plugins.conversationSnapshotProvider = { [weak self] in
            guard let self, let conv = self.selectedConversation else {
                return DesktopPluginConversationSnapshot(id: "", title: "当前对话", messageCount: 0, messages: [])
            }
            let recent = conv.messages.suffix(20).map { msg in
                DesktopPluginConversationSnapshot.MessageItem(
                    id: msg.id.uuidString,
                    role: msg.role.rawValue,
                    content: msg.text
                )
            }
            return DesktopPluginConversationSnapshot(
                id: conv.id.uuidString,
                title: conv.title,
                messageCount: conv.messages.count,
                messages: recent
            )
        }
        self.plugins.onInsertToComposerRequest = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.draft = trimmed
            } else {
                self.draft += "\n\n" + trimmed
            }
        }
        self.plugins.onOpenPluginViewRequest = { [weak self] pluginID, viewID in
            self?.openPluginView(pluginID: pluginID, viewID: viewID)
        }
        #if canImport(AppKit)
        if self.plugins.onConfirmRequest == nil {
            self.plugins.onConfirmRequest = { title, message in
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                alert.addButton(withTitle: "确定")
                alert.addButton(withTitle: "取消")
                return alert.runModal() == .alertFirstButtonReturn
            }
        }
        #endif
        reconcilePluginState()
        if let initialConversations {
            conversations = initialConversations
            loadedConversationIDs = Set(initialConversations.map(\.id))
            for value in initialConversations { noteConversationHistory(value) }
            summaries = DesktopConversationSummary.ordered(initialConversations.map(DesktopConversationSummary.init))
            refreshSidebar()
            let botIDs = specialistBotConversationIDs
            let available = initialConversations.filter {
                !botIDs.contains($0.id) && !archivedConversationIDs.contains($0.id) && !recoveryMaterialIDs.contains($0.id)
            }
            let saved = settings.defaults.string(forKey: Self.primaryConversationKey).flatMap(UUID.init(uuidString:))
            selectedID = available.first { $0.id == saved }?.id
                ?? available.filter { $0.messages.contains { $0.remoteResultID?.hasPrefix("chat.sync:") == true } }
                    .max { $0.updatedAt.timeIntervalSince($1.updatedAt) < 0 }?.id
                ?? available.first?.id ?? initialConversations.first { botIDs.contains($0.id) }?.id
            if let selectedID {
                if botIDs.contains(selectedID) {
                    self.specialistBots.setActiveViewedConversation(selectedID)
                } else {
                    primaryConversationID = selectedID
                }
            }
            isLoading = false
            if let selectedID {
                self.insights.load(selectedID)
                self.refreshIntelligentUIReceipts(for: selectedID)
                reloadFiles()
            }
        } else {
            evictsLoadedConversations = true
            loadingTask = Task { await load() }
        }
    }

    var selectedConversation: DesktopConversation? { conversations.first { $0.id == selectedID } }
    var selectedQueuedMessages: [DesktopQueuedInstruction] { instructionQueue.filter { $0.conversationID == selectedID } }
    var canQueueInstruction: Bool {
        isSelectedConversationGenerating && !isSelectedConversationStopping && !isReadingAttachments && pendingAttachments.isEmpty
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var isSelectedConversationGenerating: Bool { selectedID.map(generatingConversationIDs.contains) ?? false }
    func isConversationGenerating(_ id: UUID) -> Bool { generatingConversationIDs.contains(id) }
    func isConversationMutatingBranch(_ id: UUID) -> Bool { mutatingBranchConversationIDs.contains(id) }
    var isLoadingSelectedConversation: Bool { selectedID.map { loadingConversationIDs.contains($0) } ?? false }
    var selectedConversationUnavailable: Bool { selectedID.map { !loadedConversationIDs.contains($0) } ?? false }
    var hasSelectedConversation: Bool { selectedID.map(loadedConversationIDs.contains) ?? false }
    var selectedConversationHasMessages: Bool { selectedID.map(nonEmptyConversationIDs.contains) ?? false }
    var selectedConversationTitle: String {
        if let bot = activeSpecialistBot { return bot.name }
        return summaries.first { $0.id == selectedID }?.title ?? "Amber"
    }

    struct ContextPresentationKey: Equatable {
        let owner: UUID
        let version: Int
        let insightIDs: [UUID?]
    }

    struct ContextPresentation {
        let owner: UUID
        let historyTokens: Int
        let usage: DesktopTokenUsage?
        let insights: [DesktopInsightKind: DesktopInsightValue]
    }

    var contextPresentationKey: ContextPresentationKey? {
        guard let owner = selectedID, loadedConversationIDs.contains(owner) else { return nil }
        return .init(owner: owner, version: contextHistoryVersions[owner, default: 0], insightIDs: insights.presentationIDs(for: owner))
    }

    func contextPresentation(for key: ContextPresentationKey) -> ContextPresentation? {
        if let (previous, presentation) = contextPresentationCache, previous == key { return presentation }
        guard let conversation = conversations.first(where: { $0.id == key.owner }) else { return nil }
        let values = DesktopInsightKind.allCases.compactMap { kind in
            insights.value(kind, for: conversation).map { (kind, $0) }
        }
        let messages = insights.currentTopic(conversation.messages, owner: key.owner).filter { $0.state != .streaming }
        let presentation = ContextPresentation(
            owner: key.owner, historyTokens: DesktopContextBudget.estimate(insights.projectTopic(messages, conversationID: key.owner).messages),
            usage: DesktopTokenUsage.latest(in: messages), insights: Dictionary(uniqueKeysWithValues: values))
        contextPresentationCache = (key, presentation)
        return presentation
    }

    var contextInputTokens: Int {
        let weight = DesktopContextBudget.textWeight(settings.systemPrompt) + draftTokenWeight
            + pendingAttachments.reduce(0) { $0 + DesktopContextBudget.textWeight($1.text) }
        return DesktopContextBudget.tokens(forWeight: weight)
    }
    /// DeepSeek 专属 `/boost` 只在当前会话选中 DeepSeek 模型时可用。
    var isBoostAvailable: Bool { selectedID != nil && DesktopDeepSeekBoost.isDeepSeek(settings.selectedProvider) }
    /// 已开启且当前确实是 DeepSeek：此时该会话的 system 末尾会带上专属提示词。
    var isBoostActive: Bool { isBoostAvailable && boost.isEnabled(selectedID) }

    func toggleBoost() {
        guard let selectedID else { return }
        boost.setEnabled(!boost.isEnabled(selectedID), for: selectedID)
    }

    /// 输入框里的 `/boost` 按回车只切换开关，不把这段文字当成用户消息发出去。
    @discardableResult
    func toggleBoostFromDraft() -> Bool {
        guard composerMode == .chat, isBoostAvailable,
              draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == DesktopDeepSeekBoost.slash else { return false }
        toggleBoost()
        draft = ""
        return true
    }

    var supportedThinkingLevels: [DesktopReasoningLevel] {
        settings.selectedModelSupportedReasoningLevels
    }

    var isThinkingLevelAvailable: Bool {
        !supportedThinkingLevels.isEmpty
    }

    var selectedThinkingLevel: DesktopReasoningLevel {
        settings.selectedModelReasoning
    }

    func setThinkingLevel(_ level: DesktopReasoningLevel) {
        settings.setSelectedModelReasoning(level)
    }

    func windowStartSeq(for id: UUID) -> Int64 {
        conversationWindows[id]?.windowStartSeq ?? Int64.min
    }

    func hasOlderMessages(for id: UUID) -> Bool {
        conversationWindows[id]?.hasOlder ?? false
    }

    func isLoadingOlderMessages(for id: UUID) -> Bool {
        loadingOlderConversationIDs.contains(id)
    }

    func applySavedWindow(_ window: DesktopConversationWindow, for id: UUID) {
        if let existing = conversationWindows[id], existing.windowStartSeq < window.windowStartSeq {
            // An older-page load extended the in-memory window while this save was in flight:
            // preserve the earlier windowStartSeq & hasOlder so we never lose visibility of older rows.
            conversationWindows[id] = ConversationWindowState(
                windowStartSeq: existing.windowStartSeq,
                hasOlder: existing.hasOlder,
                totalNodeCount: max(window.totalNodeCount, conversations.first(where: { $0.id == id })?.messages.count ?? 0)
            )
        } else {
            conversationWindows[id] = ConversationWindowState(
                windowStartSeq: window.windowStartSeq,
                hasOlder: window.hasOlder,
                totalNodeCount: window.totalNodeCount
            )
        }
    }

    func load() async {
        do {
            summaries = DesktopConversationSummary.ordered(try await storage.listSummaries())
            isStorageReadOnlyLegacyFallback = await storage.isReadOnlyLegacyFallback()
            if isStorageReadOnlyLegacyFallback { errorMessage = Self.readOnlyMessage }
            refreshSidebar()
            let botIDs = specialistBotConversationIDs
            await scheduler?.waitUntilLoaded()
            await restorePrimaryConversation()
            selectedID = visibleFallbackConversationID
            if let selectedID {
                if botIDs.contains(selectedID) {
                    specialistBots.setActiveViewedConversation(selectedID)
                }
            }
            reloadFiles()
            if let selectedID { await loadConversation(selectedID)?.value }
            await persistence?.value
        } catch { errorMessage = "读取会话列表失败。原始文件已保留，请重试启动或检查文件权限。" }
        isLoading = false
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        autonomy?.reconcile()
        #endif
    }

    @discardableResult
    func loadConversation(_ id: UUID) -> Task<Void, Never>? {
        guard conversations.contains(where: { $0.id == id }) == false else { return nil }
        if let task = conversationLoads[id] { return task }
        guard summaries.contains(where: { $0.id == id }) else { return nil }
        loadingConversationIDs.insert(id)
        let task = Task {
            defer { loadingConversationIDs.remove(id); conversationLoads[id] = nil }
            do {
                guard let window = try await storage.loadHotWindow(id, minTail: 80, hardCap: 400) else {
                    throw DesktopRuntimeError.message("找不到会话文件。")
                }
                isStorageReadOnlyLegacyFallback = await storage.isReadOnlyLegacyFallback()
                await insights.waitUntilLoaded(id)
                var prefixIDs: [UUID]?
                if window.hasOlder, insights.needsPrefixIDs(id) {
                    prefixIDs = try? await storage.olderMessageIDs(id, beforeSeq: window.windowStartSeq)
                }
                var value = window.conversation
                guard let summary = summaries.first(where: { $0.id == id }),
                      !conversations.contains(where: { $0.id == id }) else { return }
                value.title = summary.title
                value.isPinned = summary.isPinned
                let recovered = value.messages.contains { $0.state == .streaming }
                for index in value.messages.indices where value.messages[index].state == .streaming {
                    value.messages[index].state = .cancelled
                }
                conversationWindows[id] = ConversationWindowState(
                    windowStartSeq: window.windowStartSeq,
                    hasOlder: window.hasOlder,
                    totalNodeCount: window.totalNodeCount
                )
                insights.unloadedPrefixIDs[id] = prefixIDs
                insertLoadedConversation(value)
                durableConversationIDs.insert(id)
                updateSummary(value)
                if !unsavedConversationIDs.contains(id), !unsavedMetadataIDs.contains(id) {
                    conversationErrors[id] = nil
                    if selectedID == id { errorMessage = nil }
                }
                if window.hasOlder, insights.needsPrefixIDs(id), prefixIDs == nil {
                    recordError("无法核对早期消息，本次未使用历史摘要。", owner: id)
                }
                refreshIntelligentUIReceipts(for: id)
                if isStorageReadOnlyLegacyFallback {
                    if selectedID == id { errorMessage = Self.readOnlyMessage }
                } else if recovered { persist(value) }
            } catch {
                guard summaries.contains(where: { $0.id == id }) else { return }
                let detail = (error as? DesktopRuntimeError)?.localizedDescription
                recordError(detail ?? "读取会话失败。原始文件已保留，请重新读取或检查文件权限。", owner: id)
            }
        }
        conversationLoads[id] = task
        return task
    }

    func reloadSelectedConversation() {
        guard let selectedID else { return }
        loadConversation(selectedID)
    }

    func waitUntilSelectedConversationLoaded() async {
        guard let selectedID else { return }
        await conversationLoads[selectedID]?.value
    }

    @discardableResult
    func loadOlderMessages(for id: UUID, limit: Int = 60) async -> Int {
        // A branch or collaboration replaces the entire array. Read its new boundary after it commits.
        while let replacement = branchMutationTasks[id] { await replacement.value }
        if let running = olderConversationLoads[id] { return await running.value }
        guard let state = conversationWindows[id], state.hasOlder, state.windowStartSeq > Int64.min else { return 0 }
        loadingOlderConversationIDs.insert(id)
        let beforeSeq = state.windowStartSeq
        let task = Task<Int, Never> {
            defer {
                loadingOlderConversationIDs.remove(id)
                olderConversationLoads[id] = nil
            }
            do {
                let page = try await storage.loadOlderMessages(id, beforeSeq: beforeSeq, limit: limit)
                guard let index = conversations.firstIndex(where: { $0.id == id }) else { return 0 }
                let existingIDs = Set(conversations[index].messages.map(\.id))
                let fresh = page.messages.filter { !existingIDs.contains($0.id) }
                if !fresh.isEmpty {
                    insights.didPrepend(fresh, to: id)
                    conversations[index].messages.insert(contentsOf: fresh, at: 0)
                    noteConversationHistory(conversations[index], edited: true)
                }
                if let currentState = conversationWindows[id] {
                    let nextStart = page.firstSeq > Int64.min ? min(currentState.windowStartSeq, page.firstSeq) : currentState.windowStartSeq
                    conversationWindows[id] = ConversationWindowState(
                        windowStartSeq: nextStart,
                        hasOlder: page.hasOlder,
                        totalNodeCount: max(currentState.totalNodeCount, conversations[index].messages.count)
                    )
                }
                return fresh.count
            } catch {
                recordError("加载更早消息失败，请重试。", owner: id)
                return 0
            }
        }
        olderConversationLoads[id] = task
        return await task.value
    }

    @discardableResult
    func ensureMessageLoaded(_ messageID: UUID, in id: UUID) async -> Bool {
        if let loadTask = conversationLoads[id] { await loadTask.value }
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return false }
        if conversations[index].messages.contains(where: { $0.id == messageID }) { return true }
        while branchMutationTasks[id] != nil || olderConversationLoads[id] != nil {
            if let replacement = branchMutationTasks[id] { await replacement.value }
            else if let page = olderConversationLoads[id] { _ = await page.value }
        }
        guard let currentIndex = conversations.firstIndex(where: { $0.id == id }) else { return false }
        if conversations[currentIndex].messages.contains(where: { $0.id == messageID }) { return true }
        guard let state = conversationWindows[id], state.hasOlder, state.windowStartSeq > Int64.min else { return false }
        loadingOlderConversationIDs.insert(id)
        let beforeSeq = state.windowStartSeq
        let task = Task<Int, Never> {
            defer {
                loadingOlderConversationIDs.remove(id)
                olderConversationLoads[id] = nil
            }
            do {
                let page = try await storage.loadOlderMessagesUntil(id, messageID: messageID, beforeSeq: beforeSeq)
                guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return 0 }
                let existingIDs = Set(conversations[idx].messages.map(\.id))
                let fresh = page.messages.filter { !existingIDs.contains($0.id) }
                if !fresh.isEmpty {
                    insights.didPrepend(fresh, to: id)
                    conversations[idx].messages.insert(contentsOf: fresh, at: 0)
                    noteConversationHistory(conversations[idx], edited: true)
                }
                if let currentState = conversationWindows[id] {
                    let nextStart = page.firstSeq > Int64.min ? min(currentState.windowStartSeq, page.firstSeq) : currentState.windowStartSeq
                    conversationWindows[id] = ConversationWindowState(
                        windowStartSeq: nextStart,
                        hasOlder: page.hasOlder,
                        totalNodeCount: max(currentState.totalNodeCount, conversations[idx].messages.count)
                    )
                }
                return fresh.count
            } catch {
                return 0
            }
        }
        olderConversationLoads[id] = task
        _ = await task.value
        return conversations.first(where: { $0.id == id })?.messages.contains(where: { $0.id == messageID }) == true
    }

    var normalizedSearch: String { searchText.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    func retrySearch() { scheduleSearch() }

    func scheduleSearch() {
        searchTask?.cancel()
        searchToken = UUID()
        let token = searchToken
        let query = normalizedSearch
        storedSearchResults = []
        searchErrorMessage = nil
        isSearching = !query.isEmpty
        refreshSidebar()
        guard !query.isEmpty else { searchTask = nil; return }
        searchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(180))
                var results = try await storage.search(query)
                guard searchToken == token else { return }
                // Storage returns only the newest hit per conversation. A pending edit can mask an older hit.
                for index in results.indices {
                    let owner = results[index].conversationID
                    guard let match = results[index].messageID, hasOlderMessages(for: owner),
                          var live = conversations.first(where: { $0.id == owner }),
                          live.messages.contains(where: { $0.id == match }),
                          DesktopConversationPresentation.search([live], query: query).isEmpty else { continue }
                    live.messages = try await unloadedHistoryPrefix(for: owner)
                    guard searchToken == token else { return }
                    if let earlier = DesktopConversationPresentation.search([live], query: query).first {
                        results[index] = earlier
                    }
                }
                storedSearchResults = results
            } catch is CancellationError { return }
            catch {
                guard searchToken == token else { return }
                searchErrorMessage = "搜索失败，请重试或检查会话文件权限。"
            }
            guard searchToken == token else { return }
            isSearching = false
            refreshSidebar()
        }
    }

    func waitUntilSearchComplete() async { await searchTask?.value }

    func refreshSidebar() {
        let botIDs = specialistBotConversationIDs.union(externalConversationIDs).union(archivedConversationIDs).union(executionRecordIDs)
        let regularSummaries = summaries.filter { !botIDs.contains($0.id) }
        let query = normalizedSearch
        if query.isEmpty { sidebarResults = regularSummaries.map(\.presentation); return }
        let regularConversations = conversations.filter { !botIDs.contains($0.id) }
        let loaded = Dictionary(uniqueKeysWithValues: regularConversations.map { ($0.id, $0) })
        let metadata = Dictionary(uniqueKeysWithValues: regularSummaries.map { ($0.id, $0) })
        let titleMatches = regularSummaries.compactMap { $0.titleMatch(query) }
        let titleIDs = Set(titleMatches.map(\.conversationID))
        let current = DesktopConversationPresentation.search(regularConversations, query: query).filter { !titleIDs.contains($0.conversationID) }
        let currentIDs = Set(current.map(\.conversationID))
        let stored = storedSearchResults.compactMap { result -> DesktopConversationSearchResult? in
            guard !currentIDs.contains(result.conversationID), !titleIDs.contains(result.conversationID),
                  result.kind == .message, let messageID = result.messageID,
                  let summary = metadata[result.conversationID] else { return nil }
            if let live = loaded[result.conversationID] {
                guard hasOlderMessages(for: live.id), !live.messages.contains(where: { $0.id == messageID }) else { return nil }
            }
            return DesktopConversationSearchResult(conversationID: summary.id, title: summary.title,
                messageID: result.messageID, snippet: result.snippet, matchRange: result.matchRange,
                kind: .message, updatedAt: summary.updatedAt, messageCount: summary.messageCount, isPinned: summary.isPinned)
        }
        sidebarResults = Array((titleMatches + current + stored).sorted {
            if $0.kind != $1.kind { return $0.kind == .title }
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt.timeIntervalSince($1.updatedAt) > 0 }
            return $0.conversationID.uuidString < $1.conversationID.uuidString
        }.prefix(200))
    }

    func updateSummary(_ conversation: DesktopConversation) {
        var value = DesktopConversationSummary(conversation)
        if let total = conversationWindows[conversation.id]?.totalNodeCount {
            value.messageCount = max(value.messageCount, total)
        }
        if let index = summaries.firstIndex(where: { $0.id == value.id }) {
            guard summaries[index] != value else {
                if !normalizedSearch.isEmpty { refreshSidebar() }
                return
            }
            summaries[index] = value
        }
        else { summaries.append(value) }
        summaries = DesktopConversationSummary.ordered(summaries)
        refreshSidebar()
    }

    func insertLoadedConversation(_ value: DesktopConversation, atFront: Bool = false) {
        if atFront { conversations.insert(value, at: 0) }
        else { conversations.append(value) }
        if !loadedConversationIDs.contains(value.id) { loadedConversationIDs.insert(value.id) }
        touchLoadedConversation(value.id)
        noteConversationHistory(value, edited: true)
    }

    func removeLoadedConversation(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        if loadedConversationIDs.contains(id) { loadedConversationIDs.remove(id) }
        if nonEmptyConversationIDs.contains(id) { nonEmptyConversationIDs.remove(id) }
        contextHistoryVersions[id] = nil
        contextMessageCounts[id] = nil
        if contextPresentationCache?.0.owner == id { contextPresentationCache = nil }
        recentLoadedConversations.removeAll { $0 == id }
        lastStreamingCheckpoints[id] = nil
        conversationWindows[id] = nil
        loadingOlderConversationIDs.remove(id)
        olderConversationLoads[id]?.cancel()
        olderConversationLoads[id] = nil
    }

    private func touchLoadedConversation(_ id: UUID) {
        guard evictsLoadedConversations, recentLoadedConversations.last != id else { return }
        recentLoadedConversations.removeAll { $0 == id }
        recentLoadedConversations.append(id)
    }

    func evictInactiveConversations(keepingRecent count: Int = 5) {
        guard evictsLoadedConversations, !isLoading, !isManagingBackup else { return }
        let recent = Set(recentLoadedConversations.suffix(count))
        for id in recentLoadedConversations where id != selectedID && !recent.contains(id) {
            guard durableConversationIDs.contains(id), voiceCall.callOwnerID != id, !generatingConversationIDs.contains(id),
                  !hasBackgroundWriter(id), !mutatingBranchConversationIDs.contains(id),
                  !loadingConversationIDs.contains(id), !insights.activeOwners.contains(id),
                  pendingConversationWrites[id] == nil,
                  !unsavedConversationIDs.contains(id), !unsavedMetadataIDs.contains(id),
                  drafts[id]?.isEmpty != false, attachments[id]?.isEmpty != false,
                  !attachmentTasks.values.contains(where: { $0.owner == id }),
                  !instructionQueue.contains(where: { $0.conversationID == id }),
                  imageGeneration.ownerID != id, pendingReplyDrafts[id] == nil else { continue }
            removeLoadedConversation(id)
            insights.unloadedPrefixIDs[id] = nil
            durableConversationIDs.remove(id)
        }
    }

    func noteConversationHistory(_ value: DesktopConversation, edited: Bool = false) {
        let count = value.messages.count
        let nonEmpty = count > 0
        if nonEmpty != nonEmptyConversationIDs.contains(value.id) {
            if nonEmpty { nonEmptyConversationIDs.insert(value.id) }
            else { nonEmptyConversationIDs.remove(value.id) }
        }
        guard edited || contextMessageCounts[value.id] != count else { return }
        contextMessageCounts[value.id] = count
        contextHistoryVersions[value.id, default: 0] &+= 1
    }

    var canStartNewTopic: Bool {
        guard !isLoading, !isManagingBackup, !isStorageReadOnlyLegacyFallback, activeSurface == .chat,
              !cloudDialoguePresented, !voiceCall.isActive, let conversation = selectedConversation,
              isChatDestination(conversation.id), !chatSyncBusy(conversation.id),
              !insights.activeOwners.contains(conversation.id),
              !instructionQueue.contains(where: { $0.conversationID == conversation.id }),
              let tail = conversation.messages.last(where: { !$0.isHiddenFromTimeline }) else { return false }
        let ends = insights.topicEnds(conversation.id)
        return !ends.contains(tail.id) && ends.isDisjoint(with: tail.variantIDs)
    }

    func startNewTopic() {
        guard canStartNewTopic, let owner = selectedID, let tail = selectedConversation?.messages.last else { return }
        let visible = selectedConversation?.messages.last { !$0.isHiddenFromTimeline }
        insights.clearCompaction(owner, startingTopicAfter: tail, visibleID: visible?.id)
        if let dividerTarget = visible?.rowIdentity ?? tail.rowIdentity as UUID? {
            bubbleArrivals.insert(.topicDivider(owner, dividerTarget))
        }
        pendingReplyDrafts[owner] = nil
        pendingAutoGreetByConversation[owner] = nil
        DesktopContinuityContextRecord.remove(for: owner, defaults: cloudSelf?.defaults ?? .standard)
    }

    func createConversation() {
        guard allowConversationWrite() else { return }
        guard !isLoading else { return }
        if let existing = resolvedMainConversationID {
            select(existing)
            return
        }
        let wasViewingBot = isViewingSpecialistBot
        saveDraft()
        let conversation = DesktopConversation()
        insertLoadedConversation(conversation, atFront: true)
        selectedID = conversation.id
        primaryConversationID = conversation.id
        activeSurface = .chat
        specialistBots.setActiveViewedConversation(nil)
        if wasViewingBot { cloudDialoguePresented = preferredMainHost == .cloud }
        reloadFiles()
        draft = ""
        pendingAttachments = []
        errorMessage = nil
        persist(conversation)
    }

    func openConversationRecord(_ id: UUID) {
        if isChatDestination(id) {
            select(id)
        } else if !externalConversationIDs.contains(id) {
            recordPreview = summaries.first { $0.id == id }
        }
    }

    // Low-level selection for a known owner. User-facing links resolve via openConversationRecord.
    func select(_ id: UUID) {
        guard summaries.contains(where: { $0.id == id }) || conversations.contains(where: { $0.id == id }) else { return }
        touchLoadedConversation(id)
        defer { evictInactiveConversations() }
        let wasViewingBot = isViewingSpecialistBot
        let isBot = specialistBots.find(conversationID: id) != nil
        if isBot {
            if cloudDialoguePresented { cloudDialoguePresented = false }
        } else if wasViewingBot { cloudDialoguePresented = preferredMainHost == .cloud }
        if selectedID != id {
            saveDraft()
            selectedID = id
            draft = drafts[id] ?? ""
            pendingAttachments = attachments[id] ?? []
            errorMessage = conversationErrors[id] ?? (isStorageReadOnlyLegacyFallback ? Self.readOnlyMessage : nil)
            reloadFiles()
            let title = specialistBots.find(conversationID: id)?.name
                ?? summaries.first(where: { $0.id == id })?.title ?? "对话"
            plugins.broadcastHostEvent("conversation:changed", payload: [
                "conversationId": id.uuidString,
                "title": title
            ])
        }
        if activeSurface == .chat {
            specialistBots.setActiveViewedConversation(isBot ? id : nil)
        } else {
            activeSurface = .chat
        }
        insights.load(id)
        refreshIntelligentUIReceipts(for: id)
        loadConversation(id)
    }

    func saveDraft() {
        guard let selectedID else { return }
        drafts[selectedID] = draft
        attachments[selectedID] = pendingAttachments
    }

    @discardableResult
    func retry() -> Task<Void, Never>? {
        guard let last = selectedConversation?.messages.last, last.role == .assistant,
              last.state == .failed || last.state == .cancelled else { return nil }
        return regenerate(last.id)
    }

    @discardableResult
    func regenerate(_ messageID: UUID) -> Task<Void, Never>? {
        guard let conversation = selectedConversation,
              let index = conversation.messages.firstIndex(where: { $0.id == messageID }),
              conversation.messages[index].role == .assistant else { return nil }
        guard let user = conversation.messages.prefix(index).last(where: { $0.role == .user }) else {
            recordError("这条回复之前没有用户消息，无法重新生成。", owner: conversation.id); return nil
        }
        do {
            let request = try requestConfiguration(submission: user.mediaForValidation, chatText: user.text)
            return mutateBranch(messageID: messageID, request: request) { conversation, windowStartSeq, responseID in
                try await self.storage.regenerateInWindow(conversation, windowStartSeq: windowStartSeq, messageID: messageID, responseID: responseID)
            }
        } catch { recordError(error.localizedDescription, owner: selectedID); return nil }
    }

    @discardableResult
    func editAndResend(_ messageID: UUID, text: String,
        completion: (@MainActor (Bool) -> Void)? = nil) -> Task<Void, Never>? {
        guard let message = selectedConversation?.messages.first(where: { $0.id == messageID }), message.canEdit else {
            completion?(false); return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recordError("消息内容不能为空。", owner: selectedID); completion?(false); return nil
        }
        do {
            let request = try requestConfiguration(submission: message.mediaForValidation, chatText: text)
            return mutateBranch(messageID: messageID, request: request, completion: completion) { conversation, windowStartSeq, responseID in
                try await self.storage.editMessageInWindow(conversation, windowStartSeq: windowStartSeq, messageID: messageID,
                    textPartIndex: message.editableTextPartIndex ?? 0, text: text, responseID: responseID)
            }
        } catch { recordError(error.localizedDescription, owner: selectedID); completion?(false); return nil }
    }

    @discardableResult
    func deleteMessage(_ messageID: UUID) -> Task<Void, Never>? {
        guard let ownerConvID = selectedID,
              let deleted = selectedConversation?.messages.first(where: { $0.id == messageID }) else { return nil }
        let deletedRef = deleted.resolvedOrigin(in: ownerConvID)
        return mutateBranch(messageID: messageID) { conversation, windowStartSeq, _ in
            var window = try await self.storage.deleteMessageInWindow(conversation, windowStartSeq: windowStartSeq, messageID: messageID)
            var touched = false
            for idx in window.conversation.messages.indices {
                if let ref = window.conversation.messages[idx].replyTo,
                   ref.originRef == deletedRef {
                    window.conversation.messages[idx].replyTo = DesktopReplyTo(
                        conversationId: ref.conversationId,
                        originLedgerId: ref.originLedgerId,
                        eventId: ref.eventId,
                        role: ref.role,
                        preview: "",
                        unavailable: true
                    )
                    touched = true
                }
            }
            if touched {
                window = try await self.storage.saveWindow(window.conversation, windowStartSeq: window.windowStartSeq)
            }
            if self.pendingReplyDrafts[ownerConvID]?.originRef == deletedRef {
                self.pendingReplyDrafts[ownerConvID] = nil
            }
            return window
        }
    }

    // MARK: - M3 Daily Quote Reply & Bubble Reactions

    func startReply(to message: DesktopMessage, in conversationID: UUID) {
        guard message.role == .user || message.role == .assistant else { return }
        let ref = message.resolvedOrigin(in: conversationID)
        pendingReplyDrafts[conversationID] = DesktopReplyTo(
            conversationId: ref.conversationId,
            originLedgerId: ref.originLedgerId,
            eventId: ref.eventId,
            role: message.role == .user ? "user" : "assistant",
            preview: DesktopReplyTo.sanitizedPreview(from: message.voiceHistoryMessage.text)
        )
    }

    func cancelReplyDraft(for conversationID: UUID? = nil) {
        guard let id = conversationID ?? selectedID else { return }
        pendingReplyDrafts[id] = nil
    }

    func toggleUserReaction(emoji: String, on messageID: UUID, in conversationID: UUID) {
        guard allowConversationWrite() else { return }
        guard DesktopMessageReactionConstants.proactiveWhitelist.contains(emoji) else { return }
        guard let convIndex = conversations.firstIndex(where: { $0.id == conversationID }),
              let msgIndex = conversations[convIndex].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let message = conversations[convIndex].messages[msgIndex]
        let target = message.resolvedOrigin(in: conversationID)
        let current = message.reactions[DesktopMessageReactionConstants.actorUser]
        let nextEmoji: String? = (current?.emoji == emoji) ? nil : emoji
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        guard target.isLocalLedger else {
            recordError("请在原网关的云端对话中回应这条消息。", owner: conversationID)
            return
        }
        let nextSeq = max(current?.seq ?? 0, reactionLedger.currentSeq(for: target)) + 1
        let applied = reactionLedger.apply(
            reactionEventId: nil,
            target: target,
            actor: DesktopMessageReactionConstants.actorUser,
            emoji: nextEmoji,
            seq: nextSeq,
            updatedAtMs: nowMs,
            sourceLedgerId: target.originLedgerId
        )
        if applied {
            conversations[convIndex].messages[msgIndex].originRef = target
            conversations[convIndex].messages[msgIndex].reactions["user"] = reactionLedger.reactions(for: target)["user"]
            animatedReactionSequences[target.canonicalKey, default: [:]][DesktopMessageReactionConstants.actorUser] =
                nextEmoji == nil ? nil : nextSeq
            persist(conversations[convIndex])
        }
    }

    @discardableResult
    func selectVariant(_ messageID: UUID, index: Int) -> Task<Void, Never>? {
        guard let message = selectedConversation?.messages.first(where: { $0.id == messageID }),
              message.variantIDs.indices.contains(index), message.variantIDs[index] != message.id else { return nil }
        let variantID = message.variantIDs[index]
        return mutateBranch(messageID: messageID) { conversation, windowStartSeq, _ in
            try await self.storage.selectVariantInWindow(conversation, windowStartSeq: windowStartSeq, messageID: messageID, variantID: variantID)
        }
    }

    func mutateBranch(messageID: UUID, request: (DesktopProviderConfiguration, String)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil,
        action: @escaping @MainActor (DesktopConversation, Int64, UUID) async throws -> DesktopConversationWindow) -> Task<Void, Never>? {
        guard allowConversationWrite(), !isLoading, !isSelectedConversationGenerating, !isSelectedConversationMutatingBranch,
              !isManagingBackup, let owner = selectedID, !hasBackgroundWriter(owner),
              selectedConversation?.messages.contains(where: { $0.id == messageID }) == true else {
            completion?(false); return nil
        }
        mutatingBranchConversationIDs.insert(owner)
        branchGenerationCancelled.remove(owner)
        let precedingWrites = persistence
        let responseID = UUID()
        let task = Task {
            var committed = false
            defer {
                mutatingBranchConversationIDs.remove(owner)
                branchGenerationCancelled.remove(owner)
                branchMutationTasks[owner] = nil
                drainNextBotDispatch(for: owner)
                scheduleReturnResultFlushIfIdle(for: owner)
                completion?(committed)
            }
            await precedingWrites?.value
            _ = await olderConversationLoads[owner]?.value
            do {
                guard !unsavedConversationIDs.contains(owner), !unsavedMetadataIDs.contains(owner) else {
                    throw DesktopRuntimeError.message("会话尚未保存成功，请导出备份并检查磁盘后重试。")
                }
                guard let original = conversations.first(where: { $0.id == owner }) else { return }
                let savedWindow = try await action(original, windowStartSeq(for: owner), responseID)
                let saved = savedWindow.conversation
                applySavedWindow(savedWindow, for: owner)
                guard let index = conversations.firstIndex(where: { $0.id == owner }) else { return }
                conversations[index].messages = saved.messages
                if let canonical = saved.canonicalJSON { conversations[index].canonicalJSON = canonical }
                conversations[index].updatedAt = saved.updatedAt
                noteConversationHistory(conversations[index], edited: true)
                updateSummary(conversations[index])
                refreshIntelligentUIReceipts(for: owner)
                if !unsavedConversationIDs.contains(owner), !unsavedMetadataIDs.contains(owner) {
                    conversationErrors[owner] = nil
                    if selectedID == owner { errorMessage = nil }
                }
                committed = true
                if let request {
                    if let cloudSelf, cloudSelf.cloudChatSyncEnabled {
                        let oldIDs = Set(original.messages.map(\.id))
                        cloudSelf.chatSync.enqueue(saved.messages.filter { $0.role == .user && !oldIDs.contains($0.id) },
                                                   owner: owner, store: cloudSelf)
                    }
                    if branchGenerationCancelled.contains(owner) {
                        conversations[index].messages[conversations[index].messages.count - 1].state = .cancelled
                        persist(conversations[index])
                    } else {
                        startGeneration(conversationID: owner, configuration: request.0, apiKey: request.1,
                            preparedResponseID: responseID)
                        if let previous = original.messages.first(where: { $0.id == messageID && $0.role == .assistant }),
                           let active = activeTasks.values.first(where: { $0.initialAssistantID == responseID }) {
                            active.run.previousAssistant = previous
                        }
                    }
                }
            } catch { recordError("消息更改未保存，原分支已保留。\(error.localizedDescription)", owner: owner) }
        }
        branchMutationTasks[owner] = task
        return task
    }

    func requestConfiguration(_ auxiliary: DesktopAuxiliaryModelTask? = nil,
        conversationID: UUID? = nil, submission: [DesktopMessageAttachment]? = nil,
        chatText: String? = nil) throws -> (DesktopProviderConfiguration, String) {
        let (config, userText) = try resolveRequestConfiguration(
            auxiliary, conversationID: conversationID, submission: submission, chatText: chatText
        )
        return try validatedRequest(config, chatText: userText)
    }

    func requestConfigurationWithoutCredential(_ auxiliary: DesktopAuxiliaryModelTask? = nil,
        conversationID: UUID? = nil, submission: [DesktopMessageAttachment]? = nil,
        chatText: String? = nil) throws -> DesktopProviderConfiguration {
        let (config, userText) = try resolveRequestConfiguration(
            auxiliary, conversationID: conversationID, submission: submission, chatText: chatText
        )
        return try validatedConfigurationWithoutCredential(config, chatText: userText)
    }

    private func resolveRequestConfiguration(_ auxiliary: DesktopAuxiliaryModelTask? = nil,
        conversationID: UUID? = nil, submission: [DesktopMessageAttachment]? = nil,
        chatText: String? = nil) throws -> (DesktopProviderConfiguration, String?) {
        guard !isStorageReadOnlyLegacyFallback else { throw DesktopRuntimeError.message(Self.readOnlyMessage) }
        let configuration: DesktopProviderConfiguration?
        var userText: String?
        if let auxiliary {
            configuration = settings.configuration(for: auxiliary)
            if auxiliary == .voice { userText = chatText }
        } else {
            let owner = conversationID ?? selectedID
            // A branch or a queued request owns its attachments independently of the live draft.
            let media = submission ?? (owner == selectedID ? pendingAttachments.map(DesktopMessageAttachment.init) : [])
            if media.isEmpty { userText = chatText }
            let hasImages = media.contains { $0.kind == .image }
                || (!media.contains { $0.kind == .video || $0.kind == .audio }
                    && conversations.first(where: { $0.id == owner }).map {
                        insights.currentTopic($0.messages, owner: $0.id).contains { !$0.images.isEmpty }
                    } == true)
            if let modelID = specialistBots.find(conversationID: owner)?.modelID {
                guard let selected = settings.configuration(forModelID: modelID) else {
                    throw DesktopRuntimeError.message("专职 Bot 的模型不可用。")
                }
                configuration = selected
            } else {
                // An enabled Agent can address preserved videos by ID even on a text-only model.
                var direct = media
                #if !AMBER_MAC_PREVIEW && canImport(Shared)
                if agentProvider != nil && agentTasks.toolsEnabled,
                   let selected = settings.selectedProvider, selected.selectedModel?.supportsToolCall != false {
                    direct.removeAll { item in
                        item.localPath != nil && ((item.kind == .video && !DesktopAuxiliaryRouting.canSendVideoDirectly(selected))
                            || (item.kind == .audio && !DesktopAuxiliaryRouting.canSendAudioDirectly(selected)))
                    }
                }
                #endif
                configuration = try DesktopAuxiliaryRouting.chatConfiguration(
                    settings: settings, hasImages: hasImages, pendingMedia: direct)
            }
        }
        guard let config = configuration else { throw DesktopRuntimeError.message("请先在设置中添加并选择服务商。") }
        return (config, userText)
    }

    func validatedConfigurationWithoutCredential(_ config: DesktopProviderConfiguration, chatText: String? = nil) throws -> DesktopProviderConfiguration {
        if !config.usesMagpie { try DesktopSettings.validateEndpoint(config.baseURL) }
        guard !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopRuntimeError.message("请先在服务商设置中填写 Model ID。")
        }
        var resolved = config
        if let model = resolved.selectedModel,
           let index = resolved.models.firstIndex(where: { $0.id == model.id }) {
            resolved.models[index].applyMediaDefaults()
            let supported = DesktopThinkingPolicy.supportedLevels(for: model, provider: resolved)
            if model.reasoning == .auto, supported.contains(.auto), let chatText,
               let level = ChatTurnGuidance.automaticLevel(for: chatText, supported: supported, name: { $0.rawValue }) {
                resolved.models[index].reasoning = level
            } else {
                resolved.models[index].reasoning = DesktopThinkingPolicy.coercedLevel(model.reasoning, supported: supported, modelID: model.modelID)
            }
        }
        return resolved
    }

    func validatedRequest(_ config: DesktopProviderConfiguration, chatText: String? = nil) throws -> (DesktopProviderConfiguration, String) {
        let resolved = try validatedConfigurationWithoutCredential(config, chatText: chatText)
        let key = try settings.apiKey(for: config.id)
        try DesktopKMPProvider.validateLoadedAPIKey(key, for: config)
        return (resolved, key)
    }

    @discardableResult
    func generateTitle(_ id: UUID) -> Task<Void, Never>? {
        guard !isManagingBackup, !mutatingBranchConversationIDs.contains(id), !generatingConversationIDs.contains(id) else {
            recordError("请先结束这条会话的生成或保存，再生成标题。", owner: id); return nil
        }
        guard let conversation = conversations.first(where: { $0.id == id }), !conversation.messages.isEmpty else {
            recordError("请先打开有消息的会话，再生成标题。", owner: nil); return nil
        }
        do {
            let request = try requestConfiguration(.title)
            if let previous = titles.errors[id], conversationErrors[id] == previous {
                conversationErrors[id] = nil
                if selectedID == id, errorMessage == previous { errorMessage = nil }
            }
            var topic = conversation
            topic.messages = insights.currentTopic(conversation.messages, owner: id)
            guard !topic.messages.isEmpty else {
                recordError("请先在新话题中发送消息。", owner: id)
                return nil
            }
            let task = titles.generate(conversation: topic, configuration: request.0, apiKey: request.1, provider: provider) { [weak self] title in
                guard let self, !isManagingBackup, let current = conversations.first(where: { $0.id == id }),
                      current.title == conversation.title,
                      insights.currentTopic(current.messages, owner: id).map(\.id) == topic.messages.map(\.id),
                      current.messages.map(\.id) == conversation.messages.map(\.id),
                      current.messages.map(\.text) == conversation.messages.map(\.text) else { return false }
                rename(id, title: title)
                return true
            }
            return Task { [weak self] in
                await task?.value
                if let error = self?.titles.errors[id] { self?.recordError(error, owner: id) }
            }
        } catch { recordError(error.localizedDescription, owner: id); return nil }
    }

    func requestInsight(_ kind: DesktopInsightKind) {
        guard !isLoading, !isSelectedConversationGenerating, !isSelectedConversationMutatingBranch,
              !isManagingBackup, let conversation = selectedConversation else { return }
        do {
            let task: DesktopAuxiliaryModelTask = kind == .compact ? .compaction : kind == .recap ? .recap : .suggestions
            let request = try requestConfiguration(task)
            let owner = conversation.id
            insights.generate(kind, conversation: conversation, configuration: request.0, apiKey: request.1,
                provider: provider, isCurrent: { [weak self] ids in
                    self?.conversations.first(where: { $0.id == owner })?.messages.map(\.id) == ids
                })
        } catch { recordError(error.localizedDescription, owner: conversation.id) }
    }

    /// Active prompt renderer version for this workspace (defaults to `.v2`, switchable back to `.v1`
    /// purely in-memory with zero disk writes, `SOUL.md` mirror mutations, `UserDefaults` writes, or remote `PUT /v2/soul`).
    var promptRendererVersion: DesktopPromptRendererVersion {
        get { agentSoul.promptRendererVersion }
        set { agentSoul.promptRendererVersion = newValue }
    }

    /// Enabled capability domains advertised inside Layer 4A `<operating-guide>` for the main session.
    /// Strictly filtered by current session permissions so disabled capabilities are never advertised.
    func enabledCapabilityDomains(
        toolsEnabled: Bool, subagentsEnabled: Bool, schedulingAllowed: Bool,
        interactiveToolsAllowed: Bool
    ) -> [String] {
        var domains: [String] = []
        if toolsEnabled {
            domains.append("工作区")
            if plugins.isCoreEnabled(.knowledge) {
                domains.append("记忆与技能")
            }
            if schedulingAllowed && scheduler != nil && plugins.isCoreEnabled(.taskBoard) {
                domains.append("定时任务")
            }
            if interactiveToolsAllowed && cloudSelf?.connection != nil {
                domains.append("跨端")
                domains.append("健康")
            }
            if plugins.isCoreEnabled(.imageGeneration) {
                domains.append("媒体")
            }
            if !plugins.activeToolDeclarations.isEmpty {
                domains.append("扩展插件")
            }
        }
        if interactiveToolsAllowed {
            domains.append("语音")
        }
        if subagentsEnabled && plugins.isCoreEnabled(.collaborations) {
            domains.append("后台并发")
        }
        if settings.intelligentUIEnabled {
            domains.append("智能交互卡")
        }
        return domains
    }

    /// Folds Layer 5 transient dynamic blocks as leading independent text parts into an outbound copy of
    /// a real `.user` message (before user original text and attachments), preserving `id`, `text`, `parts`,
    /// `canonicalJSON` attachments, and media arrays without mutating stored conversation history.
    static func foldingDynamicLeadingParts(
        _ leadingParts: [String],
        into message: DesktopMessage
    ) throws -> DesktopMessage {
        let nonEmpty = leadingParts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return message }
        var target = message
        let originalText = target.text
        // Some providers concatenate text parts without separators.
        let wireParts = nonEmpty.map { $0 + "\n\n" }

        let existingParts: [DesktopMessageContentPart]
        if !target.parts.isEmpty {
            existingParts = target.parts
        } else {
            var materialized: [DesktopMessageContentPart] = []
            if !target.reasoning.isEmpty {
                materialized.append(.reasoning(target.reasoning))
            }
            if !originalText.isEmpty {
                materialized.append(.text(originalText))
            }
            materialized.append(contentsOf: target.images.map { .image($0) })
            materialized.append(contentsOf: target.videos.map { .video($0) })
            materialized.append(contentsOf: target.audios.map { .audio($0) })
            existingParts = materialized
        }
        target.parts = wireParts.map { .text($0) } + existingParts

        if let canonical = target.canonicalJSON {
            guard var document = try JSONSerialization.jsonObject(with: Data(canonical.utf8)) as? [String: Any],
                  var canonicalParts = document["parts"] as? [[String: Any]] else {
                throw DesktopRuntimeError.message("无法读取用户消息的规范内容。")
            }
            let prepended: [[String: Any]] = wireParts.map { ["type": "text", "text": $0] }
            canonicalParts.insert(contentsOf: prepended, at: 0)
            document["parts"] = canonicalParts
            target.canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        }

        target.text = (nonEmpty + (originalText.isEmpty ? [] : [originalText])).joined(separator: "\n\n")
        // Clear any stale pre-fold token cache on the outbound copy so budget checks reflect folded parts.
        target.estimatedTokens = nil
        return target
    }

    func memoryAgentId(_ owner: UUID) -> String {
        specialistBots.find(conversationID: owner).map { "bot:" + $0.id } ?? "global"
    }

    /// History as the model sees it: compaction applied, a turn-invariant system prefix, dynamic context
    /// folded into the triggering user turn (v2) or legacy v1 format, then a deterministic budget fit.
    func requestMessages(_ history: [DesktopMessage], conversationID: UUID, historyIsCurrentTopic: Bool = false,
                                 configuration: DesktopProviderConfiguration,
                                 continuityContext: String = "",
                                 roundtripSystemPrompt: String = "",
                                 transientUserPrompt: String = "",
                                 generativeUiRetryPrompt: String = "",
                                 toolsEnabled: Bool? = nil,
                                 subagentsEnabled: Bool? = nil,
                                 schedulingAllowed: Bool = true,
                                 interactiveToolsAllowed: Bool? = nil,
                                 genUIPolicy: DesktopGenUIRunPolicy = .disabled,
                                 hostImmediateAckEnabled: Bool = false,
                                 now: Date = Date(),
                                 timeZone: TimeZone = .current,
                                 rendererVersion: DesktopPromptRendererVersion? = nil,
                                 activeProceduralRules: [DesktopProceduralRule]? = nil) throws -> [DesktopMessage] {
        let history = (historyIsCurrentTopic ? history : insights.currentTopic(history, owner: conversationID)).map { $0.voiceHistoryMessage.chatContextMessage }
        let delivered = transientUserPrompt.isEmpty && specialistBots.loadFailure == nil
            && specialistBots.find(conversationID: conversationID) == nil
            ? cloudSelf?.storylinePage?.deliveredContext ?? "" : ""
        let interactive = (toolsEnabled ?? agentTasks.toolsEnabled) && interactiveToolsAllowed != false
            && configuration.selectedModel?.supportsToolCall != false
            && specialistBots.loadFailure == nil && specialistBots.find(conversationID: conversationID) == nil
        let localTurn = interactive && transientUserPrompt.isEmpty && roundtripSystemPrompt.isEmpty && generativeUiRetryPrompt.isEmpty
        let destinations = localTurn ? cloudSelf?.chatDestinations : nil
        let activeBackgroundNote = localTurn && conversationID == resolvedMainConversationID
            ? activeBackgroundTasksContext(for: conversationID)
            : ""
        let mainToolGuidance = interactive ? [
            cloudSelf?.connection == nil ? "" : "本机 " + ChatTurnGuidance.desktop + ChatTurnGuidance.routing,
            ChatTurnGuidance.maintenance
        ].filter { !$0.isEmpty }.joined(separator: "\n") : ""
        let continuityContext = [continuityContext, delivered, destinations ?? "", activeBackgroundNote]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let effectiveVersion = rendererVersion ?? promptRendererVersion
        let eventPrompt = transientUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        switch effectiveVersion {
        case .v1:
            let legacyHistory = eventPrompt.isEmpty ? history : history + [DesktopMessage(role: .user, text: eventPrompt)]
            return try requestMessagesV1(
                legacyHistory,
                conversationID: conversationID,
                configuration: configuration,
                continuityContext: continuityContext,
                mainToolGuidance: mainToolGuidance,
                roundtripSystemPrompt: roundtripSystemPrompt,
                generativeUiRetryPrompt: generativeUiRetryPrompt,
                genUIPolicy: genUIPolicy,
                now: now,
                timeZone: timeZone
            )
        case .v2:
            return try requestMessagesV2(
                history,
                conversationID: conversationID,
                configuration: configuration,
                continuityContext: continuityContext,
                mainToolGuidance: mainToolGuidance,
                roundtripSystemPrompt: roundtripSystemPrompt,
                eventPrompt: eventPrompt,
                generativeUiRetryPrompt: generativeUiRetryPrompt,
                toolsEnabled: toolsEnabled ?? agentTasks.toolsEnabled,
                subagentsEnabled: subagentsEnabled ?? agentTasks.subagentsEnabled,
                schedulingAllowed: schedulingAllowed,
                interactiveToolsAllowed: interactiveToolsAllowed ?? (toolsEnabled ?? agentTasks.toolsEnabled),
                genUIPolicy: genUIPolicy,
                hostImmediateAckEnabled: hostImmediateAckEnabled,
                now: now,
                timeZone: timeZone,
                activeProceduralRules: activeProceduralRules ?? cloudSelf?.rules ?? []
            )
        }
    }

    private func requestMessagesV2(_ history: [DesktopMessage], conversationID: UUID,
                                   configuration: DesktopProviderConfiguration,
                                   continuityContext: String,
                                   mainToolGuidance: String,
                                   roundtripSystemPrompt: String,
                                   eventPrompt: String,
                                   generativeUiRetryPrompt: String,
                                   toolsEnabled: Bool,
                                   subagentsEnabled: Bool,
                                   schedulingAllowed: Bool,
                                   interactiveToolsAllowed: Bool,
                                   genUIPolicy: DesktopGenUIRunPolicy,
                                   hostImmediateAckEnabled: Bool,
                                   now: Date,
                                   timeZone: TimeZone,
                                   activeProceduralRules: [DesktopProceduralRule]) throws -> [DesktopMessage] {
        let model = configuration.selectedModel
        let knowledgeEnabled = plugins.isCoreEnabled(.knowledge) && specialistBots.loadFailure == nil
        let nowMs = Int64((now.timeIntervalSince1970 * 1_000).rounded())
        let projection = insights.projectTopic(history, conversationID: conversationID,
            includeCheckpoint: genUIPolicy.scheduledCard?.template == nil)
        let preparedHistory = projection.messages.filter { !$0.isVoiceCallSummary }
        let triggeringIndex = eventPrompt.isEmpty ? preparedHistory.lastIndex(where: { $0.role == .user }) : nil
        let triggeringUser = triggeringIndex.map { preparedHistory[$0] }

        // Audience-isolated, query-independent, deterministically ID-sorted static Core Memory snapshot.
        let coreSnapshot = specialistBots.loadFailure == nil && specialistBots.find(conversationID: conversationID) == nil
            ? try knowledge.staticCoreMemorySnapshot(allowGlobalMemory: knowledgeEnabled, includeLocalOnly: true, now: nowMs,
                                                     maxChars: settings.residentBudget.value)
            : DesktopKnowledgeStore.StaticCoreMemorySnapshot(version: 0, recordIDs: [], prompt: "")

        let stableSystem: String
        var computedGenerativePlan: DesktopGenerativeUiPlan?
        if let specialistBot = specialistBots.find(conversationID: conversationID) {
            // Isolation before assembly: Specialist Bot inherits ONLY Layer 1 + its own instructions
            // (plus enabled skills / workspace folder).
            // Never inherits main `<agent-soul>`, main `settings.systemPrompt`, or main Layer 4A `<operating-guide>`.
            let botPrompt = DesktopSpecialistBotStore.buildSystemPrompt(
                for: specialistBot,
                version: .v2
            )
            let skillsCatalog = knowledgeEnabled ? try knowledge.enabledSkillsContext() : ""
            stableSystem = [
                botPrompt,
                coreSnapshot.prompt,
                skillsCatalog,
                workspaceContext(conversationID) ?? "",
                DesktopDeepSeekBoost.systemSuffix(enabled: boost.isEnabled(conversationID), configuration: configuration)
            ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        } else {
            // Layer 1: Immutable host core discipline
            let layer1 = DesktopSoulPromptV2Catalog.hostCoreDiscipline.trimmingCharacters(in: .newlines)
            // Layer 2: Active user procedural rules sorted stably by `id`
            let layer2 = DesktopSoulPromptV2Catalog.renderLayer2ProceduralRules(
                activeProceduralRules,
                conversationID: conversationID
            )
            // Layer 3: Pure `<agent-soul>` (dual-custom priority matrix) + static Core Memory data slot
            let layer3Persona = agentSoul.rolePersonaBlock(version: .v2, legacySystemPrompt: settings.systemPrompt)
            let layer3 = [layer3Persona, coreSnapshot.prompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
            // Layer 4A: Universal operating guide with permission-filtered capability domains
            let layer4A = DesktopSoulPromptV2Catalog.renderOperatingGuide(
                enabledCapabilityDomains: enabledCapabilityDomains(
                    toolsEnabled: toolsEnabled, subagentsEnabled: subagentsEnabled,
                    schedulingAllowed: schedulingAllowed, interactiveToolsAllowed: interactiveToolsAllowed
                ),
                hostImmediateAckEnabled: hostImmediateAckEnabled
            )
            // Layer 4B: Session-stable conditional capability modules (zero bloat in casual chat)
            var layer4BModules: [String] = mainToolGuidance.isEmpty ? [] : [mainToolGuidance]
            if subagentsEnabled && plugins.isCoreEnabled(.collaborations) {
                layer4BModules.append(DesktopSoulPromptV2Catalog.delegationModule.trimmingCharacters(in: .newlines))
            }
            if interactiveToolsAllowed {
                layer4BModules.append(DesktopSoulPromptV2Catalog.voiceBoundaryModule.trimmingCharacters(in: .newlines))
            }
            if toolsEnabled, let workspaceDirPrompt = workspaceContext(conversationID), !workspaceDirPrompt.isEmpty {
                layer4BModules.append(workspaceDirPrompt)
            }
            if toolsEnabled && knowledgeEnabled {
                let skillsCatalog = try knowledge.enabledSkillsContext()
                if !skillsCatalog.isEmpty {
                    layer4BModules.append(skillsCatalog)
                }
            }
            if toolsEnabled && interactiveToolsAllowed && !specialistBots.list().isEmpty {
                layer4BModules.append(DesktopBotCollaborationCoordinator.mainSessionGuidance)
            }
            let hasNativeUiTool = genUIPolicy.semanticGeneration
            var prefersNativeUI = false
            if genUIPolicy.scheduledCard == nil, settings.intelligentUIEnabled, !hasNativeUiTool, let triggeringIndex, let triggeringUser {
                let previousAssistant = preparedHistory[..<triggeringIndex].last(where: { $0.role == .assistant })
                if DesktopIntelligentUIRequestPolicy.needsCapabilityPrompt(user: triggeringUser, previousAssistant: previousAssistant) {
                    prefersNativeUI = true
                    layer4BModules.append(DesktopIntelligentUIRequestPolicy.systemPrompt(enabled: true))
                }
            }
            let generativePlan = DesktopGenerativeUiRequestPolicy.plan(
                enabled: settings.intelligentUIEnabled,
                messages: preparedHistory,
                model: model,
                hasImageGenTool: toolsEnabled && plugins.isCoreEnabled(.imageGeneration),
                prefersNativeUI: prefersNativeUI,
                hasNativeUiTool: hasNativeUiTool,
                hasLiveWidgetTool: genUIPolicy.liveWidgets,
                enableLiveWidgets: settings.genUILiveWidgetsEnabled
            )
            computedGenerativePlan = generativePlan
            if genUIPolicy.scheduledCard == nil, !generativePlan.basePrompt.isEmpty {
                layer4BModules.append(generativePlan.basePrompt)
            }
            let boostSuffix = DesktopDeepSeekBoost.systemSuffix(
                enabled: boost.isEnabled(conversationID),
                configuration: configuration
            )
            if !boostSuffix.isEmpty {
                layer4BModules.append(boostSuffix)
            }
            let layer4B = layer4BModules.joined(separator: "\n\n")
            stableSystem = [layer1, layer2, layer3, layer4A, layer4B]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }

        // Layer 5 dynamic envelope (computed BEFORE budget fitting so quotes and transient context
        // are always covered by the final window budget). Dynamic runtime states (`voiceCallPrompt`,
        // `roundtripSystemPrompt`) live here instead of mutating the stable system prefix.
        let timePart = settings.injectCurrentTimePerTurn ? DesktopCurrentTime.tag(now: now, timeZone: timeZone) : ""
        let voiceCallPart = VoiceCallRuntimeRegistry.shared.isActive(
            forConversationId: conversationID.uuidString.lowercased()
        ) ? VoiceCallPromptPolicy.spokenStylePrompt : ""
        let roundtripPart = roundtripSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let generativeRoutePart: String
        if genUIPolicy.scheduledCard == nil, let computedGenerativePlan, settings.intelligentUIEnabled {
            generativeRoutePart = computedGenerativePlan.routePrompt
        } else {
            generativeRoutePart = ""
        }
        let generativeRetryPart = generativeUiRetryPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let continuityPart = continuityContext.trimmingCharacters(in: .whitespacesAndNewlines)
        let recallPart = knowledgeEnabled && triggeringUser != nil
            ? try knowledge.requestMemoryContext(
                query: triggeringUser?.text ?? "", agentId: memoryAgentId(conversationID),
                excludingIDs: coreSnapshot.recordIDs,
                now: nowMs
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let quotePart: String
        if let replyTo = triggeringUser?.replyTo,
           !replyTo.unavailable,
           !replyTo.preview.isEmpty {
            let context = try DesktopJSON.encode(["role": replyTo.role, "preview": replyTo.preview])
            quotePart = replyTo.quoteContext(context)
        } else {
            quotePart = ""
        }

        let dynamicLeadingParts = [
            timePart,
            voiceCallPart,
            roundtripPart,
            generativeRoutePart,
            continuityPart,
            recallPart,
            quotePart
        ].filter { !$0.isEmpty }

        var messages = preparedHistory
        if let triggeringIndex {
            messages[triggeringIndex] = try Self.foldingDynamicLeadingParts(
                dynamicLeadingParts, into: messages[triggeringIndex]
            )
        } else {
            let eventParts = [voiceCallPart, roundtripPart, continuityPart, eventPrompt].filter { !$0.isEmpty }
            if !eventParts.isEmpty {
                if let last = messages.indices.last, messages[last].role == .user {
                    messages[last] = try Self.foldingDynamicLeadingParts(eventParts, into: messages[last])
                } else {
                    let event = DesktopMessage(role: .user, text: eventParts.joined(separator: "\n\n"),
                                               parts: eventParts.dropLast().map { .text($0 + "\n\n") }
                                                   + [.text(eventParts[eventParts.count - 1])])
                    if eventPrompt.isEmpty {
                        let insertIndex = messages.prefix(while: { $0.role == .system }).count
                        messages.insert(event, at: insertIndex)
                    } else {
                        messages.append(event)
                    }
                }
            }
        }
        if !stableSystem.isEmpty {
            messages.insert(DesktopMessage(role: .system, text: stableSystem), at: 0)
        }
        let fit = DesktopContextBudget.fitting(
            messages, model: model, extraText: generativeRetryPart, checkpointID: projection.checkpointID
        )
        messages = fit.messages
        if !generativeRetryPart.isEmpty {
            messages.append(DesktopMessage(role: .user, text: generativeRetryPart))
        }
        contextPrefixFingerprints[conversationID] = DesktopContextBudget.prefixFingerprint(messages)
        contextNotices[conversationID] = fit.trimmed
            ? "本轮已省略最早的 \(fit.droppedCount) 条消息以满足模型窗口；原消息仍完整保留在会话中。"
            : nil
        return messages
    }

    /// Compact Layer-5 hint listing live background tasks for the main conversation.
    /// Keeps default routing to normal chat and only delegates to background when the user explicitly targets one.
    private func activeBackgroundTasksContext(for conversationID: UUID) -> String {
        let live = agentTasks.records.filter {
            $0.background?.origin == conversationID && [.running, .waiting, .interrupted].contains($0.status)
        }
        guard !live.isEmpty else { return "" }
        let rows = live.prefix(8).map { task -> String in
            let stateLabel: String
            if task.background?.paused == true {
                stateLabel = "已暂停"
            } else if task.approval != nil {
                stateLabel = "等待确认"
            } else if task.status == .interrupted {
                stateLabel = "已中断"
            } else {
                stateLabel = "进行中"
            }
            return "- \(task.id.uuidString) · \(task.title)（\(stateLabel)）"
        }.joined(separator: "\n")
        return """
        [进行中的后台任务]
        \(rows)
        主会话新消息默认直接按普通聊天回答，不要主动送进后台；只有用户明确指向上述后台任务（如要求补充、查进度、暂停、恢复或停止）时，才调用 task_watch 对应操作并指定 taskID。
        """
    }

    private func requestMessagesV1(_ history: [DesktopMessage], conversationID: UUID,
                                   configuration: DesktopProviderConfiguration,
                                   continuityContext: String,
                                   mainToolGuidance: String,
                                   roundtripSystemPrompt: String,
                                   generativeUiRetryPrompt: String = "",
                                   genUIPolicy: DesktopGenUIRunPolicy,
                                   now: Date,
                                   timeZone: TimeZone) throws -> [DesktopMessage] {
        let model = configuration.selectedModel
        let knowledgeEnabled = plugins.isCoreEnabled(.knowledge)
        let residentTodoNotesGuidance = agentTasks.toolsEnabled
            ? [DesktopPersonalTodoTools.systemGuidance, DesktopLeaveNoteTool.systemGuidance].joined(separator: "\n\n")
            : ""
        let stableContext: String
        let legacyPrompt: String
        let mainSessionPrompts: [String]
        if let specialistBot = specialistBots.find(conversationID: conversationID) {
            let botPrompt = DesktopSpecialistBotStore.buildSystemPrompt(
                for: specialistBot,
                version: .v1
            )
            let skillsCatalog = knowledgeEnabled ? try knowledge.enabledSkillsContext() : ""
            stableContext = [botPrompt, skillsCatalog].filter { !$0.isEmpty }.joined(separator: "\n\n")
            legacyPrompt = ""
            mainSessionPrompts = []
        } else {
            let mainStable = knowledgeEnabled
                ? try knowledge.stableContext(version: .v1)
                : agentSoul.systemPromptContext(version: .v1)
            let botGuidance = agentTasks.toolsEnabled ? DesktopBotCollaborationCoordinator.mainSessionGuidance : ""
            stableContext = [mainStable, botGuidance, residentTodoNotesGuidance].filter { !$0.isEmpty }.joined(separator: "\n\n")
            legacyPrompt = settings.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let generativePlan = DesktopGenerativeUiRequestPolicy.plan(
                enabled: settings.intelligentUIEnabled,
                messages: history,
                model: model,
                hasImageGenTool: agentTasks.toolsEnabled && plugins.isCoreEnabled(.imageGeneration),
                hasNativeUiTool: genUIPolicy.semanticGeneration,
                hasLiveWidgetTool: genUIPolicy.liveWidgets,
                enableLiveWidgets: settings.genUILiveWidgetsEnabled
            )
            mainSessionPrompts = [
                mainToolGuidance,
                DesktopIntelligentUIRequestPolicy.systemPrompt(
                    enabled: genUIPolicy.scheduledCard == nil && settings.intelligentUIEnabled && !genUIPolicy.semanticGeneration
                ),
                genUIPolicy.scheduledCard == nil ? generativePlan.systemPrompt : "",
                DESKTOP_CONVERSATIONAL_PROGRESS_PROMPT,
                ASSISTANT_BUBBLE_SPLIT_PROMPT
            ]
        }
        let memoryContext = knowledgeEnabled && specialistBots.loadFailure == nil
            ? try knowledge.requestMemoryContext(query: history.last(where: { $0.role == .user })?.text ?? "", agentId: memoryAgentId(conversationID))
            : ""
        let voiceCallPrompt = VoiceCallRuntimeRegistry.shared.isActive(
            forConversationId: conversationID.uuidString.lowercased()
        ) ? VoiceCallPromptPolicy.spokenStylePrompt : ""
        let stableSystem = ([legacyPrompt, stableContext, workspaceContext(conversationID) ?? ""]
            + mainSessionPrompts
            + [voiceCallPrompt, roundtripSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
               DesktopDeepSeekBoost.systemSuffix(enabled: boost.isEnabled(conversationID), configuration: configuration)])
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        // The budget has to measure the whole request, but trimming may only touch turns: fit the history first
        // and pass the prefix and recall as overhead, so the system block can never be dropped.
        let timePrefix = settings.injectCurrentTimePerTurn ? DesktopCurrentTime.tag(now: now, timeZone: timeZone) + "\n\n" : ""
        let retryPrompt = generativeUiRetryPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let overhead = [stableSystem, memoryContext, continuityContext, timePrefix, retryPrompt]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        let projection = insights.projectTopic(history, conversationID: conversationID,
            includeCheckpoint: genUIPolicy.scheduledCard?.template == nil)
        let fit = DesktopContextBudget.fitting(projection.messages.filter { !$0.isVoiceCallSummary },
            model: model, extraText: overhead, checkpointID: projection.checkpointID)
        var messages = fit.messages
        if !stableSystem.isEmpty { messages.insert(DesktopMessage(role: .system, text: stableSystem), at: 0) }
        contextPrefixFingerprints[conversationID] = DesktopContextBudget.prefixFingerprint(messages)
        // Recalled memories and persistent cross-device continuity follow the newest user text as transient context:
        // the Claude path flattens every system message into the top-level system prompt, so a `.system` recall would
        // rewrite the turn-invariant prefix and read as a system rule. When no `.user` turn is present yet, still
        // inject `continuityContext` right after the system prefix so it is never dropped.
        if !continuityContext.isEmpty {
            if let lastUser = messages.lastIndex(where: { $0.role == .user }) {
                messages.insert(DesktopMessage(role: .user, text: continuityContext), at: lastUser)
            } else {
                let insertIndex = messages.first?.role == .system ? 1 : 0
                messages.insert(DesktopMessage(role: .user, text: continuityContext), at: insertIndex)
            }
        }
        if !memoryContext.isEmpty, let lastUser = messages.lastIndex(where: { $0.role == .user }) {
            messages.insert(DesktopMessage(role: .user, text: memoryContext), at: lastUser)
        }
        // Append authorized quote context at the tail of the triggering user turn as data (never in system prefix, §5.1).
        if let lastUser = messages.lastIndex(where: { $0.role == .user }),
           let replyTo = messages[lastUser].replyTo,
           !replyTo.unavailable,
           !replyTo.preview.isEmpty {
            let context = try DesktopJSON.encode(["role": replyTo.role, "preview": replyTo.preview])
            let suffix = "\n\n" + replyTo.quoteContext(context)
            messages[lastUser].text += suffix
            if let canonical = messages[lastUser].canonicalJSON {
                guard var document = try JSONSerialization.jsonObject(with: Data(canonical.utf8)) as? [String: Any],
                      var parts = document["parts"] as? [[String: Any]] else {
                    throw DesktopRuntimeError.message("无法读取引用消息的内容。")
                }
                parts.append(["type": "text", "text": suffix])
                document["parts"] = parts
                messages[lastUser].canonicalJSON = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
            } else if !messages[lastUser].parts.isEmpty {
                messages[lastUser].parts.append(.text(suffix))
            }
        }
        // Transiently prepend `<current_time>...</current_time>` to the trailing user message when enabled.
        // Never mutates stored conversation messages or the turn-invariant system prefix.
        messages = DesktopCurrentTime.inject(prefix: timePrefix, into: messages)
        if !retryPrompt.isEmpty {
            messages.append(DesktopMessage(role: .user, text: retryPrompt))
        }
        contextNotices[conversationID] = fit.trimmed
            ? "本轮已省略最早的 \(fit.droppedCount) 条消息以满足模型窗口；原消息仍完整保留在会话中。"
            : nil
        return messages
    }

}

/// Aligned with iOS `ChatGenerationRequestBuilder` (`conversationalProgress`):
/// natural single-sentence upfront acknowledgment before tool calls, milestone progress updates only on meaningful shifts,
/// and direct delivery in the final answer without robotic customer-service phrasing.
let DESKTOP_CONVERSATIONAL_PROGRESS_PROMPT = """
无需调用工具的闲聊、寒暄或可直接回答的问题，在同一轮直接自然作答，不要拆成“先应一声、再答一遍”的两段。凡是需要调用工具或多步处理的请求（如搜索、查网页、查日程、读写文件或记忆、执行命令、跨设备操作等），要调用工具时在同轮调用，绝不能在首轮静默只发 tool_calls：首轮发出 tool_calls 的同时，必须先输出简短自然的一句口语回应（严格控制在 1 句以内），按你当前的形象人设（Soul）性格与称呼（默认则以亲切利落的朋友口吻）顺手把事应下来；严禁复读用户原话，严禁“收到您的请求”“正在为您处理”“好的，我将为您……”等客服腔或汇报体。凡是需要调工具或展开说明的请求，必须在同一响应里立刻附带 tool_calls 或紧接输出完整内容，严禁只回一句“先去查/先去看看”就结束本轮。后续第 2 轮起的连续工具调用轮次：同一阶段内的常规工具调用直接静默发出 tool_calls（界面已有单行状态实时显示进度），不要每次调用工具或几字一句都冒泡刷屏；只有出现阶段变化、关键实际发现、方向调整、遇到阻塞或需要用户拍板决定等有意义节点时，才把同一阶段的说明聚合成完整意思自然输出一条中途进度正文。工具执行完毕给出最终答复时，在新一轮直接自然交付结果与正文，不要重复开场寒暄或再来一遍客套汇报；若刚通过 agent_soul_update 切换了角色设定，立即以新身份和口吻说话。只陈述真实进展，不要声称尚未完成的操作已完成。
"""
