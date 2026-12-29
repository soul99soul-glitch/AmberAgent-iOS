import os
@preconcurrency import Shared
import SwiftUI
import UIKit

/// A launch task can capture an inactive scene even when recovery finishes in the foreground.
/// Observe both transitions and leave headless launches to the background handler.
struct StartupBackgroundJobSweep: ViewModifier {
    let recoveryComplete: Bool
    let finalize: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var didFinalize = false

    func body(content: Content) -> some View {
        content.onChange(of: recoveryComplete && scenePhase == .active, initial: true) { _, ready in
            guard ready, !didFinalize else { return }
            didFinalize = true
            finalize()
        }
    }
}

@MainActor
final class CouncilChatViewModelHolder {
    private let factory: @MainActor () -> CouncilChatViewModel
    private(set) var existing: CouncilChatViewModel?

    init(factory: @escaping @MainActor () -> CouncilChatViewModel) {
        self.factory = factory
    }

    var isLoaded: Bool { existing != nil }

    func resolve() -> CouncilChatViewModel {
        if let existing { return existing }
        let created = factory()
        existing = created
        return created
    }

    func runtimeWillEnterBackground() {
        existing?.runtimeWillEnterBackground()
    }
}

@MainActor
struct AppShell: View {
    private static let coldStartSignposter = OSSignposter(
        subsystem: "app.amber.ios",
        category: "ColdStart"
    )

    let settingsStore: SettingsStore

    @State private var permissionStore: IOSPermissionStore
    @State private var documentAccessStore: DocumentAccessStore
    @State private var workspaceStore: IOSWorkspaceStore
    @State private var systemPermissionCoordinator: IOSSystemPermissionCoordinator
    @State private var localToolExecutor: IOSLocalToolExecutor
    @State private var providerRegistry: ProviderRegistryStore
    @State private var sharedSettings: IOSSharedSettingsStore
    @State private var mcpConfigStore: IOSMcpConfigStore
    @State private var conversationStore: IOSConversationStore
    @State private var chatViewModel: ChatViewModel
    @State private var conversationActivityCenter: ConversationActivityCenter
    @State private var councilChatViewModel: CouncilChatViewModelHolder
    @State private var memoryPressureCoordinator: IOSMemoryPressureCoordinator?
    @State private var storeCoordinator = IOSStoreCoordinator()
    @State private var rootRouter = RouterPath()
    @State private var pendingAgentActivityTarget: AgentActivityDeepLink.Target?
    @State private var pendingAgentActivityURL: URL?
    @State private var pendingAppDeepLinkDestination: IOSAppDeepLink.Destination?
    @State private var pendingAppDeepLinkURL: URL?
    @State private var pendingVoiceCallInvitation: String?
    @State private var pendingVoiceCallLaunch = false
    @State private var pendingVoiceCallLaunchURL: URL?
    @State private var isOpeningPendingAppDeepLink = false
    @State private var didBootstrapConversations = false
    @State private var didRunStartupRecovery = false
    @State private var didCompleteStartupRecovery = false
    @State private var staleBackgroundOutcomeUnknownRunIds = Set<String>()
    @State private var inlineCrossDeviceApprovalRequestIDs: Set<String> = []
    @State private var lastMemoryMaintenanceResumeAt: Date?
    @State private var lastStoreCoordinatorSyncAt: Date?
    @State private var lastWakeSchedulerActiveAt: Date?
    @State private var lastGatewayForegroundSyncAt: Date?
    @State private var isResolvingThemeTryOn = false
    @State private var themeTryOnError: String?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(IOSAppearancePreferenceKeys.mode) private var appearanceMode = IOSAppearanceMode.system.rawValue
    @AppStorage(IOSAppleIntegrationPreferenceKeys.completionNotificationsEnabled)
    private var completionNotificationsEnabled = false
    @AppStorage(IOSAppLanguagePreference.defaultsKey)
    private var appLanguage = IOSAppLanguage.system.rawValue

    init(settingsStore: SettingsStore) {
        // Capture the process-session boundary before any new child can run.
        // Observation itself starts only after durable startup recovery below.
        _ = IOSSubAgentActivityStore.shared
        let headlessComposition = IOSChatBackgroundGenerationCoordinator.shared
            .headlessCompositionForWatch
        let effectiveSettingsStore = headlessComposition?.settingsStore ?? settingsStore
        let embeddedIshDefaultPolicyMigrationIds: Set<String> =
            IOSTerminalBuildPolicy.experimentalRuntimesLinked &&
            effectiveSettingsStore.terminalExperimentalRuntimesEnabled &&
            effectiveSettingsStore.terminalDefaultRuntime == .ishExperimental
            ? ["ios.embedded.ish_runtime"]
            : []
        let permissionStore = headlessComposition?.permissionStore ?? IOSPermissionStore(
            defaultPolicyMigrationIds: embeddedIshDefaultPolicyMigrationIds
        )
        let documentAccessStore = headlessComposition?.documentStore ?? DocumentAccessStore()
        let workspaceStoreSignpost = Self.coldStartSignposter.beginInterval(
            "IOSWorkspaceStore.shared",
            id: Self.coldStartSignposter.makeSignpostID()
        )
        let workspaceStore = IOSWorkspaceStore.shared
        Self.coldStartSignposter.endInterval("IOSWorkspaceStore.shared", workspaceStoreSignpost)
        let systemPermissionCoordinator = headlessComposition?.systemPermissionCoordinator
            ?? IOSSystemPermissionCoordinator()
        let sharedSettingsStore = headlessComposition?.sharedSettings ?? IOSSharedSettingsStore()
        let conversationStore = headlessComposition?.conversationStore ?? IOSConversationStore()
        let providerRegistry = ProviderRegistryStore(settingsStore: effectiveSettingsStore)
        let localToolExecutor = headlessComposition?.localToolExecutor ?? IOSLocalToolExecutor(
            permissionStore: permissionStore,
            documentStore: documentAccessStore,
            workspaceStore: workspaceStore,
            systemPermissionCoordinator: systemPermissionCoordinator,
            settingsStore: effectiveSettingsStore
        )
        let chatViewModel = headlessComposition?.chatViewModel ?? ChatViewModel(
            settingsStore: effectiveSettingsStore,
            sharedSettings: sharedSettingsStore,
            localToolExecutor: localToolExecutor
        )
        chatViewModel.conversationStore = conversationStore
        let backgroundToolRuntime = chatViewModel.makeBackgroundToolRuntime()
        let councilChatViewModel = CouncilChatViewModelHolder {
            CouncilChatViewModel(
                settingsStore: effectiveSettingsStore,
                sharedSettings: sharedSettingsStore,
                providerRegistry: providerRegistry,
                permissionStore: permissionStore,
                durableRunStore: chatViewModel.runStore
            )
        }
        self.settingsStore = effectiveSettingsStore
        self._permissionStore = State(initialValue: permissionStore)
        self._documentAccessStore = State(initialValue: documentAccessStore)
        self._workspaceStore = State(initialValue: workspaceStore)
        self._systemPermissionCoordinator = State(initialValue: systemPermissionCoordinator)
        self._localToolExecutor = State(initialValue: localToolExecutor)
        self._providerRegistry = State(initialValue: providerRegistry)
        self._sharedSettings = State(initialValue: sharedSettingsStore)
        self._mcpConfigStore = State(initialValue: .shared)
        self._conversationStore = State(initialValue: conversationStore)
        self._conversationActivityCenter = State(
            initialValue: ConversationActivityCenter(
                conversationStore: conversationStore,
                dao: chatViewModel.agentRuntimeDao
            )
        )
        self._chatViewModel = State(initialValue: chatViewModel)
        self._councilChatViewModel = State(initialValue: councilChatViewModel)
        IOSChatBackgroundGenerationCoordinator.shared.interjectionOwner = chatViewModel
        IOSChatBackgroundGenerationCoordinator.shared.configure(
            conversationStore: conversationStore,
            toolRuntime: backgroundToolRuntime,
            sharedSettings: sharedSettingsStore,
            saveMiniAppIfPresent: { [chatViewModel] messages, conversationId in
                chatViewModel.applyMiniAppOutputIfPresentPublic(
                    to: messages,
                    conversationId: conversationId
                )
            }
        )
        // Memory hydration is deferred until right after cold-start chat history commits
        // in `prepareRuntime()` so frame-1 history never contends for disk/CPU at launch.
        UIDevice.current.isBatteryMonitoringEnabled = true
        IOSMemoryExtractionCoordinator.shared.configure(
            settings: sharedSettingsStore, conversations: conversationStore,
            writesEnabled: {
                guard let policy = localToolExecutor.permissionPolicy(capabilityId: "ios.agent.memory_write") else { return false }
                return policy != .disabled
            }
        )
        IOSMemoryConsolidationCoordinator.shared.configure(
            settings: sharedSettingsStore, conversations: conversationStore,
            writesEnabled: {
                guard let policy = localToolExecutor.permissionPolicy(capabilityId: "ios.agent.memory_write") else { return false }
                return policy != .disabled
            }
        )
    }

    @ViewBuilder
    private var appShellTopBanners: some View {
        VStack(spacing: 0) {
            if shouldShowThemeTryOnBar {
                AmberThemeTryOnBar(
                    displayName: AmberThemeRuntime.shared.tryOnDisplayName ?? "新主题",
                    onCommit: commitThemeTryOnFromShell,
                    onRevert: revertThemeTryOnFromShell
                )
                .disabled(isResolvingThemeTryOn)
                .opacity(isResolvingThemeTryOn ? 0.55 : 1)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
            IOSCrossDeviceApprovalsBanner(
                store: MacGatewayStore.shared,
                suppressedRequestIds: inlineVisibleCrossDeviceApprovalRequestIds
            )
            .onReceive(chatViewModel.timelineUpdates.inlineApprovalRequestIDs) { ids in
                inlineCrossDeviceApprovalRequestIDs = ids
            }
            IOSIncomingHandoffBanner(store: MacGatewayStore.shared) { handoff in
                acceptIncomingHandoff(handoff)
            }
        }
    }

    /// 当前对话页时间线中已呈现的跨端待确认卡片 requestId 集合，避免顶部悬浮横幅重复弹出第二张审批卡。
    private var inlineVisibleCrossDeviceApprovalRequestIds: Set<String> {
        switch rootRouter.path.last {
        case nil, .chat?, .chatMessage?: return inlineCrossDeviceApprovalRequestIDs
        default: return []
        }
    }

    private func acceptIncomingHandoff(_ handoff: IOSHandoffItem, navigateToChat: Bool = true) {
        Task {
            let ok: Bool
            if handoff.isUnifiedRoundtripRequest {
                ok = await chatViewModel.ingestCrossDeviceRoundtripMessage(handoff, triggerReplyImmediately: false)
            } else {
                ok = await chatViewModel.continueFromCrossDeviceHandoffInCurrentConversation(handoff)
            }
            guard ok else {
                MacGatewayStore.shared.notice = .init(text: "暂时无法载入跨端内容，请重试", isError: true)
                return
            }
            _ = await MacGatewayStore.shared.dismissIncomingHandoff(handoff)
            if handoff.isUnifiedRoundtripRequest {
                await MacGatewayStore.shared.resumePendingRoundtripsIfNeeded()
            }
            MacGatewayStore.shared.composerExecutionTarget = .local
            if navigateToChat {
                rootRouter.reset()
            }
        }
    }

    private func bindWave2HandoffProvider() {
        let store = MacGatewayStore.shared
        store.collabModel = chatViewModel
        store.macSlot?.collabModel = chatViewModel
        store.activeCrossDeviceCardInserter = { [chatViewModel] card, conversationId in
            await chatViewModel.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversationId)
        }
        store.macSlot?.activeCrossDeviceCardInserter = store.activeCrossDeviceCardInserter
        let assistantInserter: @MainActor (String, String, String, [String], [CrossDeviceCardAttachment], String?) async -> Bool = { [chatViewModel] dedupeKey, text, sourceLabel, imageDataURLs, files, conversationId in
            let images = imageDataURLs.map { UIMessagePart.Image(url: $0, metadata: nil) }
            let documents = files.compactMap { file -> UIMessagePart.Document? in
                guard let path = file.localPath else { return nil }
                return UIMessagePart.Document(
                    url: URL(fileURLWithPath: path).absoluteString,
                    fileName: file.name, mime: file.mimeType, metadata: nil
                )
            }
            return await chatViewModel.appendOrUpdateAttributedAssistantMessage(
                dedupeKey: dedupeKey,
                text: text,
                sourceLabel: sourceLabel,
                images: images,
                documents: documents,
                targetConversationIdHex: conversationId
            )
        }
        store.continueDeviceReply = { [chatViewModel] reply in
            Task { await chatViewModel.enqueueDeviceReply(reply) }
        }
        store.macSlot?.continueDeviceReply = store.continueDeviceReply
        store.activeCrossDeviceAssistantMessageInserter = assistantInserter
        store.macSlot?.activeCrossDeviceAssistantMessageInserter = assistantInserter
        let autoAcceptor: @MainActor (IOSHandoffItem) async -> Bool = { [chatViewModel] handoff in
            guard didBootstrapConversations else { return false }
            let ok = await chatViewModel.continueFromCrossDeviceHandoffInCurrentConversation(handoff)
            if ok {
                MacGatewayStore.shared.composerExecutionTarget = .local
            }
            return ok
        }
        store.activeIncomingHandoffAutoAcceptor = autoAcceptor
        store.macSlot?.activeIncomingHandoffAutoAcceptor = autoAcceptor
        let roundtripIngestor: @MainActor (IOSHandoffItem, Bool) async -> Bool = { [chatViewModel] handoff, triggerReplyImmediately in
            guard didBootstrapConversations else { return false }
            return await chatViewModel.ingestCrossDeviceRoundtripMessage(
                handoff,
                triggerReplyImmediately: triggerReplyImmediately
            )
        }
        store.activeRoundtripMessageIngestor = roundtripIngestor
        store.macSlot?.activeRoundtripMessageIngestor = roundtripIngestor
        let roundtripResumer: @MainActor () async -> Void = { [chatViewModel] in
            guard didBootstrapConversations else { return }
            await chatViewModel.resumePendingCrossDeviceRoundtripReplies()
        }
        store.activePendingRoundtripResumer = roundtripResumer
        store.macSlot?.activePendingRoundtripResumer = roundtripResumer
        let roundtripBackgroundFastReplier: @MainActor () async -> Bool = { [chatViewModel] in
            guard didBootstrapConversations else { return false }
            return await chatViewModel.attemptBackgroundFastRoundtripReplies()
        }
        store.activeBackgroundRoundtripFastReplier = roundtripBackgroundFastReplier
        store.macSlot?.activeBackgroundRoundtripFastReplier = roundtripBackgroundFastReplier
        store.activeRoundtripContextProvider = { [chatViewModel, conversationStore] sourceId, message in
            let sourceConversation = if let sourceId { KotlinUuid.companion.parseOrNull(uuidString: sourceId) }
                else { chatViewModel.currentConversationId }
            guard let convId = sourceConversation else { return nil }
            let source: [UIMessage]
            if convId != chatViewModel.currentConversationId {
                guard let saved = try? await conversationStore.loadConversationForOrchestration(convId) else { return nil }
                source = saved.currentMessages
            } else {
                source = chatViewModel.messages
            }
            let recent: [CrossDeviceHandoffMessage] = source
                .filter { ($0.role == .user || $0.role == .assistant) && !ChatViewModel.isLocalGenerationError($0) }
                .suffix(6)
                .compactMap { msg in
                    let text = msg.toText().trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return CrossDeviceHandoffMessage(
                        role: msg.role == .user ? "user" : "assistant",
                        text: String(text.prefix(1_000))
                    )
                }
            let currentTitle = conversationStore.currentConversation
                .flatMap { $0.id == convId ? $0.title.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            let summaryTitle = conversationStore.summaries.first { $0.id == convId }?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (currentTitle?.isEmpty == false ? currentTitle : nil)
                ?? (summaryTitle?.isEmpty == false ? summaryTitle : nil)
            let assembled = IOSCrossDeviceContinuityAssembler.assemble(
                messages: source,
                title: title,
                mode: "explicit_handoff",
                pendingTask: message,
                activeTaskStatus: chatViewModel.isGenerationActive ? "running" : "idle"
            )
            return (recentMessages: recent, continuity: assembled?.continuity, title: title)
        }
        store.activeCrossDeviceConversationExists = { id in
            guard !conversationStore.isImportingConversationDocuments else { return nil }
            guard let uuid = KotlinUuid.companion.parseOrNull(uuidString: id) else { return false }
            if chatViewModel.currentConversationId == uuid { return true }
            do {
                return try await conversationStore.conversationExistsOrThrow(id: uuid)
            } catch {
                return nil
            }
        }
        store.macSlot?.activeCrossDeviceConversationExists = store.activeCrossDeviceConversationExists
        let returnResultBusyCheck: @MainActor (String) -> Bool = { [chatViewModel] conversationId in
            chatViewModel.isConversationBusyForReturnResult(conversationIdHex: conversationId)
        }
        store.activeReturnResultConversationBusy = returnResultBusyCheck
        store.macSlot?.activeReturnResultConversationBusy = returnResultBusyCheck
        chatViewModel.onConversationMayBeIdleForReturnResult = { [weak store] conversationId in
            let hex = conversationId.toHexDashString()
            Task { @MainActor [weak store] in
                await store?.resumeIdleCrossDeviceResults(for: hex)
                await store?.macSlot?.resumeIdleCrossDeviceResults(for: hex)
            }
        }
        for slot in [store, store.mac] {
            for event in slot.cloudDialogueEvents {
                slot.writeBackUnifiedDelegatedResultIfNeeded(for: event, replayingHistory: true)
            }
        }
        store.activeCrossDeviceCardStatusUpdater = { [chatViewModel] cardId, status, targetId in
            await chatViewModel.updateCrossDeviceCardStatus(cardId: cardId, status: status, targetConversationIdHex: targetId)
        }
        store.macSlot?.activeCrossDeviceCardStatusUpdater = store.activeCrossDeviceCardStatusUpdater
        store.activeConversationFullHandoffProvider = { [chatViewModel, conversationStore] targetDeviceId, pendingTask, sourceId, returningResult in
            guard let client = MacGatewayStore.shared.client else { return nil }
            let sourceConversation = if let sourceId { KotlinUuid.companion.parseOrNull(uuidString: sourceId) }
                else { chatViewModel.currentConversationId }
            guard let convId = sourceConversation else { return nil }
            let source: [UIMessage]
            if convId != chatViewModel.currentConversationId {
                guard let saved = try? await conversationStore.loadConversationForOrchestration(convId) else { return nil }
                source = saved.currentMessages
            } else {
                source = chatViewModel.messages
            }
            let messagesToSend: ArraySlice<UIMessage>
            if returningResult {
                guard targetDeviceId != nil,
                      let origin = IOSHandoffOriginStore.origin(for: convId.toHexDashString()) else { return nil }
                let importedBoundary: Int
                if let marker = origin.importedThroughMessageId,
                   let index = source.firstIndex(where: { ChatMessageProjector.messageId(for: $0) == marker }) {
                    importedBoundary = index + 1
                } else if let index = source.firstIndex(where: {
                    let cardId = ChatCrossDeviceCardMetadata.card(for: $0)?.cardId
                    return cardId == "handoff:continued:\(origin.handoffId)" || cardId == "handoff:accepted:\(origin.handoffId)"
                }) {
                    let card = ChatCrossDeviceCardMetadata.card(for: source[index])
                    if card?.cardId.hasPrefix("handoff:accepted:") == true, let accepted = card {
                        importedBoundary = index + 1 + (accepted.payload.messageCount ?? 0) + (accepted.payload.pendingTask == nil ? 0 : 1)
                    } else {
                        importedBoundary = index + 1
                    }
                } else {
                    return nil
                }
                messagesToSend = source
                    .dropFirst(importedBoundary)
                    .filter { $0.role == .assistant && !ChatCrossDeviceCardMetadata.isCrossDeviceCard($0) }
                    .suffix(3)
                guard !messagesToSend.isEmpty else { return nil }
            } else {
                messagesToSend = source.filter { $0.role == .user || $0.role == .assistant }.suffix(CrossDeviceHandoffBuilder.maxMessageCount)
            }
            var messages: [CrossDeviceHandoffMessage] = []
            for msg in messagesToSend {
                let text = msg.toText().trimmingCharacters(in: .whitespacesAndNewlines)
                let images = msg.parts.compactMap { ($0 as? UIMessagePart.Image)?.url }
                    .compactMap { CrossDeviceHandoffFile(dataURL: $0, name: "对话图片") }
                let files = msg.role == .user
                    ? CrossDeviceHandoffFile.preservedFiles(in: text, directory: "AmberSelectedAttachments")
                    : CrossDeviceHandoffFile.preservedFiles(in: text, directory: "AmberCrossDeviceMedia")
                var attachments: [CrossDeviceHandoffAttachment] = []
                for file in (images + files).prefix(6) {
                    guard MacGatewayStore.shared.client === client,
                          let item = try? await client.createRelayItem(IOSRelayItemCreateRequest(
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
            guard MacGatewayStore.shared.client === client, !returningResult || !messages.isEmpty else { return nil }
            let currentTitle = conversationStore.currentConversation
                .flatMap { $0.id == convId ? $0.title.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            let summaryTitle = conversationStore.summaries.first { $0.id == convId }?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (currentTitle?.isEmpty == false ? currentTitle : nil)
                ?? (summaryTitle?.isEmpty == false ? summaryTitle : nil)
                ?? "对话接力"
            let assembled = IOSCrossDeviceContinuityAssembler.assemble(
                messages: source,
                title: title,
                mode: "explicit_handoff",
                pendingTask: pendingTask,
                activeTaskStatus: chatViewModel.isGenerationActive ? "running" : (chatViewModel.hasPendingUserGate ? "waiting_approval" : "idle")
            )
            let summaryLines = messages.suffix(3).map {
                "\($0.role == "user" ? "用户" : "助手")：\($0.text.prefix(200))"
            }.joined(separator: "\n")
            let summary = assembled?.summary ?? (summaryLines.isEmpty ? (pendingTask ?? title) : summaryLines)
            return CrossDeviceHandoffBuilder.buildRequest(
                targetDeviceId: targetDeviceId,
                sourceDeviceName: UIDevice.current.name,
                sourceConversationId: convId.toHexDashString(),
                title: title,
                summary: summary,
                messages: messages,
                pendingTask: pendingTask,
                continuity: assembled?.continuity
            )
        }
        store.activeConversationHandoffProvider = { [chatViewModel, conversationStore] in
            let convId = chatViewModel.currentConversationId
            let currentTitle = conversationStore.currentConversation?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let summaryTitle = conversationStore.summaries.first { $0.id == convId }?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title: String? = {
                if let currentTitle, !currentTitle.isEmpty { return currentTitle }
                if let summaryTitle, !summaryTitle.isEmpty { return summaryTitle }
                return nil
            }()
            guard let assembled = IOSCrossDeviceContinuityAssembler.assemble(
                messages: chatViewModel.messages,
                title: title,
                mode: "explicit_handoff",
                activeTaskStatus: chatViewModel.isGenerationActive ? "running" : (chatViewModel.hasPendingUserGate ? "waiting_approval" : "idle")
            ) else { return nil }
            let host: String
            switch MacGatewayStore.shared.effectiveComposerTarget {
            case .cloud: host = "cloud"
            case .mac: host = "mac"
            case .local: host = "local"
            }
            return IOSHandoffCreateRequest(
                conversationId: convId?.toHexDashString(),
                host: host,
                title: title,
                summary: String(assembled.summary.prefix(CrossDeviceHandoffBuilder.maxSummaryCharacters)),
                recentMessages: assembled.recentMessages,
                continuity: assembled.continuity
            )
        }

        let router = IOSCrossDeviceCardActionRouter.shared
        router.onOpenCollaboration = { [rootRouter] task in
            rootRouter.navigate(to: .collabTask(task))
        }
        router.onRefreshScreen = { [chatViewModel] card in
            guard card.canRefreshScreen(activeCardID: MacGatewayStore.shared.activeRemoteScreenCardID) else { return }
            let owner = chatViewModel.currentConversationId?.toHexDashString()
            let targetId = card.sourceDeviceId.isEmpty ? nil : card.sourceDeviceId
            if case .success(let snap) = await MacGatewayStore.shared.requestRemoteScreenSnapshot(deviceId: targetId) {
                var refreshed = card
                refreshed.status = .done
                refreshed.createdAt = Int64(Date().timeIntervalSince1970 * 1_000)
                refreshed.payload.imageRef = snap.savedPath
                _ = await chatViewModel.appendOrUpdateCrossDeviceCard(refreshed, targetConversationIdHex: owner)
            }
        }
        router.onLoadFile = { card in await Self.resolveCrossDeviceFileURL(for: card) }
        router.onLoadVideo = { card in await Self.resolveCrossDeviceMediaURL(ref: card.payload.videoRef, preferredName: "\(card.title).mp4", defaultMimeType: "video/mp4") }
        router.onLoadPoster = { card in
            guard let url = await Self.resolveCrossDeviceMediaURL(ref: card.payload.posterRef, preferredName: "\(card.title)-poster.jpg", defaultMimeType: "image/jpeg") else {
                return nil
            }
            return UIImage(contentsOfFile: url.path)
        }
        router.onOpenFile = { card in
            Task { @MainActor in
                let localURL = await Self.resolveCrossDeviceFileURL(for: card)
                guard let localURL else { return }
                if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                   let rootVC = scene.windows.first(where: \.isKeyWindow)?.rootViewController {
                    let activity = UIActivityViewController(activityItems: [localURL], applicationActivities: nil)
                    rootVC.present(activity, animated: true)
                }
            }
        }
        router.onSendFileToAgent = { [chatViewModel, documentAccessStore, workspaceStore] card in
            let owner = chatViewModel.currentConversationId
            let store = MacGatewayStore.shared
            guard let localURL = await Self.resolveCrossDeviceFileURL(for: card) else {
                store.notice = .init(text: "暂时无法读取这个文件，请重试", isError: true)
                return
            }
            let result = await DocumentAccessStore.previewFileForWorkspace(
                url: localURL,
                fileType: card.payload.mimeType ?? "application/octet-stream",
                maxReadableBytes: documentAccessStore.maxReadableBytes,
                maxPreviewBytes: documentAccessStore.maxPreviewBytes,
                maxPreviewCharacters: documentAccessStore.maxPreviewCharacters
            )
            guard let original = try? await workspaceStore.importFile(url: localURL, source: "cross_device"),
                  chatViewModel.currentConversationId == owner,
                  case .success(let doc) = result,
                  chatViewModel.sendCrossDeviceFileToAgent(doc, workspacePath: original.workspacePath) else {
                store.notice = .init(text: "请回到原对话，等当前回复结束后重试", isError: true)
                return
            }
        }
        router.onResolveApproval = { [chatViewModel] card, decision in
            let store = MacGatewayStore.shared
            let owner = chatViewModel.currentConversationId?.toHexDashString()
            guard let requestId = card.payload.requestId, !requestId.isEmpty else {
                return "缺少审批编号，无法提交"
            }
            @MainActor func matchingApprovals() -> [IOSPendingApprovalItem] {
                store.allPendingCrossDeviceApprovals.filter { item in
                    item.id == requestId && !item.isAskUser &&
                        (card.sourceDeviceId.isEmpty || card.sourceDeviceId == item.sourceDeviceId)
                }
            }
            var matches = matchingApprovals()
            if matches.isEmpty {
                await store.refreshPendingCrossDeviceApprovals()
                if let macSlot = store.macSlot {
                    await macSlot.refreshPendingCrossDeviceApprovals()
                }
                matches = matchingApprovals()
            }
            guard matches.count <= 1 else {
                return "无法确定审批所属设备，请在对应设备核对"
            }
            guard let item = matches.first else {
                return "未找到待确认事项，可能已处理。请检查跨端连接后重试"
            }
            let result = await store.resolveCrossDeviceApprovalDetailed(
                item: item,
                decision: decision,
                targetConversationId: owner
            )
            if result.resolved { return nil }
            if result.ignoredAsDuplicate { return "该确认正在处理中，请稍候" }
            return result.errorMessage ?? "审批提交失败，请重试"
        }
        router.onContinueHandoff = { [chatViewModel, rootRouter] card in
            guard let id = card.payload.handoffId else { return }
            let store = MacGatewayStore.shared
            await store.refreshIncomingHandoffs()
            guard let item = store.allIncomingHandoffs.first(where: { $0.id == id }) else {
                // May already have been auto-continued during refresh.
                if let convId = chatViewModel.currentConversationId?.toHexDashString(),
                   IOSCrossDeviceContinuityStore.shared.active(for: convId)?.continuityId == PendingCrossDeviceContinuityContext.handoffContinuityId(id) {
                    rootRouter.reset()
                    return
                }
                store.notice = .init(text: "暂时找不到这条接力，请重试", isError: true)
                return
            }
            guard await chatViewModel.continueFromCrossDeviceHandoffInCurrentConversation(item) else {
                store.notice = .init(text: "暂时无法载入接力内容，请重试", isError: true)
                return
            }
            _ = await store.dismissIncomingHandoff(item)
            store.composerExecutionTarget = .local
            rootRouter.reset()
        }
        router.onReturnHandoffResult = { [chatViewModel] card in
            let store = MacGatewayStore.shared
            guard let currentConvId = chatViewModel.currentConversationId?.toHexDashString() else { return }
            let origin = IOSHandoffOriginStore.origin(for: currentConvId)
            let matchesCard = origin.map { orig in
                if let cardHandoffId = card.payload.handoffId, !cardHandoffId.isEmpty {
                    return orig.handoffId == cardHandoffId
                }
                return !card.sourceDeviceId.isEmpty && orig.sourceDeviceId == card.sourceDeviceId
            } ?? false
            guard let origin, !origin.sourceDeviceId.isEmpty, !origin.sourceConversationId.isEmpty,
                  matchesCard,
                  var req = await store.activeConversationFullHandoffProvider?(origin.sourceDeviceId, nil, currentConvId, true) else {
                store.notice = .init(text: "当前对话暂无可带回的结果", isError: true)
                return
            }
            req.kind = "return_result"
            req.targetDeviceId = origin.sourceDeviceId
            req.targetConversationId = origin.sourceConversationId
            if await store.createUnifiedConversationHandoff(req) != nil {
                store.notice = .init(text: "已把处理结果带回 \(origin.sourceDeviceName)", isError: false)
            }
        }
    }

    private static func resolveCrossDeviceMediaURL(ref: String?, preferredName: String, defaultMimeType: String) async -> URL? {
        guard let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty else { return nil }
        if FileManager.default.fileExists(atPath: ref) {
            return URL(fileURLWithPath: ref)
        }
        guard let client = MacGatewayStore.shared.client ?? MacGatewayStore.shared.mac.client,
              let full = try? await client.getRelayItem(id: ref),
              let b64 = full.dataBase64,
              let data = Data(base64Encoded: b64),
              !data.isEmpty else {
            return nil
        }
        let path = MacGatewayStore.persistCrossDeviceMedia(
            data: data,
            mimeType: full.mimeType.isEmpty ? defaultMimeType : full.mimeType,
            preferredName: full.filename ?? preferredName
        )
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private static func resolveCrossDeviceFileURL(for card: CrossDeviceCard) async -> URL? {
        if let path = card.payload.localPath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        guard let relayId = card.payload.relayId, !relayId.isEmpty,
              let client = (card.payload.targetLabel == "Mac" ? MacGatewayStore.shared.mac.client
                  : MacGatewayStore.shared.client ?? MacGatewayStore.shared.mac.client),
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
        let path = MacGatewayStore.persistCrossDeviceMedia(
            data: data,
            mimeType: full.mimeType,
            preferredName: full.filename ?? card.payload.name ?? "cross-device-file"
        )
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    var body: some View {
        rootNavigation
        .overlay { AgentVideoSurface() }
        .environment(rootRouter)
        .environment(conversationStore)
        .environment(chatViewModel)
        .environment(conversationActivityCenter)
        .environment(documentAccessStore)
        .environment(workspaceStore)
        .environment(\.locale, selectedLanguage.resolvedLocale())
        .tint(AmberTheme.accent)
        .preferredColorScheme(preferredColorScheme)
        .safeAreaInset(edge: .top, spacing: 0) {
            appShellTopBanners
        }
        .onChange(of: AmberThemeRuntime.shared.tryOnSession?.id) { _, _ in
            isResolvingThemeTryOn = false
        }
        .alert("主题试穿", isPresented: Binding(
            get: { themeTryOnError != nil },
            set: { if !$0 { themeTryOnError = nil } }
        )) {
            Button("好", role: .cancel) { themeTryOnError = nil }
        } message: {
            Text(themeTryOnError ?? "")
        }
        .task {
            lastStoreCoordinatorSyncAt = Date()
            await storeCoordinator.start()
            resumeMemoryMaintenanceIfNeeded()
        }
        .onChange(of: chatViewModel.isLoading) { _, isLoading in
            if !isLoading { IOSMemoryExtractionCoordinator.shared.resume() }
            if !isLoading { IOSMemoryConsolidationCoordinator.shared.resume() }
            guard !isLoading, pendingAppDeepLinkDestination != nil else { return }
            Task { await openPendingAppDeepLinkIfReady() }
        }
        .onAppear {
            if memoryPressureCoordinator == nil {
                memoryPressureCoordinator = IOSMemoryPressureCoordinator(
                    conversationStore: conversationStore,
                    sessionStore: localToolExecutor.webMountController.sessionStore
                ) { [chatViewModel, councilChatViewModel] in
                    var activeIDs = chatViewModel.runRegistry.activeMarkdownMessageIDs
                        .union(IOSChatBackgroundGenerationCoordinator.shared.activeMarkdownMessageIDs)
                    if let council = councilChatViewModel.existing {
                        activeIDs.formUnion(
                            council.messages.filter(\.isStreamingMarkdown).map(\.markdownRenderCacheNamespace)
                        )
                    }
                    return activeIDs
                }
            }
            IOSDeepLinkInbox.shared.installHandler { url in
                enqueueAppURL(url)
            }
            IOSDeepLinkInbox.shared.installVoiceCallHandler { id in
                pendingVoiceCallInvitation = id
            }
            VoiceCallSession.startInsideApp = { id in
                await startAgentVoiceCall(conversationID: id)
            }
            bindWave2HandoffProvider()
            if Self.shouldStartForegroundGatewayWork(
                didBootstrapConversations: didBootstrapConversations,
                isSceneActive: scenePhase == .active
            ) {
                MacGatewayStore.shared.startForegroundCrossDeviceEventStream()
            }
        }
        .onDisappear {
            IOSDeepLinkInbox.shared.removeHandler()
            VoiceCallSession.startInsideApp = nil
        }
        .onChange(of: readyVoiceCallInvitation, initial: true) { _, id in
            guard let id else { return }
            pendingVoiceCallInvitation = nil
            Task {
                let result = await startAgentVoiceCall(conversationID: id, acceptedInvitation: true)
                switch VoiceCallTool.resultStatus(result) {
                case "conversation_unavailable":
                    showVoiceCallInvitationError("这段对话已被删除或暂时无法打开。")
                case "busy_in_other_conversation":
                    showVoiceCallInvitationError("另一段对话正在通话，请先结束当前通话。")
                default:
                    break
                }
            }
        }
        .onChange(of: isReadyForPendingVoiceCallLaunch, initial: true) { _, ready in
            guard ready else { return }
            let sourceURL = pendingVoiceCallLaunchURL
            pendingVoiceCallLaunch = false
            pendingVoiceCallLaunchURL = nil
            Task {
                await launchShortcutVoiceCall(sourceURL: sourceURL)
            }
        }
        .onChange(of: conversationStore.conversationSwitchedRevision) { _, _ in
            VoiceCallSession.appSession.endIfConversationChanged(to: chatViewModel.currentConversationId?.toHexDashString())
        }
        .onReceive(NotificationCenter.default.publisher(for: .amberThemeTryOnTakenOver)) { notification in
            if let approval = notification.object as? AmberThemeTryOnApproval {
                chatViewModel.resolveThemeTryOnApproval(approval, allow: false)
            }
        }
        .onChange(of: MacGatewayStore.shared.client.map(ObjectIdentifier.init)) { _, _ in
            if Self.shouldStartForegroundGatewayWork(
                didBootstrapConversations: didBootstrapConversations,
                isSceneActive: scenePhase == .active
            ) {
                MacGatewayStore.shared.startForegroundCrossDeviceEventStream()
            }
        }
        .task(id: Self.shouldStartForegroundGatewayWork(
            didBootstrapConversations: didBootstrapConversations,
            isSceneActive: scenePhase == .active
        ), priority: .utility) {
            guard didBootstrapConversations, scenePhase == .active else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            startForegroundGatewayAndOAuthActivities()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            MacGatewayStore.shared.setDeviceToolAppActive(phase == .active)
            if phase != .active {
                MacGatewayStore.shared.stopForegroundCrossDeviceEventStream()
                MacGatewayStore.shared.stopForegroundCrossDeviceInboxPolling()
                if phase == .background {
                    let capturedAt = Date()
                    Task {
                        _ = await MacGatewayStore.shared.reportLiveDevicePresence(foregroundState: "background", trigger: .foreground, now: capturedAt)
                    }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhaseChange(phase)
            if phase == .active {
                if shouldRunColdStartDeduplicated(&lastStoreCoordinatorSyncAt) {
                    Task { await storeCoordinator.refresh() }
                }
                if didBootstrapConversations,
                   shouldRunColdStartDeduplicated(&lastWakeSchedulerActiveAt) {
                    Task { await IOSWakeScheduler.shared.applicationBecameActive() }
                }
                resumeMemoryMaintenanceIfNeeded()
                if didBootstrapConversations {
                    MacGatewayStore.shared.boundSharedSettings = sharedSettings
                    if shouldRunColdStartDeduplicated(&lastGatewayForegroundSyncAt) {
                        Task { await MacGatewayStore.shared.handleForegroundBecameActive() }
                    }
                }
            }
        }
        .onChange(of: sharedSettings.revision) { _, _ in
            Task { @MainActor in
                await WatchTaskCoordinator.shared.refreshWatchSnapshot()
            }
        }
        .onChange(of: AmberThemeRuntime.shared.accentHex) { _, _ in
            Task { @MainActor in
                await WatchTaskCoordinator.shared.refreshWatchSnapshot()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            IOSMemoryExtractionCoordinator.shared.resume()
        }
        .onReceive(NotificationCenter.default.publisher(for: .amberWatchOpenTask)) { note in
            guard let runId = note.userInfo?["runId"] as? String,
                  let conversationId = note.userInfo?["conversationId"] as? String else { return }
            let focusRaw = note.userInfo?["focus"] as? String ?? "task"
            let focus = AgentActivityDeepLink.Focus(rawValue: focusRaw) ?? .task
            pendingAgentActivityTarget = AgentActivityDeepLink.Target(
                runId: runId,
                conversationId: conversationId,
                focus: focus
            )
            Task { await openPendingAgentActivityIfReady() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .amberChatBackgroundJobDidTerminate)) { note in
            guard completionNotificationsEnabled,
                  let event = note.object as? IOSChatBackgroundJobTerminalEvent else { return }
            IOSLocalNotificationService.shared.notifyChatCompletion(
                runID: event.runId, conversationID: event.conversationId,
                inBackground: scenePhase == .background, isScheduledWake: event.isScheduledWake
            )
        }
        .modifier(StartupBackgroundJobSweep(recoveryComplete: didCompleteStartupRecovery) {
            IOSChatBackgroundGenerationCoordinator.shared.finalizeStalePersistedJobsIfNeeded(
                preservingOutcomeUnknownRunIds: staleBackgroundOutcomeUnknownRunIds
            )
        })
        .task { await prepareRuntime() }
        .onOpenURL { url in
            enqueueAppURL(url)
        }
        // 分享/导出的进度与失败浮层：App 级单一挂载点。
        .iosShareActivityOverlay()
    }

    private func prepareRuntime() async {
        // Attach the state-backed instance. AppShell.init may be re-evaluated
        // while SwiftUI preserves the existing @State object.
        AgentActivityControlCenter.shared.attach(chatViewModel: chatViewModel)
        IOSWakeScheduler.shared.attach(chatViewModel: chatViewModel)
        ChatBotCollaborationRunner.shared.attach(
            chatViewModel: chatViewModel,
            conversationStore: conversationStore
        )
        WatchTaskCoordinator.shared.attach(
            chatViewModel: chatViewModel,
            sharedSettings: sharedSettings,
            reconnecting: IOSChatBackgroundGenerationCoordinator.shared.reconnectingWatchProjections
        )
        // 启动时引导会话存储：加载历史摘要，选最近一条或新建。
        // run recovery 不是幂等操作；在任务的第一个 await 前占位，避免 .task
        // 重启时把本进程正在运行的前台 run 改写为 interrupted。
        if !didRunStartupRecovery {
            didRunStartupRecovery = true
            // 会话引导是首帧内容的唯一前置：优先走二进制尾部快车道（~1–3ms），
            // 根聊天页立刻落位，再在后台完成全量摘要与记忆水合。
            await conversationStore.bootstrapForColdStart()
            didBootstrapConversations = true

            // Post-first-frame background hydrations & one-time migrations (non-blocking).
            IOSMemoryPersistence.shared.startAsyncHydrationIfNeeded()
            Task(priority: .utility) { @MainActor in
                await mcpConfigStore.hydrateAsyncIfNeeded()
            }
            Task(priority: .utility) { @MainActor in
                await IOSWorkspaceStore.shared.hydrateAsyncIfNeeded()
            }
            Task(priority: .utility) { @MainActor in
                await IOSBuiltinSkills.seedIfNeededOnStartup(enableWith: sharedSettings)
            }
            Task(priority: .utility) { @MainActor in
                await self.cleanupLegacyCloudReplyCardsOnceIfNeeded()
            }
            Task(priority: .utility) { @MainActor in
                await IOSAmberSpotlightIndexer.donateAllEntities()
            }

            await IOSAdvancedTaskStore.shared.hydrateAsyncIfNeeded()
            await IOSSubAgentActivityStore.shared.hydrateAsyncIfNeeded()
            let interruptedCouncilTaskIds = IOSAdvancedTaskStore.shared.markInterruptedCouncilTasks()
            IOSAdvancedTaskStore.shared.markInterruptedRemoteCommandTasks()
            IOSAdvancedTaskStore.shared.markInterruptedEmbeddedIshTasks()
            CouncilRoomArchiveStore.shared.markInterrupted(taskIds: interruptedCouncilTaskIds)
            if !interruptedCouncilTaskIds.isEmpty {
                councilChatViewModel.resolve().recoverInterruptedTasks(interruptedCouncilTaskIds)
            }
            if let councilRecoverableRuns = try? await chatViewModel.runStore.recoverableRuns(
                descriptorIds: [IOSDurableRunStore.Descriptor.council]
            ), !councilRecoverableRuns.isEmpty {
                await councilChatViewModel.resolve().reconcileDurableRuns()
            }
            await IOSMiniAppRepository.shared.hydrateAsyncIfNeeded()
            await IOSMiniAppAIRunRecovery.reconcile()
            let backgroundRunIds = IOSChatBackgroundGenerationCoordinator.shared.restorableRunIds
            let backgroundRecoveryExclusions = IOSChatBackgroundGenerationCoordinator.shared
                .startupRecoveryExclusionRunIds
            let runStore = chatViewModel.runStore
            // Single SQLite query for startup recovery (replaces 4 redundant queries); short-circuit when empty.
            let startupRecoverableRuns = try? await runStore.recoverableRuns()
            await chatViewModel.reconcilePendingMiniAppMutationsAfterConversationBootstrap()

            // A failed query makes it unsafe to classify any unfinished run: an awaiting
            // approval could otherwise be swept as an ordinary interruption with its tool output still empty.
            if let startupRecoverableRuns, !startupRecoverableRuns.isEmpty {
                let startupCandidateRunIds = Set(startupRecoverableRuns.map(\.runId))
                if let recoveredPendingApprovals = await IOSRunRecovery.recoverPendingApprovalDescriptors(
                    excludingRunIds: backgroundRecoveryExclusions,
                    runStore: runStore,
                    preloadedRuns: startupRecoverableRuns
                ) {
                    await chatViewModel.terminateRecoveredPendingApprovals(recoveredPendingApprovals)
                    let pendingApprovalRunIds = Set(recoveredPendingApprovals.map(\.runId))
                    let excludedFromInterrupted = backgroundRecoveryExclusions.union(pendingApprovalRunIds)
                    if let interruptedRunConversationPairs = await IOSRunRecovery.unfinishedRunConversationPairs(
                        candidateRunIds: startupCandidateRunIds,
                        excludingRunIds: excludedFromInterrupted,
                        runStore: runStore,
                        preloadedRuns: startupRecoverableRuns
                    ) {
                        let recoveryResult = await chatViewModel.applyToolCallLedgerRecovery(
                            forInterruptedRuns: interruptedRunConversationPairs
                        )
                        staleBackgroundOutcomeUnknownRunIds.formUnion(
                            recoveryResult.outcomeUnknownRunIds.intersection(backgroundRunIds)
                        )
                        let unreconciledRunIds = Set(interruptedRunConversationPairs.map(\.runId))
                            .subtracting(recoveryResult.reconciledRunIds)
                        _ = await IOSRunRecovery.recoverInterruptedRuns(
                            candidateRunIds: startupCandidateRunIds,
                            excludingRunIds: excludedFromInterrupted
                                .union(unreconciledRunIds)
                                .union(recoveryResult.outcomeUnknownRunIds),
                            runStore: runStore,
                            preloadedRuns: startupRecoverableRuns
                        )
                    }
                }
            }
            await AgentLiveActivityController.shared.restoreExistingActivity(
                ownedRunIds: backgroundRunIds
            )
            IOSAlarmService.shared.reconcileOnLaunch()
            IOSChatBackgroundGenerationCoordinator.shared.resumeDetachedResponsesIfNeeded()
            if scenePhase == .active {
                IOSChatBackgroundGenerationCoordinator.shared
                    .resumeRecoverableJobsIfNeeded()
            }
            await IOSMemoryPersistence.shared.awaitHydrationIfNeeded()
            didCompleteStartupRecovery = true
        } else {
            await conversationStore.bootstrap()
            didBootstrapConversations = true
        }
        let cloud = MacGatewayStore.shared
        cloud.bindChatSync(model: chatViewModel, store: conversationStore)
        Task { @MainActor in
            do { try await cloud.reconcileCollabHistory(store: conversationStore) }
            catch { if !Task.isCancelled { cloud.notice = .init(text: "跨端历史核对未完成，下次启动会继续", isError: true) } }
            await cloud.resumeCollabDeliveries()
            try? await cloud.syncCollabCenter()
        }
        cloud.chatSync.schedule(cloud)
        sharedSettings.repairCurrentChatModelIfNeeded(settingsStore)
        IOSAmberAppShortcuts.updateAppShortcutParameters()
        Task { @MainActor in
            await MacGatewayStore.shared.processAutoAcceptIncomingHandoffsIfNeeded()
            await MacGatewayStore.shared.macSlot?.processAutoAcceptIncomingHandoffsIfNeeded()
            if scenePhase == .active {
                await MacGatewayStore.shared.resumePendingRoundtripsIfNeeded()
                await MacGatewayStore.shared.macSlot?.resumePendingRoundtripsIfNeeded()
            }
        }
        IOSSubAgentActivityStore.shared.start()
        conversationActivityCenter.start()
        await openPendingAgentActivityIfReady()
        if scenePhase == .active, pendingAppDeepLinkDestination == nil {
            consumePendingShareInboxIfAvailable()
        }
        await openPendingAppDeepLinkIfReady()
        if scenePhase == .active,
           shouldRunColdStartDeduplicated(&lastWakeSchedulerActiveAt) {
            await IOSWakeScheduler.shared.applicationBecameActive()
        }
        if scenePhase == .active,
           shouldRunColdStartDeduplicated(&lastGatewayForegroundSyncAt) {
            MacGatewayStore.shared.boundSharedSettings = sharedSettings
            Task { await MacGatewayStore.shared.handleForegroundBecameActive() }
        }
        #if DEBUG && targetEnvironment(simulator)
        // Create the explicit preview after launch recovery has removed orphan cards.
        await IOSPhoneControlActivityPreview.runIfRequested()
        #endif
    }

    static func legacyCloudReplyCardMigrationKey(gatewayId: String) -> String {
        "app.amber.ios.migratedLegacyCloudReplyCards.\(gatewayId)"
    }

    private func cleanupLegacyCloudReplyCardsOnceIfNeeded(
        userDefaults: UserDefaults = .standard
    ) async {
        let store = MacGatewayStore.shared
        guard let gatewayId = store.connection?.gatewayId, !gatewayId.isEmpty else { return }
        let migrationKey = Self.legacyCloudReplyCardMigrationKey(gatewayId: gatewayId)
        guard !userDefaults.bool(forKey: migrationKey) else { return }
        await store.awaitInitialPayloadHydrationIfNeeded()
        guard store.connection?.gatewayId == gatewayId else { return }
        for (conversationId, replies) in store.legacyCloudReplyCardsByConversation() {
            guard let id = KotlinUuid.companion.parseOrNull(uuidString: conversationId) else { continue }
            await conversationStore.removeLegacyCloudReplyCards(replies, from: id)
        }
        userDefaults.set(true, forKey: migrationKey)
    }

    // MARK: - Adaptive root (iPhone Duo inner display / iPad)

    /// 宽度为 regular（iPhone Duo 展开、iPad 全屏）时用双栏：左会话列表，右聊天。
    /// 合上屏幕或 Split View 变窄后回到单栏 NavigationStack，路由由 RouterPath 搬运。
    private var usesSplitLayout: Bool { horizontalSizeClass == .regular }

    /// 窄于此宽度（Duo 内屏竖持 669pt）时视为侧栏浮层：选中会话后自动收起侧栏。
    private static let tiledSidebarMinimumWidth: CGFloat = 900

    private var pathBinding: Binding<[Route]> {
        Binding(get: { rootRouter.path }, set: { rootRouter.path = $0 })
    }

    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { rootRouter.showsSidebar ? .all : .detailOnly },
            set: { rootRouter.showsSidebar = $0 != .detailOnly }
        )
    }

    @ViewBuilder
    private var rootNavigation: some View {
        Group {
            if usesSplitLayout {
                NavigationSplitView(columnVisibility: sidebarVisibility) {
                    // 侧栏里的 router.navigate 都落到详情栈（设置等页在右栏打开），侧栏自身不挂目的地。
                    conversationsList
                        .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 400)
                } detail: {
                    NavigationStack(path: pathBinding) {
                        chatRoot
                            .withAppDestinations(destinationDependencies)
                    }
                }
                // 不按宽度切换 style 类型：if/else 会重建 SplitView、丢掉详情栈状态。
                // .automatic 在较窄的 regular 宽度下侧栏浮层、宽时并排。
                .navigationSplitViewStyle(.automatic)
            } else {
                NavigationStack(path: pathBinding) {
                    // 单一根路由真相：两种布局的根都是对话工作区。旧首页只能在
                    // 会话管理入口（.home）打开，不再参与启动首帧，也不再被异步 push。
                    chatRoot
                        .withAppDestinations(destinationDependencies)
                }
            }
        }
        .onChange(of: usesSplitLayout, initial: true) { _, split in
            rootRouter.showsSidebarControl = split
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            rootRouter.sidebarOverlaysDetail = width < Self.tiledSidebarMinimumWidth
        }
    }

    /// 根聊天页。双栏时它已经是详情栏根，无需额外的栈入口。
    private var chatRoot: some View {
        ChatView(
            settingsStore: settingsStore,
            sharedSettings: sharedSettings,
            localToolExecutor: localToolExecutor,
            documentStore: documentAccessStore,
            workspaceStore: workspaceStore,
            viewModel: chatViewModel,
            initialMessageAnchor: rootRouter.detailChatAnchor
        )
    }

    private var conversationsList: some View {
        let councilChatViewModel = councilChatViewModel.resolve()
        return ConversationsView(
            sharedSettings: sharedSettings,
            chatViewModel: chatViewModel,
            councilChatViewModel: councilChatViewModel
        )
    }

    private var destinationDependencies: AppDestinationDependencies {
        AppDestinationDependencies(
            settingsStore: settingsStore,
            providerRegistry: providerRegistry,
            sharedSettings: sharedSettings,
            conversationStore: conversationStore,
            mcpConfigStore: mcpConfigStore,
            permissionStore: permissionStore,
            documentStore: documentAccessStore,
            workspaceStore: workspaceStore,
            systemPermissionCoordinator: systemPermissionCoordinator,
            localToolExecutor: localToolExecutor,
            chatViewModel: chatViewModel,
            councilChatViewModel: councilChatViewModel,
            storeCoordinator: storeCoordinator,
            router: rootRouter
        )
    }

    private var shouldShowThemeTryOnBar: Bool {
        guard let session = AmberThemeRuntime.shared.tryOnSession else { return false }
        guard rootRouter.isShowingChat else { return true }
        return session.approval.map { !chatViewModel.isShowingThemeTryOnApproval($0) } ?? true
    }

    private func commitThemeTryOnFromShell() {
        guard !isResolvingThemeTryOn,
              let session = AmberThemeRuntime.shared.tryOnSession else { return }
        if let approval = session.approval {
            isResolvingThemeTryOn = chatViewModel.resolveThemeTryOnApproval(approval, allow: true)
            if !isResolvingThemeTryOn {
                themeTryOnError = "无法找到这次主题审批，请返回生成主题的对话确认。"
            }
            return
        }
        isResolvingThemeTryOn = true
        do {
            try AmberThemePackLibrary.shared.upsert(session.candidate)
            try AmberThemeRuntime.shared.commitTryOn()
        } catch {
            AmberThemeRuntime.shared.discardTryOn()
            themeTryOnError = error.localizedDescription
        }
        isResolvingThemeTryOn = false
    }

    private func revertThemeTryOnFromShell() {
        guard !isResolvingThemeTryOn,
              let session = AmberThemeRuntime.shared.tryOnSession else { return }
        if let approval = session.approval {
            isResolvingThemeTryOn = chatViewModel.resolveThemeTryOnApproval(approval, allow: false)
            if !isResolvingThemeTryOn {
                themeTryOnError = "无法找到这次主题审批，请返回生成主题的对话确认。"
            }
            return
        }
        AmberThemeRuntime.shared.discardTryOn()
    }

    private var preferredColorScheme: ColorScheme? {
        (IOSAppearanceMode(rawValue: appearanceMode) ?? .light).colorScheme
    }

    private var selectedLanguage: IOSAppLanguage {
        IOSAppLanguage(storedValue: appLanguage)
    }

    private static let coldStartMaintenanceDedupeWindow: TimeInterval = 3.0

    private func shouldRunColdStartDeduplicated(_ lastTimestamp: inout Date?, now: Date = Date()) -> Bool {
        if let lastTimestamp, now.timeIntervalSince(lastTimestamp) < Self.coldStartMaintenanceDedupeWindow {
            return false
        }
        lastTimestamp = now
        return true
    }

    private func resumeMemoryMaintenanceIfNeeded() {
        guard shouldRunColdStartDeduplicated(&lastMemoryMaintenanceResumeAt) else { return }
        IOSMemoryExtractionCoordinator.shared.resume()
        IOSMemoryConsolidationCoordinator.shared.resume()
    }

    static func shouldStartForegroundGatewayWork(
        didBootstrapConversations: Bool,
        isSceneActive: Bool
    ) -> Bool {
        didBootstrapConversations && isSceneActive
    }

    private func startForegroundGatewayAndOAuthActivities() {
        for provider in sharedSettings.snapshot.providers {
            guard provider.enabled, IOSCodexProviderResolver.isChatGptSiwcProvider(provider) else { continue }
            let client = IOSChatGptSiwcOAuthClient(providerId: provider.id.description())
            Task(priority: .utility) { await client.refreshOnActivation() }
        }
        MacGatewayStore.shared.startForegroundCrossDeviceEventStream()
        MacGatewayStore.shared.chatSync.schedule(.shared)
        if !MacGatewayStore.shared.deviceEventsPollSupported {
            Task {
                await MacGatewayStore.shared.refreshIncomingHandoffs()
                await MacGatewayStore.shared.macSlot?.refreshIncomingHandoffs()
            }
        }
        let capturedAt = Date()
        Task {
            _ = await MacGatewayStore.shared.reportLiveDevicePresence(foregroundState: "active", trigger: .foreground, now: capturedAt)
        }
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        IOSBackgroundLifecycleLog.record(
            "scenePhase=\(String(describing: phase))",
            detail: IOSChatBackgroundGenerationCoordinator.shared.lifecycleSnapshotDetail
        )
        switch phase {
        case .background:
            lastMemoryMaintenanceResumeAt = nil
            lastStoreCoordinatorSyncAt = nil
            lastWakeSchedulerActiveAt = nil
            lastGatewayForegroundSyncAt = nil
            MacGatewayStore.shared.setAppInBackground(true)
            councilChatViewModel.runtimeWillEnterBackground()
            // 握着后台执行权就别交接，让正在跑的流自己跑完。
            _ = chatViewModel.handoffGenerationToBackgroundIfNeeded(honorKeepAliveLease: true)
        case .active:
            MacGatewayStore.shared.setAppInBackground(false)
            IOSLocalNotificationService.shared.didReturnToForeground()
            _ = chatViewModel.reconcileForegroundRunsAfterSystemSuspensionIfNeeded(
                hasValidKeepAliveLease: BackgroundGenerationKeepAlive.shared.hasValidExecutionAssertion
            )
            IOSChatBackgroundGenerationCoordinator.shared.resumeDetachedResponsesIfNeeded()
            IOSChatBackgroundGenerationCoordinator.shared.resumeRecoverableJobsIfNeeded()
            if didBootstrapConversations {
                Task {
                    await MacGatewayStore.shared.resumePendingRoundtripsIfNeeded()
                    await MacGatewayStore.shared.macSlot?.resumePendingRoundtripsIfNeeded()
                }
            }
            consumePendingShareInboxIfAvailable()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func enqueueAppURL(_ url: URL) {
        guard let destination = IOSAppDeepLink.parse(url) else { return }
        switch destination {
        case .agentActivity(let target):
            pendingAgentActivityTarget = target
            pendingAgentActivityURL = url
            Task { await openPendingAgentActivityIfReady() }
        case .voiceCall:
            pendingVoiceCallLaunch = true
            pendingVoiceCallLaunchURL = url
        case .shortcutCallback(let payload):
            IOSShortcutCallbackCoordinator.shared.deliver(payload)
            IOSDeepLinkInbox.shared.acknowledge(url)
        default:
            pendingAppDeepLinkDestination = destination
            pendingAppDeepLinkURL = url
            Task { await openPendingAppDeepLinkIfReady() }
        }
    }

    private var readyVoiceCallInvitation: String? {
        didBootstrapConversations && scenePhase == .active ? pendingVoiceCallInvitation : nil
    }

    private var isReadyForPendingVoiceCallLaunch: Bool {
        Self.shouldStartShortcutVoiceCall(
            pendingLaunch: pendingVoiceCallLaunch,
            didBootstrapConversations: didBootstrapConversations,
            isSceneActive: scenePhase == .active
        )
    }

    enum ShortcutVoiceCallOutcome: Equatable {
        case focusedExistingCall
        case started
        case unavailable
    }

    static func shouldStartShortcutVoiceCall(
        pendingLaunch: Bool,
        didBootstrapConversations: Bool,
        isSceneActive: Bool
    ) -> Bool {
        pendingLaunch && didBootstrapConversations && isSceneActive
    }

    static func openAmberTab(_ tab: IOSAmberTabDestination, router: RouterPath) {
        router.reset()
        router.requestDuetTab(tab.duetTab)
    }

    /// Configures the composer target requested by a Shortcut.
    /// Returns a user-facing error message when Cloud was explicitly requested without pairing.
    static func applyShortcutTarget(
        _ target: IOSAmberShortcutTarget,
        gatewayStore: MacGatewayStore
    ) -> String? {
        switch target {
        case .current:
            return nil
        case .local:
            gatewayStore.setCloudMainDialogueSelected(false)
            gatewayStore.composerExecutionTarget = .local
            return nil
        case .cloud:
            gatewayStore.restorePairingIfNeeded()
            guard gatewayStore.hasCloudConnection else {
                return "尚未配对云端终端，请先在「设置 → 多终端」完成配对，或切回本机发送。"
            }
            gatewayStore.setCloudMainDialogueSelected(false)
            gatewayStore.composerExecutionTarget = .cloud
            return nil
        }
    }

    @discardableResult
    static func resolveShortcutVoiceCall(
        router: RouterPath,
        session: VoiceCallSession,
        ensureMainConversation: @MainActor () async -> Bool,
        startCall: @MainActor () async -> Void
    ) async -> ShortcutVoiceCallOutcome {
        openAmberTab(.chat, router: router)
        if session.isActive {
            session.presentationMode = .immersiveOrb
            return .focusedExistingCall
        }
        guard await ensureMainConversation() else {
            return .unavailable
        }
        if session.isActive {
            session.presentationMode = .immersiveOrb
            return .focusedExistingCall
        }
        await startCall()
        return .started
    }

    private func showVoiceCallInvitationError(_ message: String) {
        conversationStore.publishUserVisibleError(.init(title: "暂时无法接通语音", message: message, severity: .warning))
    }

    private func ensureMainPersonaConversationSelected(
        commitIf: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        let botStore = SpecialistBotStore.shared
        if let current = conversationStore.currentConversation,
           !botStore.isSpecialistBotConversation(current.id.toHexDashString()) {
            await chatViewModel.refreshCurrentConversationOrchestratedStatus()
            if !chatViewModel.currentConversationIsOrchestratedChild {
                return true
            }
        }
        if let remembered = botStore.mainConversationId,
           !botStore.isSpecialistBotConversation(remembered),
           let uuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(remembered) {
            if conversationStore.currentConversation?.id == uuid {
                chatViewModel.reloadFromStore(reason: .conversationSwitch)
                return true
            }
            if chatViewModel.prepareForConversationChange(to: uuid),
               await conversationStore.selectConversationIfAvailable(id: uuid, commitIf: commitIf) {
                chatViewModel.reloadFromStore(reason: .conversationSwitch)
                return true
            }
        }
        if let fallback = conversationStore.summaries.first(where: {
            !botStore.isSpecialistBotConversation($0.id.toHexDashString())
        }) {
            if conversationStore.currentConversation?.id == fallback.id {
                chatViewModel.reloadFromStore(reason: .conversationSwitch)
                return true
            }
            if chatViewModel.prepareForConversationChange(to: fallback.id),
               await conversationStore.selectConversationIfAvailable(id: fallback.id, commitIf: commitIf) {
                chatViewModel.reloadFromStore(reason: .conversationSwitch)
                return true
            }
        }
        guard chatViewModel.prepareForConversationChange(to: nil) else { return false }
        let created = await conversationStore.newConversation(commitIf: commitIf)
        if created {
            chatViewModel.reloadFromStore(reason: .conversationSwitch)
        }
        return created
    }

    private func launchShortcutVoiceCall(sourceURL: URL?) async {
        let outcome = await Self.resolveShortcutVoiceCall(
            router: rootRouter,
            session: .appSession,
            ensureMainConversation: { [self] in
                await ensureMainPersonaConversationSelected()
            },
            startCall: { [self] in
                await VoiceCallSession.appSession.startInChat(
                    viewModel: chatViewModel,
                    sharedSettings: sharedSettings
                )
            }
        )
        if outcome == .unavailable {
            showVoiceCallInvitationError("当前主对话暂时无法打开，请稍后重试。")
        }
        if let sourceURL {
            IOSDeepLinkInbox.shared.acknowledge(sourceURL)
        }
    }

    private func startAgentVoiceCall(conversationID: String, acceptedInvitation: Bool = false) async -> String {
        let session = VoiceCallSession.appSession
        if let result = session.existingCallResult(conversationID: conversationID) { return result }
        guard didBootstrapConversations,
              let summary = conversationStore.summaries.first(where: {
                  $0.id.toHexDashString() == conversationID
              }) else { return VoiceCallTool.result("conversation_unavailable", ok: false) }
        if conversationStore.currentConversation?.id != summary.id {
            let revision = conversationStore.conversationSwitchedRevision
            guard chatViewModel.prepareForConversationChange(to: summary.id),
                  await conversationStore.selectConversationIfAvailable(id: summary.id, commitIf: {
                      !Task.isCancelled && !session.isActive && UIApplication.shared.applicationState == .active
                          && conversationStore.conversationSwitchedRevision == revision
                  }) else {
                if let result = session.existingCallResult(conversationID: conversationID) { return result }
                return VoiceCallTool.result("conversation_unavailable", ok: false)
            }
            chatViewModel.reloadFromStore(reason: .conversationSwitch)
        }
        guard !Task.isCancelled else { return VoiceCallTool.result("cancelled", ok: false) }
        if let result = session.existingCallResult(conversationID: conversationID) { return result }
        guard UIApplication.shared.applicationState == .active else {
            return VoiceCallTool.result("app_inactive", ok: false)
        }
        guard acceptedInvitation || VoiceCallSession.microphonePermission == "granted" else {
            return VoiceCallTool.result("permission_required", ok: false, fields: ["permission": "microphone"])
        }
        if !rootRouter.isShowingChat { rootRouter.path = [.chat] }
        await session.startInChat(viewModel: chatViewModel, sharedSettings: sharedSettings)
        if session.toolEpoch(for: conversationID) != nil { return VoiceCallTool.result("started") }
        return VoiceCallTool.result("start_failed", ok: false, fields: ["message": session.errorMessage ?? "通话未接通。"])
    }

    private func openPendingAppDeepLinkIfReady() async {
        guard !isOpeningPendingAppDeepLink,
              didBootstrapConversations,
              let destination = pendingAppDeepLinkDestination else { return }
        let sourceURL = pendingAppDeepLinkURL
        isOpeningPendingAppDeepLink = true
        defer {
            isOpeningPendingAppDeepLink = false
            if let pendingAppDeepLinkDestination,
               (pendingAppDeepLinkDestination != destination
                || pendingAppDeepLinkURL != sourceURL) {
                Task { await openPendingAppDeepLinkIfReady() }
            }
        }

        switch destination {
        case .newConversation:
            guard await chatViewModel.startNewConversation(
                commitIf: { pendingAppDeepLinkDestination == destination }
            ) else { return }
            guard pendingAppDeepLinkDestination == destination else { return }
            rootRouter.path = [.chat]

        case .latestConversation:
            await conversationStore.awaitFullSummariesLoadedIfNeeded()
            guard pendingAppDeepLinkDestination == destination else { return }
            guard let summary = conversationStore.summaries.first else {
                conversationStore.publishUserVisibleError(IOSUserVisibleError(
                    title: "无法打开最近对话",
                    message: "目前没有可打开的对话。",
                    severity: .warning
                ))
                pendingAppDeepLinkDestination = nil
                return
            }
            guard chatViewModel.prepareForConversationChange(to: summary.id) else { return }
            if conversationStore.currentConversation?.id != summary.id {
                let didSelect = await conversationStore.selectConversationIfAvailable(
                    id: summary.id,
                    commitIf: { pendingAppDeepLinkDestination == destination }
                )
                guard didSelect else {
                    guard pendingAppDeepLinkDestination == destination else { return }
                    conversationStore.publishUserVisibleError(IOSUserVisibleError(
                        title: "无法打开最近对话",
                        message: "这段对话已被删除或暂时无法读取。",
                        severity: .warning
                    ))
                    pendingAppDeepLinkDestination = nil
                    return
                }
            }
            guard pendingAppDeepLinkDestination == destination else { return }
            rootRouter.path = [.chat]

        case .conversation(let id):
            if !conversationStore.allSummaries.contains(where: {
                $0.id.toHexDashString().caseInsensitiveCompare(id) == .orderedSame
            }) {
                await conversationStore.awaitFullSummariesLoadedIfNeeded()
                guard pendingAppDeepLinkDestination == destination else { return }
            }
            guard let summary = conversationStore.allSummaries.first(where: {
                $0.id.toHexDashString().caseInsensitiveCompare(id) == .orderedSame
            }) else {
                conversationStore.publishUserVisibleError(IOSUserVisibleError(
                    title: "无法打开对话",
                    message: "这段对话已被删除或不存在。",
                    severity: .warning
                ))
                if let sourceURL { IOSDeepLinkInbox.shared.acknowledge(sourceURL) }
                pendingAppDeepLinkDestination = nil
                pendingAppDeepLinkURL = nil
                return
            }
            if !conversationStore.summaries.contains(where: { $0.id == summary.id }) {
                rootRouter.navigate(to: .subAgentConversation(id: id))
                if let sourceURL { IOSDeepLinkInbox.shared.acknowledge(sourceURL) }
                pendingAppDeepLinkDestination = nil
                pendingAppDeepLinkURL = nil
                return
            }
            guard chatViewModel.prepareForConversationChange(to: summary.id) else { return }
            if conversationStore.currentConversation?.id != summary.id {
                let didSelect = await conversationStore.selectConversationIfAvailable(
                    id: summary.id,
                    commitIf: { pendingAppDeepLinkDestination == destination }
                )
                guard didSelect else {
                    guard pendingAppDeepLinkDestination == destination else { return }
                    conversationStore.publishUserVisibleError(IOSUserVisibleError(
                        title: "无法打开对话",
                        message: "这段对话已被删除或暂时无法读取。",
                        severity: .warning
                    ))
                    pendingAppDeepLinkDestination = nil
                    return
                }
            }
            guard pendingAppDeepLinkDestination == destination,
                  pendingAppDeepLinkURL == sourceURL,
                  conversationStore.currentConversation?.id == summary.id else { return }
            Self.presentLocalTask(router: rootRouter, gatewayStore: .shared)

        case .voiceCall:
            pendingVoiceCallLaunch = true
            pendingVoiceCallLaunchURL = sourceURL

        case .tab(let tab):
            Self.openAmberTab(tab, router: rootRouter)

        case .agentPrompt(let handoffID):
            if let actionID = IOSDeepLinkInbox.shared.phoneAutomationID(forPromptHandoff: handoffID) {
                let title = sharedSettings.savedQuickActions().first { $0.id == actionID }?.title ?? "手机自动化"
                guard await chatViewModel.preparePhoneAutomationConversation(
                    actionID: actionID, title: title,
                    commitIf: { pendingAppDeepLinkDestination == destination }
                ) else { return }
                MacGatewayStore.shared.setCloudMainDialogueSelected(false)
                rootRouter.phoneAutomationChatPresentationRevision &+= 1
                guard pendingAppDeepLinkDestination == destination else { return }
                guard let prompt = IOSDeepLinkInbox.shared.consumePromptHandoff(id: handoffID) else {
                    conversationStore.publishUserVisibleError(IOSUserVisibleError(
                        title: "无法运行快捷指令",
                        message: "这次请求已失效，请从 Siri 或“快捷指令”重新运行。",
                        severity: .warning
                    ))
                    pendingAppDeepLinkDestination = nil
                    return
                }
                chatViewModel.reloadFromStore(reason: .conversationSwitch)
                await chatViewModel.refreshCurrentConversationOrchestratedStatus()
                guard pendingAppDeepLinkDestination == destination else { return }
                if chatViewModel.currentConversationIsOrchestratedChild {
                    guard await conversationStore.newConversation(
                        commitIf: { pendingAppDeepLinkDestination == destination }
                    ) else { return }
                    guard pendingAppDeepLinkDestination == destination else { return }
                    chatViewModel.reloadFromStore(reason: .conversationSwitch)
                    await chatViewModel.refreshCurrentConversationOrchestratedStatus()
                }
                guard pendingAppDeepLinkDestination == destination else { return }
                rootRouter.path = [.chat]
                chatViewModel.inputText = prompt
                if !chatViewModel.sendMessage() {
                    let message = chatViewModel.composerSendBlockReason(for: prompt)?.userVisibleMessage
                        ?? "请求已放入输入框，请检查当前状态后重试。"
                    // An alert here races the root navigation transition. Keep the goal
                    // and its error together in the chat composer's existing status area.
                    chatViewModel.configurationError = message
                }
            } else {
                guard let handoff = IOSDeepLinkInbox.shared.consumePromptHandoffPayload(id: handoffID) else {
                    conversationStore.publishUserVisibleError(IOSUserVisibleError(
                        title: "无法运行快捷指令",
                        message: "这次请求已失效，请从 Siri 或“快捷指令”重新运行。",
                        severity: .warning
                    ))
                    pendingAppDeepLinkDestination = nil
                    return
                }
                defer {
                    if let imageURL = handoff.imageFileURL {
                        try? FileManager.default.removeItem(at: imageURL)
                    }
                }
                guard await ensureMainPersonaConversationSelected(
                    commitIf: { pendingAppDeepLinkDestination == destination }
                ) else { return }
                guard pendingAppDeepLinkDestination == destination else { return }
                Self.openAmberTab(.chat, router: rootRouter)

                let gateway = MacGatewayStore.shared
                let targetError = Self.applyShortcutTarget(handoff.target, gatewayStore: gateway)

                var imageAttachmentError: String?
                if let imageURL = handoff.imageFileURL {
                    if let rawData = try? Data(contentsOf: imageURL),
                       let encoded = await ChatImageEncoder.decodeAndEncodeOffMain(rawData) {
                        guard pendingAppDeepLinkDestination == destination else { return }
                        chatViewModel.addPendingImage(dataUrl: encoded.dataUrl, previewData: encoded.previewData)
                    } else {
                        imageAttachmentError = "图片读取失败，请重新选择后再发送。"
                    }
                }

                chatViewModel.inputText = handoff.prompt
                if let imageAttachmentError {
                    chatViewModel.selectedFileContextError = imageAttachmentError
                    break
                }
                if let targetError {
                    chatViewModel.configurationError = targetError
                    break
                }

                let isRemoteTarget = gateway.isCloudMainDialogueSelected
                    || gateway.effectiveComposerTarget.endpointRole != nil
                if !isRemoteTarget,
                   let blockReason = chatViewModel.composerSendBlockReason(for: handoff.prompt) {
                    chatViewModel.configurationError = blockReason.userVisibleMessage
                    break
                }
                rootRouter.requestShortcutSubmission()
            }

        case .activeTask:
            let tasks = IOSAdvancedTaskStore.shared.recent(limit: 80)
            let task = tasks.first(where: { !$0.status.isTerminal }) ?? tasks.first
            rootRouter.path = task.map { [.executionTask(id: $0.id)] } ?? [.execution]

        case .healthSummary:
            rootRouter.path = [.settings, .healthSummary]
        case .weather:
            rootRouter.path = [.settings, .weather]
        case .appleIntegrations:
            rootRouter.path = [.settings, .appleIntegrations]
        case .phoneControl:
            rootRouter.path = [.settings, .phoneControl]
        case .wakeTasks:
            rootRouter.path = [.settings, .appleIntegrations]
        case .wakeDueTasks:
            let report = await IOSWakeScheduler.shared.runDueTasks()
            guard pendingAppDeepLinkDestination == destination else { return }
            if let runID = report.runIDs.first,
               let task = IOSWakeScheduler.shared.store.tasks.first(where: { $0.executionRunID == runID }) {
                pendingAppDeepLinkDestination = .conversation(id: task.conversationID)
                return
            }
            rootRouter.path = [.settings, .appleIntegrations]
        case .wakeTask(let id):
            guard let task = IOSWakeScheduler.shared.store.task(id: id) else {
                conversationStore.publishUserVisibleError(IOSUserVisibleError(
                    title: "无法打开续跑任务", message: "这项任务不存在。", severity: .warning
                ))
                rootRouter.path = [.settings, .appleIntegrations]
                break
            }
            if task.status == .scheduled {
                _ = await IOSWakeScheduler.shared.runDueTasks()
            }
            guard pendingAppDeepLinkDestination == destination else { return }
            // Reuse the conversation router and its stale-selection guards.
            // A notification is never permission to retry an interrupted run.
            pendingAppDeepLinkDestination = .conversation(id: task.conversationID)
            return
        case .gatewayPair(let payload):
            MacGatewayStore.shared.boundSharedSettings = sharedSettings
            MacGatewayStore.shared.receivePairingLink(payload)
            rootRouter.path = [.settings, .macGateway]
        case .gatewayTasks(let role):
            Self.openGatewayBoard(role: role, router: rootRouter, gatewayStore: .shared)
        case .macTasks:
            rootRouter.path = [.macTasks]
        case .cloudTask(let workItemId):
            MacGatewayStore.shared.pendingCloudTaskWorkItemId = workItemId
            rootRouter.path = [.macTasks]
            Task { @MainActor in
                _ = await MacGatewayStore.shared.ensureCloudTaskLoaded(workItemId: workItemId)
            }
        case .proactiveSignal(let signalId):
            let gateway = MacGatewayStore.shared
            gateway.restorePairingIfNeeded()
            if let client = gateway.client {
                let event = try? await client.fetchProactiveSignal(signalId: signalId)
                guard pendingAppDeepLinkDestination == destination, pendingAppDeepLinkURL == sourceURL else { return }
                guard gateway.client === client else {
                    gateway.notice = .init(text: macGatewayL("云端配对已变更，请重新打开通知"), isError: true)
                    break
                }
                if let event, event.requiresConversationScope {
                    if !event.privateAudienceOnly, let conversationId = event.conversationId, !conversationId.isEmpty {
                        let isCloudMain = conversationId == gateway.cloudMainConversationScope
                        CloudProactiveStore.shared.pendingSignalId = nil
                        gateway.setCloudMainDialogueSelected(isCloudMain)
                        Task { _ = try? await client.sendProactiveFeedback(signalId: signalId, action: .opened, conversationId: conversationId) }
                        if isCloudMain { rootRouter.path = [.chat] }
                        else {
                            pendingAppDeepLinkDestination = .conversation(id: conversationId)
                            return
                        }
                    } else {
                        gateway.notice = .init(text: macGatewayL("请在原对话中查看这条提醒"), isError: true)
                    }
                    break
                }
            }
            Self.routeProactiveSignal(
                signalId: signalId,
                router: rootRouter,
                gatewayStore: MacGatewayStore.shared,
                proactiveStore: CloudProactiveStore.shared
            )
        case .crossDeviceApproval:
            let gateway = MacGatewayStore.shared
            gateway.restorePairingIfNeeded()
            rootRouter.path = [.chat]
            Task { @MainActor in
                await gateway.triggerCrossDeviceFallbackSync(includeCloudDialogue: false)
                await gateway.refreshPendingCrossDeviceApprovals()
            }
        case .crossDeviceHandoff(let handoffId):
            let gateway = MacGatewayStore.shared
            gateway.restorePairingIfNeeded()
            rootRouter.path = [.chat]
            Task { @MainActor in
                await gateway.triggerCrossDeviceFallbackSync(includeCloudDialogue: false)
                await gateway.refreshIncomingHandoffs(allowAutoReply: true)
                await gateway.macSlot?.refreshIncomingHandoffs(allowAutoReply: true)
                let trimmedId = handoffId.trimmingCharacters(in: .whitespacesAndNewlines)
                let targetHandoff: IOSHandoffItem? = trimmedId.isEmpty
                    ? gateway.allIncomingHandoffs.first
                    : gateway.allIncomingHandoffs.first(where: { $0.id == trimmedId })
                if let targetHandoff {
                    let ok = targetHandoff.isUnifiedRoundtripRequest
                        ? await chatViewModel.ingestCrossDeviceRoundtripMessage(targetHandoff, triggerReplyImmediately: false)
                        : await chatViewModel.continueFromCrossDeviceHandoffInCurrentConversation(targetHandoff)
                    if ok {
                        _ = await gateway.dismissIncomingHandoff(targetHandoff)
                        gateway.composerExecutionTarget = .local
                    }
                }
                await gateway.resumePendingRoundtripsIfNeeded()
                await gateway.macSlot?.resumePendingRoundtripsIfNeeded()
            }
        case .crossDeviceRelay:
            let gateway = MacGatewayStore.shared
            gateway.restorePairingIfNeeded()
            rootRouter.path = [.chat]
            Task { @MainActor in
                await gateway.triggerCrossDeviceFallbackSync(includeCloudDialogue: false)
                await gateway.refreshRelayInbox(targetSelf: true)
            }
        case .cloudDialogue:
            let gateway = MacGatewayStore.shared
            gateway.restorePairingIfNeeded()
            gateway.preferredMultiDeviceTab = .cloud
            rootRouter.path = [.settings, .macGateway]
        case .shareInbox(let handoffID):
            if let payload = AmberShareHandoffStore.shared?.consume(id: handoffID),
               let prefill = payload.formattedPrefillText {
                applySharePrefillToMainTimeline(prefill)
            }
        case .agentActivity(let target):
            pendingAgentActivityTarget = target
            pendingAgentActivityURL = nil
            Task { await openPendingAgentActivityIfReady() }
        case .shortcutCallback(let payload):
            IOSShortcutCallbackCoordinator.shared.deliver(payload)
        }
        guard pendingAppDeepLinkDestination == destination,
              pendingAppDeepLinkURL == sourceURL else { return }
        if let sourceURL {
            IOSDeepLinkInbox.shared.acknowledge(sourceURL)
        }
        pendingAppDeepLinkDestination = nil
        pendingAppDeepLinkURL = nil
    }

    static func openGatewayBoard(role: MacGatewayEndpointRole, router: RouterPath, gatewayStore: MacGatewayStore) {
        let slot = gatewayStore.slot(for: role)
        slot.restorePairingIfNeeded()
        if slot.connection != nil {
            router.path = [.gatewayTasks(role)]
        } else {
            gatewayStore.preferredMultiDeviceTab = role == .cloud ? .cloud : .mac
            slot.notice = .init(text: slot.localized("请先配对发送这条通知的终端，再重新打开通知。"), isError: true)
            router.path = [.settings, .macGateway]
        }
    }

    @discardableResult
    static func routeProactiveSignal(
        signalId: String,
        router: RouterPath,
        gatewayStore: MacGatewayStore = .shared,
        proactiveStore: CloudProactiveStore = .shared,
        sendOpenedFeedback: (@MainActor (String) async -> Bool)? = nil
    ) -> Task<Void, Never>? {
        gatewayStore.restorePairingIfNeeded()
        guard gatewayStore.hasCloudConnection else {
            proactiveStore.pendingSignalId = nil
            gatewayStore.preferredMultiDeviceTab = .cloud
            gatewayStore.notice = .init(text: gatewayStore.localized("请先配对发送这条提醒的云端，再重新打开通知。"), isError: true)
            router.path = [.settings, .macGateway]
            return nil
        }
        router.path = [.chat]
        if !gatewayStore.isCloudMainDialogueSelected { gatewayStore.setCloudMainDialogueSelected(true) }
        // Both a notification and onOpenURL can reach here. A dismissed sheet may be reopened immediately.
        guard proactiveStore.pendingSignalId != signalId else { return nil }
        proactiveStore.pendingSignalId = signalId
        let feedbackSender = sendOpenedFeedback ?? { id in
            await proactiveStore.sendFeedback(signalId: id, action: .opened)
        }
        return Task { @MainActor in
            _ = await feedbackSender(signalId)
        }
    }

    private func consumePendingShareInboxIfAvailable() {
        guard didBootstrapConversations, pendingAppDeepLinkDestination == nil, pendingAgentActivityTarget == nil else { return }
        guard let payload = AmberShareHandoffStore.shared?.consumeLatestPending(),
              let prefill = payload.formattedPrefillText else { return }
        applySharePrefillToMainTimeline(prefill)
    }

    private func applySharePrefillToMainTimeline(_ prefill: String) {
        MacGatewayStore.shared.setCloudMainDialogueSelected(false)
        chatViewModel.inputText = AmberSharePayload.mergeIntoDraft(
            existingDraft: chatViewModel.inputText,
            incoming: prefill
        )
        rootRouter.path = [.chat]
        rootRouter.sharePrefillRevision &+= 1
    }

    /// Call only after the local conversation and (for activities) run have been verified.
    static func presentLocalTask(router: RouterPath, gatewayStore: MacGatewayStore) {
        if gatewayStore.isCloudMainDialogueSelected {
            gatewayStore.setCloudMainDialogueSelected(false)
        }
        gatewayStore.composerExecutionTarget = .local
        router.path = [.chat]
        router.localTaskPresentationRevision &+= 1
    }

    private func openPendingAgentActivityIfReady() async {
        guard didBootstrapConversations,
              let target = pendingAgentActivityTarget else { return }
        let sourceURL = pendingAgentActivityURL
        let conversationSelectionRevision = conversationStore.conversationSwitchedRevision

        guard let summary = conversationStore.allSummaries.first(where: {
            $0.id.toHexDashString().caseInsensitiveCompare(target.conversationId) == .orderedSame
        }) else {
            pendingAgentActivityTarget = nil
            pendingAgentActivityURL = nil
            if let sourceURL { IOSDeepLinkInbox.shared.acknowledge(sourceURL) }
            conversationStore.publishUserVisibleError(IOSUserVisibleError(
                title: IOSAppLocalization.string(
                    "无法打开任务",
                    defaultValue: "无法打开任务"
                ),
                message: String(
                    localized: "这段对话已被删除，请重新选择。",
                    table: "AppIntents"
                ),
                severity: .warning
            ))
            return
        }
        let ownsActivity = AgentLiveActivityController.shared.ownsActivity(
            runId: target.runId,
            conversationId: target.conversationId
        )
        let ownsRecordedRun = ownsActivity ? true : await chatViewModel
            .recordedAgentRunBelongsToConversation(
                runId: target.runId,
                conversationId: target.conversationId
            )
        guard pendingAgentActivityTarget == target,
              pendingAgentActivityURL == sourceURL else { return }
        guard conversationStore.conversationSwitchedRevision == conversationSelectionRevision else { return }
        guard ownsRecordedRun else { return }
        if !conversationStore.summaries.contains(where: { $0.id == summary.id }) {
            rootRouter.navigate(to: .subAgentConversation(id: summary.id.toHexDashString()))
            if let sourceURL { IOSDeepLinkInbox.shared.acknowledge(sourceURL) }
            pendingAgentActivityTarget = nil
            pendingAgentActivityURL = nil
            return
        }
        // A confirmation may already be resolved before a durable Watch
        // handoff is consumed. Its verified conversation remains a valid
        // destination; navigation never approves or resumes that old prompt.
        guard chatViewModel.prepareForConversationChange(to: summary.id) else { return }

        if conversationStore.currentConversation?.id != summary.id {
            guard await conversationStore.selectConversationIfAvailable(
                id: summary.id,
                commitIf: {
                    pendingAgentActivityTarget == target &&
                    conversationStore.conversationSwitchedRevision == conversationSelectionRevision
                }
            ) else { return }
        }
        guard pendingAgentActivityTarget == target,
              pendingAgentActivityURL == sourceURL else { return }
        guard conversationStore.currentConversation?.id == summary.id else { return }
        Self.presentLocalTask(router: rootRouter, gatewayStore: .shared)
        if let sourceURL {
            IOSDeepLinkInbox.shared.acknowledge(sourceURL)
        }
        pendingAgentActivityTarget = nil
        pendingAgentActivityURL = nil
    }
}

/// `withAppDestinations` 的依赖包：单栏栈与双栏的侧栏/详情栈各挂一次，共用同一份。
@MainActor
struct AppDestinationDependencies {
    let settingsStore: SettingsStore
    let providerRegistry: ProviderRegistryStore
    let sharedSettings: IOSSharedSettingsStore
    let conversationStore: IOSConversationStore
    let mcpConfigStore: IOSMcpConfigStore
    let permissionStore: IOSPermissionStore
    let documentStore: DocumentAccessStore
    let workspaceStore: IOSWorkspaceStore
    let systemPermissionCoordinator: IOSSystemPermissionCoordinator
    let localToolExecutor: IOSLocalToolExecutor
    let chatViewModel: ChatViewModel
    let councilChatViewModel: CouncilChatViewModelHolder
    let storeCoordinator: IOSStoreCoordinator
    let router: RouterPath
}

private extension View {
    func withAppDestinations(_ deps: AppDestinationDependencies) -> some View {
        withAppDestinations(
            settingsStore: deps.settingsStore,
            providerRegistry: deps.providerRegistry,
            sharedSettings: deps.sharedSettings,
            conversationStore: deps.conversationStore,
            mcpConfigStore: deps.mcpConfigStore,
            permissionStore: deps.permissionStore,
            documentStore: deps.documentStore,
            workspaceStore: deps.workspaceStore,
            systemPermissionCoordinator: deps.systemPermissionCoordinator,
            localToolExecutor: deps.localToolExecutor,
            chatViewModel: deps.chatViewModel,
            councilChatViewModel: deps.councilChatViewModel,
            storeCoordinator: deps.storeCoordinator,
            router: deps.router
        )
    }

    func withAppDestinations(
        settingsStore: SettingsStore,
        providerRegistry: ProviderRegistryStore,
        sharedSettings: IOSSharedSettingsStore,
        conversationStore: IOSConversationStore,
        mcpConfigStore: IOSMcpConfigStore,
        permissionStore: IOSPermissionStore,
        documentStore: DocumentAccessStore,
        workspaceStore: IOSWorkspaceStore,
        systemPermissionCoordinator: IOSSystemPermissionCoordinator,
        localToolExecutor: IOSLocalToolExecutor,
        chatViewModel: ChatViewModel,
        councilChatViewModel: CouncilChatViewModelHolder,
        storeCoordinator: IOSStoreCoordinator,
        router: RouterPath
    ) -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .home:
                let councilChatViewModel = councilChatViewModel.resolve()
                ConversationsView(
                    sharedSettings: sharedSettings,
                    chatViewModel: chatViewModel,
                    councilChatViewModel: councilChatViewModel
                )
            case .chat:
                ChatView(
                    settingsStore: settingsStore,
                    sharedSettings: sharedSettings,
                    localToolExecutor: localToolExecutor,
                    documentStore: documentStore,
                    workspaceStore: workspaceStore,
                    viewModel: chatViewModel
                )
            case .chatMessage(let anchor):
                ChatView(
                    settingsStore: settingsStore,
                    sharedSettings: sharedSettings,
                    localToolExecutor: localToolExecutor,
                    documentStore: documentStore,
                    workspaceStore: workspaceStore,
                    viewModel: chatViewModel,
                    initialMessageAnchor: anchor
                )
            case .search(let initialQuery):
                if sharedSettings.isCapabilityGateEnabled(.standaloneSearch) {
                    SearchView(initialQuery: initialQuery)
                } else {
                    CapabilityGateLockedView(gate: .standaloneSearch)
                }
            case .account:
                AccountView(sharedSettings: sharedSettings)
            case .settings:
                SettingsHomeView(settingsStore: settingsStore, sharedSettings: sharedSettings)
            case .appearance:
                AppearanceSettingsView(prepareGeneration: chatViewModel.prepareForThemeGeneration)
            case .language:
                LanguageSettingsView()
            case .displayFont:
                DisplayFontSettingsView(sharedSettings: sharedSettings)
            case .conversationStorage:
                ConversationStorageView(sharedSettings: sharedSettings)
            case .syncBackup:
                SyncBackupView(
                    sharedSettings: sharedSettings,
                    conversationStore: conversationStore,
                    hasActiveChatGeneration: { chatViewModel.hasActiveChatGeneration },
                    store: storeCoordinator
                )
            case .healthSummary:
                IOSHealthSummaryView()
            case .weather:
                IOSWeatherView()
            case .appleIntegrations:
                IOSAppleIntegrationsView(
                    systemPermissionCoordinator: systemPermissionCoordinator
                )
            case .multiDevice:
                AmberMultiDeviceSettingsView(
                    sharedSettings: sharedSettings,
                    conversationStore: conversationStore
                )
            case .appleWatch:
                AmberMultiDeviceSettingsView(
                    sharedSettings: sharedSettings,
                    conversationStore: conversationStore,
                    initialTab: .watch
                )
            case .macGateway:
                AmberMultiDeviceSettingsView(
                    sharedSettings: sharedSettings,
                    conversationStore: conversationStore
                )
            case .macTasks:
                MacTasksBoardView()
            case .collabCenter:
                MacTasksBoardView(initialFacet: .history)
            case .collabTask(let task):
                MacTasksBoardView(initialFacet: .history, task: task)
            case .gatewayTasks(let role):
                MacTasksBoardView(initialRole: role)
            case .phoneControl:
                IOSPhoneControlSettingsView(sharedSettings: sharedSettings)
            case .phoneAutomations:
                IOSPhoneAutomationLinesView(conversationStore: conversationStore)
            case .phoneSavedTasks:
                IOSPhoneControlSavedTasksView(sharedSettings: sharedSettings)
            case .subscription:
                IOSSubscriptionView(store: storeCoordinator)
            case .capabilities:
                ToolPermissionsView(
                    permissionStore: permissionStore,
                    documentStore: documentStore,
                    systemPermissionCoordinator: systemPermissionCoordinator,
                    localToolExecutor: localToolExecutor
                )
            case .memoryEdit(let recordId, let text, let scope, let pinned):
                MemoryEditView(recordId: recordId, initialText: text, initialScope: scope, initialPinned: pinned)
            case .memoryDocument(let relativePath, let title):
                MemoryDocumentView(relativePath: relativePath, displayTitle: title)
            case .memoryRecords:
                MemoryRecordsListView()
            case .memoryPollutedConversations:
                MemoryPollutedConversationsView()
            case .skills:
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    SkillsView(sharedSettings: sharedSettings)
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .skillAdd:
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    SkillAddView(sharedSettings: sharedSettings)
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .mcpServers:
                if sharedSettings.isCapabilityGateEnabled(.mcp) {
                    McpServersView(sharedSettings: sharedSettings, configStore: mcpConfigStore)
                } else {
                    CapabilityGateLockedView(gate: .mcp)
                }
            case .mcpImport:
                if sharedSettings.isCapabilityGateEnabled(.mcp) {
                    McpImportView(configStore: mcpConfigStore)
                } else {
                    CapabilityGateLockedView(gate: .mcp)
                }
            case .mcpAdd:
                if sharedSettings.isCapabilityGateEnabled(.mcp) {
                    McpAddView(configStore: mcpConfigStore)
                } else {
                    CapabilityGateLockedView(gate: .mcp)
                }
            case .skillDetail(let name, let dirName):
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    SkillDetailView(sharedSettings: sharedSettings, skillName: name, dirName: dirName)
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .recipeDetail(let name):
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    RecipeDetailView(recipeName: name)
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .recipes:
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    RecipesView()
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .plugins:
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    PluginsView()
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .pluginDetail(let id):
                if sharedSettings.isCapabilityGateEnabled(.skills) {
                    PluginDetailView(pluginId: id)
                } else {
                    CapabilityGateLockedView(gate: .skills)
                }
            case .execution:
                ExecutionSettingsView(sharedSettings: sharedSettings)
            case .executionTask(let id):
                ExecutionSettingsView(sharedSettings: sharedSettings, focusedTaskID: id)
            case .providers:
                ProvidersView(settingsStore: settingsStore, providerRegistry: providerRegistry, sharedSettings: sharedSettings)
            case .providerAdd:
                ProviderAddView(settingsStore: settingsStore, providerRegistry: providerRegistry, sharedSettings: sharedSettings)
            case .providerDetail(let id):
                ProviderDetailView(settingsStore: settingsStore, providerRegistry: providerRegistry, sharedSettings: sharedSettings, providerId: id)
            case .modelDefaults:
                ModelDefaultsView(
                    settingsStore: settingsStore,
                    sharedSettings: sharedSettings,
                    providerRegistry: providerRegistry
                )
            case .searchServices:
                SearchServicesView(sharedSettings: sharedSettings)
            case .searchProvider:
                SearchProviderView(sharedSettings: sharedSettings)
            case .cloudConfig:
                CloudConfigSettingsView(sharedSettings: sharedSettings)
            case .cloudProactiveCenter:
                CloudProactiveCenterView()
            case .proactiveAutomationSettings:
                ProactiveAutomationSettingsView()
            case .proceduralRules:
                ProceduralRulesSettingsView(sharedSettings: sharedSettings)
            case .ttsSettings:
                TTSSettingsView(sharedSettings: sharedSettings)
            case .miniApps:
                MiniAppListView()
            case .miniAppSettings:
                MiniAppSettingsView(sharedSettings: sharedSettings)
            case .miniAppRunner(let appId):
                MiniAppRunnerView(
                    appId: appId,
                    settingsStore: settingsStore,
                    sharedSettings: sharedSettings,
                    chatViewModel: chatViewModel
                )
            case .webMount:
                WebMountView()
            case .webMountSite(let site):
                WebMountSiteView(site: site)
            case .workspace:
                if sharedSettings.isCapabilityGateEnabled(.workspace) {
                    WorkspaceView(workspaceStore: workspaceStore)
                } else {
                    CapabilityGateLockedView(gate: .workspace)
                }
            case .memory:
                MemoryOverviewView(sharedSettings: sharedSettings)
            case .council:
                let councilChatViewModel = councilChatViewModel.resolve()
                CouncilChatRuntimeView(
                    settingsStore: settingsStore,
                    sharedSettings: sharedSettings,
                    providerRegistry: providerRegistry,
                    permissionStore: permissionStore,
                    viewModel: councilChatViewModel
                )
            case .subagents:
                SubAgentsView(sharedSettings: sharedSettings)
            case .subAgentRole(let name, let roleId):
                SubAgentRoleView(sharedSettings: sharedSettings, name: name, roleId: roleId)
            case .sandbox:
                if sharedSettings.isCapabilityGateEnabled(.remoteRuntime) {
                    RuntimeEnvironmentView(settingsStore: settingsStore, sharedSettings: sharedSettings, permissionStore: permissionStore)
                } else {
                    CapabilityGateLockedView(gate: .remoteRuntime)
                }
            case .subAgentConversation(let id):
                SubAgentConversationView(
                    conversationId: id,
                    sharedSettings: sharedSettings,
                    workspaceStore: workspaceStore,
                    chatViewModel: chatViewModel
                )
            case .toolPermissions:
                PermissionsApprovalView(
                    permissionStore: permissionStore,
                    documentStore: documentStore,
                    systemPermissionCoordinator: systemPermissionCoordinator,
                    sharedSettings: sharedSettings,
                    settingsStore: settingsStore,
                    mcpConfigStore: mcpConfigStore
                )
            }
        }
    }
}

// Re-enable iOS's interactive pop (edge-swipe-to-go-back) gesture app-wide. NavigationStack pages
// hide the nav bar and draw a custom back button (`navigationBarBackButtonHidden(true)` +
// `toolbar(.hidden, for: .navigationBar)`), which otherwise loses the default swipe-back.
//
// iOS 26 changed the gate: a navigation controller now owns two recognizers —
// `interactivePopGestureRecognizer` (leading screen edge) and the new
// `interactiveContentPopGestureRecognizer` (whole content area) — and when the bar is hidden,
// UIKit vetoes touches through private delegate hooks (`_gestureRecognizer:shouldReceiveTouch:`)
// implemented on SwiftUI's UIKitNavigationController itself. Installing the controller as the
// delegate therefore still loses the swipe. This delegate object implements none of those
// private hooks, so the veto is skipped and the public `gestureRecognizerShouldBegin` decides.
final class IOSInteractivePopGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var navigationController: UINavigationController?

    /// iOS 26 的 content-pop 覆盖整个内容区；只放行起点在左缘带内的手势，
    /// 保持经典边缘返回的范围，避免劫持代码块、表格等页面内横向滚动。
    private static let leadingEdgeBandWidth: CGFloat = 44

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let navigationController, navigationController.viewControllers.count > 1 else {
            return false
        }
        if #available(iOS 26.0, *),
           gestureRecognizer === navigationController.interactiveContentPopGestureRecognizer,
           let pan = gestureRecognizer as? UIPanGestureRecognizer,
           let container = pan.view {
            let startX = pan.location(in: container).x - pan.translation(in: container).x
            return startX <= Self.leadingEdgeBandWidth
        }
        return true
    }
}

extension UINavigationController {
    private static var interactivePopDelegateKey: UInt8 = 0

    private var interactivePopDelegate: IOSInteractivePopGestureDelegate {
        if let existing = objc_getAssociatedObject(self, &Self.interactivePopDelegateKey) as? IOSInteractivePopGestureDelegate {
            return existing
        }
        let delegate = IOSInteractivePopGestureDelegate()
        delegate.navigationController = self
        objc_setAssociatedObject(self, &Self.interactivePopDelegateKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return delegate
    }

    override open func viewDidLoad() {
        super.viewDidLoad()
        installInteractivePopGestureDelegateIfNeeded()
    }

    // Recognizers can be (re)attached after viewDidLoad under SwiftUI; re-apply on layout passes.
    override open func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        installInteractivePopGestureDelegateIfNeeded()
    }

    private func installInteractivePopGestureDelegateIfNeeded() {
        if let edge = interactivePopGestureRecognizer, edge.delegate !== interactivePopDelegate {
            edge.delegate = interactivePopDelegate
        }
        if #available(iOS 26.0, *),
           let content = interactiveContentPopGestureRecognizer,
           content.delegate !== interactivePopDelegate {
            content.delegate = interactivePopDelegate
        }
    }
}
