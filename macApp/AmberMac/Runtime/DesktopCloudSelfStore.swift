import AppKit
import CryptoKit
import Foundation
@preconcurrency import GatewayCore
import Observation


/// The caller selects the delivery path before writing. Only a delegated attachment retry can revise a reply.
enum DesktopRemoteDelivery {
    case rawReturn(String, succeeded: Bool = true)
    case rawCall(id: String, succeeded: Bool)
    case delegation(String)
    case committed(DesktopCollabDelivery, key: String, receipt: String?, succeeded: Bool)

    var messageID: String {
        switch self {
        case .rawReturn(let key, _): "handoff:return:\(key)"
        case .rawCall(let id, _): "device_call:\(id)"
        case .delegation(let key): key
        case .committed(_, let key, _, _): key
        }
    }

    var receiptID: String? {
        switch self {
        case .rawCall(let id, _): "device-call:\(id)"
        case .rawReturn: messageID
        case .delegation: nil
        case .committed(_, _, let receipt, _): receipt
        }
    }
}

// MARK: - Store

/// Owns the outbound cloud pairing (Mac → cloud host), connection state, and the
/// configuration import pipeline. Independent of the local `DesktopGateway` server slot:
/// different state, different Keychain item, different client.
@MainActor @Observable final class DesktopCloudSelfStore {
    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    private static let connectionKey = "desktop.cloudSelf.connection.v1"
    private static let tokenKey = "cloudSelf.deviceToken"
    private static let cleanupKey = "desktop.cloudSelf.credentialCleanupPending"
    static let deviceName = Host.current().localizedName ?? "Mac"

    private(set) var connection: DesktopCloudConnection?
    private var credentialCleanupPending = false {
        didSet { defaults.set(credentialCleanupPending, forKey: Self.cleanupKey) }
    }
    var credentialCleanupError: String? {
        credentialCleanupPending ? "已断开连接，但未能从本机钥匙串删除云端凭据。" : nil
    }
    private(set) var status: DesktopCloudStatus?
    /// nil until the first refresh after launch or pairing.
    private(set) var isReachable: Bool?
    private(set) var isBusy = false
    private(set) var isRefreshing = false
    /// Remote config snapshot; nil until fetched. Never contains secret values.
    private(set) var remoteConfig: DesktopCloudRemoteConfig? {
        didSet {
            if let remoteConfig { deviceToolConsent.observeMailDestination(remoteConfig.mailModelDestination) }
        }
    }
    private(set) var remoteConfigError: String?
    private(set) var dialogueSession: DesktopCloudDialogueSession?
    private(set) var proactiveSummary: DesktopCloudProactiveSummary?
    private(set) var storylinePage: DesktopCloudStorylinePage?
    @ObservationIgnored private var proactiveGeneration = 0

    var storylines: [DesktopCloudStoryline] { storylinePage?.storylines ?? proactiveSummary?.storylines ?? [] }

    var proactiveCards: [DesktopProactiveCard] {
        // Both endpoints return the same pool. Unioning snapshots revives an archived card.
        let notes = storylinePage?.silentNotes ?? proactiveSummary?.silentNotes ?? []
        var seen = dialogueSession?.dismissedSignalIds ?? []
        let silent = notes.compactMap(\.card).map { $0.applying(dialogueSession?.noteViews[$0.signalId]) }
        return ((dialogueSession?.proactiveCards ?? []) + silent).filter { seen.insert($0.signalId).inserted }
    }

    private(set) var isUpdatingHeartbeat = false
    private(set) var heartbeatError: String?
    private(set) var isImporting = false
    private(set) var isSoulSyncing = false
    /// Procedural rule cards managed on the paired daemon (`GET /v2/rules`).
    private(set) var rules: [DesktopProceduralRule] = []
    private(set) var rulesError: String?
    private(set) var ruleSoulRedirectNotice: String?
    private(set) var isRefreshingRules = false
    private(set) var isMutatingRule = false
    private(set) var mutatingRuleId: String?
    /// Single-scan pairing QR issued for onboarding a new phone with encrypted bootstrap sync.
    var issuedPairingTicket: DesktopIssuedPairingTicket?
    private(set) var isIssuingPairing = false
    private(set) var pairingIssueError: String?
    /// Names of secret slots the cloud confirmed after the last upload.
    private(set) var lastConfiguredSecrets: Set<String>?
    /// Wave 1 Amber Drop inbox items & paired device capabilities snapshot.
    var relayInboxItems: [RelayItemMetadata] = []
    var isRefreshingRelay = false
    var relayError: String?
    enum DeviceListState { case idle, loading, loaded, failed }
    var deviceListState: DeviceListState = .idle
    @ObservationIgnored var fetchingRoster = false
    @ObservationIgnored var rosterRevision = 0
    var removingDeviceID: String?
    var pairedDevicesCapabilities: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot] = [] {
        didSet {
            var names: [String: String] = [:]
            for device in pairedDevicesCapabilities {
                let trimmed = device.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    names[device.deviceId] = trimmed
                }
            }
            DesktopToolActivity.updateKnownDeviceNames(names, localDeviceID: connection?.deviceId)
        }
    }
    /// Wave 2 Approve Anywhere, Live Presence, Unified Sync, Remote Screen Peek & Handoff state.
    var pendingCrossDeviceApprovals: [DesktopPendingApprovalItem] = []
    var busyCrossDeviceApprovalIds: Set<String> = []
    @ObservationIgnored var approvalRefreshGeneration = 0
    @ObservationIgnored var handoffRefreshGeneration = 0
    var shareLiveDevicePresenceEnabled: Bool = false
    @ObservationIgnored var lastLivePresencePushAt: Date? = nil
    @ObservationIgnored var lastLivePresenceState: String? = nil
    @ObservationIgnored var livePresenceMutation: Task<Bool, Never>?
    var incomingHandoffs: [HandoffItem] = []
    /// Plan A Phase 1: Real-time device events consumer & passive session checkpoints.
    var peerSessionCheckpoints: [DeviceSessionCheckpoint] = []
    var dismissedCheckpointKeys: Set<String> = []
    @ObservationIgnored var acceptingCheckpointKeys: Set<String> = []
    var deviceEventSeq: Int64 = 0
    var deviceEventsSupported: Bool = true
    var deviceCheckpointsSupported: Bool = true
    @ObservationIgnored var deviceEventLoopTask: Task<Void, Never>?
    @ObservationIgnored var checkpointUploadTask: Task<Void, Never>?
    @ObservationIgnored var lastUploadedCheckpoint: (request: DeviceSessionCheckpointPutRequest, expiresAtMs: Int64)?
    @ObservationIgnored var activeConversationContinuityProvider: (@MainActor (_ conversationId: String?, _ pendingTask: String?) -> HandoffContinuityPacket?)? = nil
    @ObservationIgnored var activeConversationRecentContextProvider: (@MainActor (_ conversationId: String?, _ limit: Int) async -> [CrossDeviceHandoffMessage])? = nil
    @ObservationIgnored var activeRoundtripResumeHandler: (@MainActor () async -> Void)? = nil
    var remoteScreenPeekImageData: Data? = nil
    var remoteScreenPeekDeviceID: String? = nil
    var activeRemoteScreenCardID: String? = nil
    var remoteScreenPeekDeviceName: String? = nil
    var remoteScreenPeekStatus: String? = nil
    var isPeekingRemoteScreen: Bool = false
    var isSyncingUnifiedData: Bool = false
    @ObservationIgnored var todoSyncTask: Task<Bool, Never>?
    var lastUnifiedSyncAt: Date? = nil
    var lastUnifiedSyncSummary: String? = nil
    @ObservationIgnored weak var boundPersonalTodoStore: DesktopPersonalTodoStore?
    @ObservationIgnored weak var boundAgentNotes: DesktopAgentNotesStore?
    @ObservationIgnored private var syncingArchiveClient: DesktopCloudClient?
    private(set) var archiveSyncFailed = false
    @ObservationIgnored var activeConversationHandoffProvider: (@MainActor () -> HandoffCreateRequest?)? = nil
    @ObservationIgnored var activeConversationFullHandoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?, _ conversationId: String?, _ kind: DesktopHandoffKind) async -> CrossDeviceHandoffCreateRequest?)? = nil
    /// P0 Cross-Device Unified Contract state (404 degradation, inbox polling, recent activities, card insertion).
    var cloudFeatureAvailability = CrossDeviceCloudFeatureAvailability()
    var unifiedIncomingHandoffs: [DesktopUnifiedHandoffItem] = []
    var recentCallReceipts: [CrossDeviceInboxCallReceipt] = []
    @ObservationIgnored var lastCrossDeviceInboxCursorMs: Int64 = 0
    @ObservationIgnored var crossDeviceInboxPollingTask: Task<Void, Never>?
    @ObservationIgnored var crossDeviceInboxPollInFlight = false
    @ObservationIgnored weak var localDialogueCoordinator: DesktopMacDialogueCoordinator?
    @ObservationIgnored var delegatedResultsPollInFlight = false

    @ObservationIgnored var activeCrossDeviceCardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil
    @ObservationIgnored var activeCrossDeviceCardStatusUpdater: (@MainActor (String, CrossDeviceCard.Status) async -> Void)? = nil
    @ObservationIgnored var approvalForegroundCheck: (@MainActor () -> Bool)? = nil
    @ObservationIgnored var approvalBiometricVerifier: (@MainActor (DesktopPendingApprovalItem) async -> Bool)? = nil
    /// Phase 2 Cross-Device state (SSE, LAN Accel, Mac->Cloud bridge, Orchestration, F-lite video cards, return_result).
    var phase2FeatureAvailability = DesktopCloudPhase2FeatureAvailability()
    var sseState: DesktopCloudEventStreamClient.ConnectionState = .stopped
    var liveDialogueProcessText: String? = nil
    @ObservationIgnored var eventStreamClient: DesktopCloudEventStreamClient?
    @ObservationIgnored var sseFallbackTimerTask: Task<Void, Never>?
    @ObservationIgnored var lanAccelServer: DesktopLanAccelServer?
    @ObservationIgnored var macCloudBridge: DesktopCloudMacBridge?
    @ObservationIgnored var notifications: DesktopNotifications?
    @ObservationIgnored var activeScreenVideoCardInserter: (@MainActor (CrossDeviceCard, DesktopScreenCardVideoPayload, String?) async -> Bool)? = nil
    @ObservationIgnored var activeOrchestrationCardInserter: (@MainActor (DesktopOrchestrationCard, String?) async -> Bool)? = nil
    var unreadCollabTasks = Set<String>()
    var pendingCollabTasks = Set<String>()
    @ObservationIgnored var syncingCollabCenter = false
    @ObservationIgnored var summarizingDeliveries = Set<String>()
    @ObservationIgnored var collabSummarizer: (@MainActor (String) async throws -> String)?
    @ObservationIgnored var collabAnchor: (@MainActor (UUID) -> DesktopMessageOriginRef?)?
    let collabStorage: (any DesktopCollabStorage)?
    @ObservationIgnored var recoveringDeliveries = false
    // Process-local counts only. No message, device or conversation identifiers.
    @ObservationIgnored var deliveryCounts = (report_start: 0, final_visible_insert: 0, duplicate_suppressed: 0)
    @ObservationIgnored var writingCallIds = Set<String>()
    @ObservationIgnored var activeReturnResultHandoffHandler: (@MainActor (DesktopUnifiedHandoffItem) async -> Bool)? = nil
    @ObservationIgnored var activeReturnResultConversationBusy: (@MainActor (String) -> Bool)? = nil
    @ObservationIgnored var pendingReturnResultHandoffsByConversation: [String: [DesktopUnifiedHandoffItem]] = [:]
    @ObservationIgnored var flushingReturnResultConversations: Set<String> = []
    @ObservationIgnored var returnHandoffsInFlight: Set<String> = []
    @ObservationIgnored var activeIncomingHandoffAutoAcceptor: (@MainActor (DesktopUnifiedHandoffItem) async -> Bool)? = nil
    @ObservationIgnored var activeRemoteAssistantMessageInserter: (@MainActor (_ delivery: DesktopRemoteDelivery, _ sourceLabel: String, _ text: String, _ images: [DesktopMessageImage], _ conversationId: String?) async -> Bool)? = nil
    @ObservationIgnored var activeOrchestrationsByConversation: [String: DesktopOrchestrationCard] = [:]
    @ObservationIgnored var localScreenRecorder: DesktopScreenRecorder = DesktopScreenRecorder()
    @ObservationIgnored var activeCloudToken: String? = nil
    private(set) var pendingPairing: DesktopCloudPairingPayload?
    var notice: Notice?

    let deviceToolConsent: DesktopDeviceToolConsentStore
    private(set) var deviceToolLoop: DesktopCloudDeviceToolLoop?
    @ObservationIgnored var client: DesktopCloudClient?
    var activeCloudClient: DesktopCloudClient? { client }
    @discardableResult
    func handleWave2Error(_ error: Error, for expectedClient: DesktopCloudClient) -> Bool {
        guard client === expectedClient else { return false }
        return forgetIfRevoked(error)
    }
    @ObservationIgnored private var sync: (any DesktopCloudConfigSync)?
    @ObservationIgnored private var rulesSync: (any DesktopCloudRulesSync)?
    @ObservationIgnored private var pairingBootstrapSync: (any DesktopCloudPairingBootstrapSync)?
    @ObservationIgnored private let soulCoordinator: DesktopCloudSoulCoordinator?
    @ObservationIgnored private let memoryCoordinator: DesktopCloudMemoryCoordinator?
    @ObservationIgnored private let makeDeviceToolTransport: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudDeviceToolTransport)?
    @ObservationIgnored private let autoStartDeviceToolLoop: Bool
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var rulesGeneration = 0
    @ObservationIgnored private var statusGeneration = 0
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let tokens: any DesktopCloudTokenStore
    @ObservationIgnored private let settings: DesktopSettings
    @ObservationIgnored private let searchSettings: DesktopSearchSettings
    /// Builds the config sync from the paired client; injectable so tests never touch TLS/JWE.
    @ObservationIgnored private let makeSync: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudConfigSync)?
    @ObservationIgnored private let makeSoulSync: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudSoulSync)?
    @ObservationIgnored private let makeMemorySync: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudMemorySync)?
    @ObservationIgnored private let makeRulesSync: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudRulesSync)?
    @ObservationIgnored private let makePairingBootstrapSync: @Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudPairingBootstrapSync)?

    var lastSoulSyncError: String? { soulCoordinator?.lastSyncError }
    var lastMemorySyncError: String? { memoryCoordinator?.lastSyncError }
    var currentMemoryRevForContinuity: Int64? {
        let local = memoryCoordinator?.memoryCursor ?? 0
        let remote = status?.memoryRev ?? 0
        let best = max(local, remote)
        return best > 0 ? best : status?.memoryRev
    }
    var currentSoulRevForContinuity: Int64? {
        let local = soulCoordinator?.syncedRevision ?? 0
        let remote = status?.soulRevision ?? 0
        let best = max(local, remote)
        return best > 0 ? best : status?.soulRevision
    }
    @ObservationIgnored let chatSync = DesktopChatSync()

    func syncKey(_ name: String) -> String {
        guard let connection else { return name }
        return "\(name).\(connection.gatewayId).\(connection.deviceId)"
    }

    var cloudChatSyncEnabled: Bool {
        access(keyPath: \.cloudChatSyncEnabled)
        return connection != nil && defaults.bool(forKey: syncKey("cloudChatSyncEnabled"))
    }

    func setChatSync(_ enabled: Bool) {
        guard connection != nil, enabled != cloudChatSyncEnabled else { return }
        withMutation(keyPath: \.cloudChatSyncEnabled) {
            defaults.set(enabled, forKey: syncKey("cloudChatSyncEnabled"))
        }
        if enabled { chatSync.schedule(self) } else { chatSync.stop() }
    }

    private func clearCloudSync() {
        chatSync.stop()
        memoryCoordinator?.detach(clearCursorForGateway: connection?.gatewayId)
        guard connection != nil else { return }
        for key in ["cloudChatSyncEnabled", "chat.cursor", "chat.initialLatest", "chat.pending", "chat.backfilled",
                    "chat.accepted", "chat.acceptedReconciled", "cloudFullMemorySyncEnabled", "cloudFullMemoryCursor", "cloudFullMemoryReconciled"] {
            defaults.removeObject(forKey: syncKey(key))
        }
    }

    var cloudFullMemorySyncEnabled: Bool { memoryCoordinator?.fullSyncEnabled ?? false }
    func setFullMemorySync(_ enabled: Bool) { memoryCoordinator?.setFullSyncEnabled(enabled) }
    var isMemorySyncEnabled: Bool { memoryCoordinator?.isMemorySyncEnabled ?? true }
    var hasAnyMemorySyncEnabled: Bool { isMemorySyncEnabled || cloudFullMemorySyncEnabled }
    var isMemorySyncing = false

    func setMemorySyncEnabled(_ enabled: Bool) {
        memoryCoordinator?.setMemorySyncEnabled(enabled)
    }

    func syncMemoryNow() async {
        guard let memoryCoordinator, connection != nil else { return }
        isMemorySyncing = true
        defer { isMemorySyncing = false }
        await memoryCoordinator.syncMemory(trigger: .manualRefresh, remoteRevHint: nil)
    }

    var chatDestinations: String? {
        guard let connection, client != nil, isReachable == true || sseState == .connected else { return nil }
        let peers = pairedDevicesCapabilities.filter { $0.live && $0.deviceId != connection.deviceId }
        let canDelegate = remoteConfig.map { $0.model.keyConfigured || $0.model.siwcConfigured } ?? true
        return ChatTurnGuidance.destinations(cloud: canDelegate, relay: true, peerPlatforms: peers.map(\.platform))
    }

    var hasActiveDeviceConnectors: Bool {
        connection != nil && deviceToolConsent.anyEnabled && (deviceToolLoop?.isRunning == true)
    }

    init(
        settings: DesktopSettings,
        searchSettings: DesktopSearchSettings,
        soulStore: DesktopAgentSoulStore? = nil,
        calendarService: (any DesktopCalendarService)? = nil,
        conversationStorage: (any DesktopConversationStorage)? = nil,
        knowledgeStore: DesktopKnowledgeStore? = nil,
        defaults: UserDefaults = .standard,
        tokens: any DesktopCloudTokenStore = DesktopCloudKeychainTokens(),
        makeSync: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudConfigSync)?)? = nil,
        makeSoulSync: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudSoulSync)?)? = nil,
        makeMemorySync: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudMemorySync)?)? = nil,
        makeRulesSync: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudRulesSync)?)? = nil,
        makePairingBootstrapSync: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudPairingBootstrapSync)?)? = nil,
        makeDeviceToolTransport: (@Sendable (DesktopCloudClient, DesktopCloudConnection) -> (any DesktopCloudDeviceToolTransport)?)? = nil,
        autoStartDeviceToolLoop: Bool = false
    ) {
        self.collabStorage = conversationStorage as? any DesktopCollabStorage
        self.settings = settings
        self.searchSettings = searchSettings
        self.defaults = defaults
        self.tokens = tokens
        self.autoStartDeviceToolLoop = autoStartDeviceToolLoop
        self.shareLiveDevicePresenceEnabled = defaults.bool(forKey: Self.shareLivePresenceKey)
        self.deviceToolConsent = DesktopDeviceToolConsentStore(defaults: defaults)
        self.soulCoordinator = soulStore.map { DesktopCloudSoulCoordinator(soulStore: $0, defaults: defaults) }
        self.memoryCoordinator = knowledgeStore.map {
            DesktopCloudMemoryCoordinator(knowledgeStore: $0, defaults: defaults, enableNetworkMonitor: autoStartDeviceToolLoop)
        }
        let kidStore = DesktopCloudPinnedKidStore(defaults: defaults)
        self.makeSoulSync = makeSoulSync ?? { client, _ in
            DesktopCloudClientSoulSync(client: client)
        }
        self.makeMemorySync = makeMemorySync ?? { client, _ in
            DesktopCloudClientMemorySync(client: client)
        }
        self.makeSync = makeSync ?? { client, connection in
            DesktopCloudClientConfigSync(client: client, connection: connection, kidStore: kidStore)
        }
        self.makeRulesSync = makeRulesSync ?? { client, _ in
            DesktopCloudClientRulesSync(client: client)
        }
        self.makePairingBootstrapSync = makePairingBootstrapSync ?? { client, connection in
            DesktopCloudClientPairingBootstrapSync(client: client, connection: connection)
        }
        self.makeDeviceToolTransport = makeDeviceToolTransport ?? { client, _ in client }
        let executor = DesktopDeviceToolExecutor(
            consentStore: self.deviceToolConsent,
            calendarService: calendarService,
            conversationStorage: conversationStorage,
            knowledgeStore: knowledgeStore
        )
        self.deviceToolLoop = DesktopCloudDeviceToolLoop(executor: executor, onRevoked: { [weak self] in
            self?.forget()
            self?.notice = Notice(text: DesktopCloudError.unauthorized.localizedDescription, isError: true)
        })
        deviceToolLoop?.onTaskAccepted = { [weak self] in self?.recordDeliveryActivity("execute_start") }
        executor.uploadScreen = { [weak self] targetDeviceId, data in
            guard let client = self?.activeCloudClient else { throw DesktopCloudError.invalidResponse }
            let item = try await client.createRelayItem(.init(kind: "image", targetDeviceId: targetDeviceId,
                targetPlatform: nil, mimeType: "image/jpeg", filename: "mac-screen.jpg", text: nil,
                dataBase64: data.base64EncodedString(), ttlSeconds: 900))
            return item.id
        }
        executor.uploadRelayMedia = { [weak self] targetDeviceId, kind, mimeType, filename, data, taskId in
            guard let client = self?.activeCloudClient else { throw DesktopCloudError.invalidResponse }
            let item = try await client.createRelayItem(.init(
                kind: kind,
                targetDeviceId: targetDeviceId,
                targetPlatform: nil,
                mimeType: mimeType,
                filename: filename,
                text: nil,
                dataBase64: data.base64EncodedString(),
                ttlSeconds: 900
            ), taskId: taskId)
            return item.id
        }
        if let data = defaults.data(forKey: Self.connectionKey),
           let saved = try? JSONDecoder().decode(DesktopCloudConnection.self, from: data),
           let token = tokens.load(key: Self.tokenKey) {
            connection = saved
            install(saved, token: token)
        } else {
            credentialCleanupPending = defaults.bool(forKey: Self.cleanupKey)
        }
    }

    private func install(_ connection: DesktopCloudConnection, token: String) {
        let client = DesktopCloudClient(addrs: connection.addrs, port: connection.port,
                                        fingerprint: connection.fingerprint, token: token) { [weak self] data in
            guard self?.connection == connection else { return }
            self?.retainUnsupported(data)
        }
        isRefreshing = false
        isRefreshingRules = false
        isMutatingRule = false
        mutatingRuleId = nil
        isIssuingPairing = false
        pairingIssueError = nil
        rules = []
        rulesError = nil
        issuedPairingTicket = nil
        ruleSoulRedirectNotice = nil
        dialogueSession?.invalidate()
        let dialogue = DesktopCloudDialogueSession(client: client, connection: connection)
        dialogue.voiceSettings = settings
        dialogue.onRevoked = { [weak self] in _ = self?.handleWave2Error(DesktopCloudError.unauthorized, for: client) }
        dialogue.onNotesRestored = { [weak self] ids in
            guard let self, self.client === client else { return }
            do { try self.boundAgentNotes?.restoreCloudNotes(ids, gateway: connection.gatewayId) }
            catch { self.archiveSyncFailed = true }
        }
        dialogue.onProactiveMessage = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.client === client else { return }
                await self.refreshProactiveSummary()
            }
        }
        dialogue.onApprovalEvent = { [weak self] id, resolved in
            guard let self, self.client === client else { return }
            if resolved {
                self.approvalRefreshGeneration += 1
                self.pendingCrossDeviceApprovals.removeAll { $0.id == id }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, self.client === client else { return }
                    await self.refreshPendingCrossDeviceApprovals()
                }
            }
        }
        dialogueSession = dialogue
        pendingCrossDeviceApprovals = []
        busyCrossDeviceApprovalIds = []
        incomingHandoffs = []
        peerSessionCheckpoints = []
        dismissedCheckpointKeys = []
        deviceEventSeq = 0
        deviceEventsSupported = true
        deviceCheckpointsSupported = true
        deviceEventLoopTask?.cancel()
        deviceEventLoopTask = nil
        checkpointUploadTask?.cancel()
        checkpointUploadTask = nil
        lastUploadedCheckpoint = nil
        remoteScreenPeekImageData = nil
        remoteScreenPeekDeviceID = nil
        activeRemoteScreenCardID = nil
        remoteScreenPeekStatus = nil
        remoteScreenPeekDeviceName = nil
        isPeekingRemoteScreen = false
        todoSyncTask?.cancel()
        todoSyncTask = nil
        lastLivePresencePushAt = nil
        lastLivePresenceState = nil
        proactiveSummary = nil
        storylinePage = nil
        heartbeatError = nil
        isUpdatingHeartbeat = false
        self.client = client
        unreadCollabTasks.removeAll()
        pendingCollabTasks.removeAll()
        Task { [weak self] in await self?.refreshCollabUnread() }
        archiveSyncFailed = false
        fetchingRoster = false
        removingDeviceID = nil
        deviceListState = .idle
        pairedDevicesCapabilities = []
        self.activeCloudToken = token
        self.sync = makeSync(client, connection)
        self.rulesSync = makeRulesSync(client, connection)
        self.pairingBootstrapSync = makePairingBootstrapSync(client, connection)
        soulCoordinator?.attach(gatewayId: connection.gatewayId, sync: makeSoulSync(client, connection))
        memoryCoordinator?.attach(gatewayId: connection.gatewayId, deviceId: connection.deviceId, sync: makeMemorySync(client, connection))
        let onUnauthorized: () -> Void = { [weak self] in
            _ = self?.handleWave2Error(DesktopCloudError.unauthorized, for: client)
        }
        soulCoordinator?.onUnauthorized = onUnauthorized
        if let soulCoordinator {
            let initialSync = Task { @MainActor [weak self] in
                guard self?.client === client else { return }
                await soulCoordinator.reconcile(trigger: .launch, remoteRevisionHint: nil)
            }
            dialogue.awaitInitialSoul = { await initialSync.value }
            dialogue.onSoulRevision = { [weak self] revision in
                guard self?.client === client, revision != soulCoordinator.syncedRevision else { return }
                await soulCoordinator.reconcile(trigger: .statusHint, remoteRevisionHint: revision)
            }
        }
        memoryCoordinator?.onUnauthorized = onUnauthorized
        chatSync.schedule(self)
        if autoStartDeviceToolLoop, let transport = makeDeviceToolTransport(client, connection) {
            deviceToolLoop?.attach(transport: transport)
            startPhase2Services(connection: connection, token: token)
        }
    }

    // MARK: - Pairing

    /// Deep link or paste entry. Pairing still needs an explicit fingerprint confirmation.
    func receivePairingLink(_ link: String) {
        guard !isBusy else { return }
        guard !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            notice = Notice(text: "请粘贴云端生成的配对链接", isError: true)
            return
        }
        guard let payload = DesktopCloudPairingPayload.parse(link) else {
            notice = Notice(text: "配对链接无效，请复制云端生成的完整链接", isError: true)
            return
        }
        pendingPairing = payload
        notice = nil
    }

    func pasteLinkFromClipboard() {
        guard !isBusy else { return }
        let pasteboard = NSPasteboard.general
        let link = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL) ?? ""
        guard !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            notice = Notice(text: "剪贴板里没有配对链接，可在下方粘贴链接", isError: true)
            return
        }
        receivePairingLink(link)
    }

    func cancelPairing() {
        guard !isBusy else { return }
        pendingPairing = nil
        notice = nil
    }

    func confirmPairing() async {
        guard let payload = pendingPairing, !isBusy else { return }
        isBusy = true
        notice = nil
        defer { isBusy = false }
        let pairingClient = DesktopCloudClient(addrs: payload.addrs, port: payload.port, fingerprint: payload.fp, token: nil)
        do {
            // This Mac manages the remote settings. Only a credential importer needs a JWE.
            let response = try await pairingClient.pair(
                secret: payload.s,
                deviceName: Self.deviceName,
                requestBootstrapSync: true
            )
            guard response.gatewayId == payload.id else { throw DesktopCloudError.invalidResponse }
            let importKey = response.bootstrap?.importKey
            let pins = DesktopCloudPinnedKidStore(defaults: defaults)
            if let importKey {
                _ = try importKey.validatedKey(gatewayId: response.gatewayId, deviceId: response.deviceId)
                if let previous = pins.kid(forGateway: response.gatewayId), previous != importKey.kid {
                    throw DesktopCloudError.importKeyChanged
                }
            }
            guard tokens.store(key: Self.tokenKey, value: response.token) else {
                notice = Notice(text: "无法把配对凭据写入钥匙串", isError: true)
                return
            }
            credentialCleanupPending = false
            let saved = DesktopCloudConnection(gatewayId: response.gatewayId, name: response.gatewayName,
                addrs: payload.addrs, port: payload.port, fingerprint: payload.fp, deviceId: response.deviceId)
            if let importKey { pins.pin(importKey.kid, forGateway: saved.gatewayId) }
            defaults.set(try? JSONEncoder().encode(saved), forKey: Self.connectionKey)
            if connection != saved { clearCloudSync() }
            connection = saved
            install(saved, token: response.token)
            if let bootstrap = response.bootstrap {
                if let dto = bootstrap.configuration, dto.gatewayId == saved.gatewayId {
                    remoteConfig = DesktopCloudClientConfigSync.mapRemoteConfig(dto)
                    remoteConfigError = nil
                }
                if let activeRules = bootstrap.activeRules {
                    rules = activeRules
                    rulesError = nil
                }
            }
            pendingPairing = nil
            notice = nil
            await refreshPairedDevicesCapabilities()
            guard connection == saved else { return }
            await refresh()
        } catch {
            notice = Notice(text: error.localizedDescription, isError: true)
        }
    }

    @discardableResult func unpair() async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        let previousClient = client
        forget()
        // Best effort: if the cloud is unreachable the device stays listed there until revoked server-side.
        // 401 means the cloud already dropped this device, which is the outcome we wanted.
        var reached = previousClient != nil
        do {
            try await previousClient?.unpair()
        } catch DesktopCloudError.unauthorized {
        } catch {
            reached = false
        }
        notice = reached ? nil : Notice(text: "云端当前不可达，请在云端核对并移除此设备。", isError: false)
        return reached
    }

    func retryCredentialCleanup() {
        guard credentialCleanupPending, connection == nil, !isBusy else { return }
        credentialCleanupPending = !tokens.delete(key: Self.tokenKey)
    }

    // MARK: - Status & remote config

    func refresh() async {
        guard let client else { return }
        statusGeneration += 1
        let generation = statusGeneration
        isRefreshing = true
        defer {
            if self.client === client, generation == statusGeneration {
                isRefreshing = false
            }
        }
        do {
            let latest = try await client.status()
            guard self.client === client, generation == statusGeneration else { return }
            status = latest
            isReachable = true
            await soulCoordinator?.reconcile(remoteRevisionHint: latest.soulRevision)
            guard self.client === client else { return }
            chatSync.schedule(self)
            await memoryCoordinator?.syncMemory(trigger: .statusHint, remoteRevHint: latest.memoryRev)
            await deviceToolLoop?.announceCapabilities()
            await refreshRemoteConfig()
            await refreshRules()
            await refreshProactiveSummary()
            await refreshPendingCrossDeviceApprovals()
            await refreshIncomingHandoffs()
            await refreshPeerSessionCheckpoints()
            _ = await syncCloudTodos()
            _ = await reportLiveDevicePresence(foregroundState: NSApp.isActive ? "active" : "background")
        } catch is CancellationError {
        } catch {
            guard self.client === client, generation == statusGeneration else { return }
            if !forgetIfRevoked(error) { isReachable = false }
        }
    }

    func refreshRemoteConfig() async {
        guard let client, let sync else { return }
        do {
            let fetched = try await sync.fetchConfig()
            guard self.client === client else { return }
            remoteConfig = fetched
            remoteConfigError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            if forgetIfRevoked(error) { return }
            remoteConfigError = error.localizedDescription
        }
    }

    /// Only sync IDs from the bound cloud feed. Local bot messages and cron notes never leave this Mac.
    func syncNoteArchives() async {
        guard let client, let gateway = connection?.gatewayId, let notes = boundAgentNotes,
              syncingArchiveClient !== client else { return }
        syncingArchiveClient = client
        defer { if syncingArchiveClient === client { syncingArchiveClient = nil } }
        do {
            try notes.migrateDismissals(gateway: gateway, cards: proactiveCards)
            var attempted = Set<String>()
            while let pending = notes.state.pendingDismissals?[gateway],
                  let id = pending.first(where: { !attempted.contains($0) }) {
                guard self.client === client, !Task.isCancelled else { return }
                attempted.insert(id)
                if dialogueSession?.dismissedSignalIds.contains(id) != true {
                    do {
                        try await client.dismissProactiveNote(signalID: id)
                    } catch {
                        guard self.client === client, !forgetIfRevoked(error) else { return }
                        // Expired signals are already absent. Acknowledge them like successful archives.
                        guard error as? DesktopCloudError == .notFound else { throw error }
                    }
                }
                guard self.client === client else { return }
                try notes.acknowledgeDismissals([id], gateway: gateway)
            }
            archiveSyncFailed = notes.state.pendingDismissals?[gateway]?.isEmpty == false
        } catch {
            if self.client === client { archiveSyncFailed = true }
        }
    }

    func refreshProactiveSummary() async {
        guard let client else { return }
        proactiveGeneration += 1
        let generation = proactiveGeneration
        do {
            let summary = try await client.fetchProactiveSummary()
            guard self.client === client, generation == proactiveGeneration else { return }
            if summary != proactiveSummary { proactiveSummary = summary }
            if storylinePage != nil, storylinePage?.silentNotes != summary.silentNotes {
                storylinePage?.silentNotes = summary.silentNotes
            }
            heartbeatError = nil
        } catch is CancellationError {
            return
        } catch {
            guard self.client === client, generation == proactiveGeneration else { return }
            if forgetIfRevoked(error) { return }
            heartbeatError = error.localizedDescription
        }
        // Older hosts may provide only the summary. Keep it usable if the page is unavailable.
        try? await refreshStorylines()
    }

    func refreshStorylines() async throws {
        guard let client else { throw DesktopCloudError.server("云端未配对。") }
        proactiveGeneration += 1
        let generation = proactiveGeneration
        do {
            let page = try await client.fetchStorylines()
            guard self.client === client, generation == proactiveGeneration else { throw CancellationError() }
            if page != storylinePage { storylinePage = page }
        } catch {
            _ = handleWave2Error(error, for: client)
            throw error
        }
    }

    func createStoryline(_ request: DesktopCloudStorylineRequest, source: DesktopCloudConnection) async throws {
        guard let client, connection == source, request.localDeviceId == source.deviceId
        else { throw DesktopCloudError.server("配对已变更，请重新选择原消息。") }
        do {
            let saved = try await client.createStoryline(request)
            guard self.client === client else { throw CancellationError() }
            var page = storylinePage ?? .init(storylines: storylines, deliveredFacts: [], silentNotes: [])
            page.storylines.removeAll { $0.id == saved.id }
            page.storylines.insert(saved, at: 0)
            storylinePage = page
            await refreshProactiveSummary()
        } catch {
            _ = handleWave2Error(error, for: client)
            throw error
        }
    }

    func stopStoryline(_ line: DesktopCloudStoryline, delete: Bool) async throws {
        guard let client, line.canManage == true, storylines.contains(line)
        else { throw DesktopCloudError.server("这件事已变更，请刷新后再试。") }
        do {
            try await client.stopStoryline(id: line.id, delete: delete)
            guard self.client === client else { throw CancellationError() }
            proactiveGeneration += 1
            if var summary = proactiveSummary {
                summary.storylines.removeAll { $0.id == line.id }
                summary.activeStorylinesCount = max(0, summary.activeStorylinesCount - 1)
                proactiveSummary = summary
            }
            storylinePage?.storylines.removeAll { $0.id == line.id }
            storylinePage?.deliveredFacts.removeAll { $0.storylineId == line.id }
        } catch {
            _ = handleWave2Error(error, for: client)
            throw error
        }
    }

    func updateHeartbeat(
        intervalMinutes: Int? = nil,
        maxDigsPerDay: Int? = nil,
        maxTokensPerDay: Int? = nil,
        maxDeliveriesPerDay: Int? = nil,
        autoReactionsEnabled: Bool? = nil,
        quietHoursStart: String? = nil, quietHoursEnd: String? = nil, pulseTime: String? = nil
    ) async {
        guard let client else { return }
        var body: [String: Any] = [:]
        if let quietHoursStart { body["quietHoursStart"] = quietHoursStart }
        if let quietHoursEnd { body["quietHoursEnd"] = quietHoursEnd }
        if let pulseTime { body["pulseTime"] = pulseTime }
        if let intervalMinutes { body["heartbeatIntervalMinutes"] = intervalMinutes }
        if let maxDigsPerDay { body["heartbeatMaxDigsPerDay"] = maxDigsPerDay }
        if let maxTokensPerDay { body["heartbeatMaxTokensPerDay"] = maxTokensPerDay }
        if let maxDeliveriesPerDay { body["heartbeatMaxDeliveriesPerDay"] = maxDeliveriesPerDay }
        if let autoReactionsEnabled { body["autoReactionsEnabled"] = autoReactionsEnabled }
        guard !body.isEmpty else { return }
        isUpdatingHeartbeat = true
        defer { if self.client === client { isUpdatingHeartbeat = false } }
        do {
            let updated = try await client.patchProactiveRestraint(body)
            guard self.client === client else { return }
            var current = proactiveSummary ?? DesktopCloudProactiveSummary()
            current.restraint = updated
            proactiveSummary = current
            heartbeatError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error) {
                heartbeatError = error.localizedDescription
            }
        }
    }

    func updateAutoReactionsEnabled(_ enabled: Bool) async {
        await updateHeartbeat(autoReactionsEnabled: enabled)
    }

    func createMailWatch(anchor: DesktopCloudMailWatchAnchor, filter: DesktopCloudMailWatchRequest.Filter,
                         durationHours: Int) async throws {
        guard let client, let deviceToolLoop, anchor.connection == connection else {
            throw DesktopCloudError.server("云端配对已变更，请重新选择原消息。")
        }
        let verified = try await deviceToolLoop.executor.verifiedMailWatchAccount()
        let request = try DesktopCloudMailWatchRequest(anchor: anchor, connection: connection, consent: deviceToolConsent,
                                                      verifiedAccount: verified, filter: filter, durationHours: durationHours)
        guard self.client === client else { throw CancellationError() }
        do {
            let watch = try await client.createMailWatch(request)
            guard self.client === client else { throw CancellationError() }
            if proactiveSummary != nil {
                proactiveSummary?.mailWatches.removeAll { $0.id == watch.id }
                proactiveSummary?.mailWatches.append(watch)
            } else {
                await refreshProactiveSummary()
            }
        } catch {
            if self.client === client { forgetIfRevoked(error) }
            throw error
        }
    }

    func revokeMailWatch(_ watch: DesktopCloudMailWatchSummary, on pairedConnection: DesktopCloudConnection) async throws {
        guard let client, pairedConnection == connection else {
            throw DesktopCloudError.server("云端配对已变更，请刷新跟进列表。")
        }
        do {
            try await client.revokeMailWatch(watch.id)
            guard self.client === client else { throw CancellationError() }
            proactiveSummary?.mailWatches.removeAll { $0.id == watch.id }
        } catch {
            if self.client === client { forgetIfRevoked(error) }
            throw error
        }
    }

    func putMessageReaction(
        target: DesktopMessageOriginRef,
        requestId: String = UUID().uuidString.lowercased(),
        baseSeq: Int64,
        emoji: String?
    ) async throws -> DesktopMessageReactionResult {
        guard let client else { throw DesktopCloudError.unreachable }
        return try await client.putMessageReaction(
            target: target,
            requestId: requestId,
            baseSeq: baseSeq,
            emoji: emoji
        )
    }

    /// Polls while the settings tab is visible, like DesktopGateway.startPolling but gentler:
    /// a remote host is not a local socket.
    func startPolling() {
        guard poll == nil, connection != nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshPairedDevicesCapabilities()
                guard !Task.isCancelled else { return }
                await self?.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stopPolling() { poll?.cancel(); poll = nil }

    func syncSoulNow() async {
        guard let soulCoordinator, connection != nil else { return }
        isSoulSyncing = true
        defer { isSoulSyncing = false }
        await soulCoordinator.syncNow()
    }

    // MARK: - Procedural rule cards

    func refreshRules() async {
        guard let client, let rulesSync, !isMutatingRule else { return }
        rulesGeneration += 1
        let generation = rulesGeneration
        isRefreshingRules = true
        defer {
            if self.client === client, rulesGeneration == generation {
                isRefreshingRules = false
            }
        }
        do {
            let fetched = try await rulesSync.listRules()
            guard self.client === client, rulesGeneration == generation else { return }
            rules = fetched
            rulesError = nil
        } catch is CancellationError {
        } catch {
            guard self.client === client, rulesGeneration == generation else { return }
            if forgetIfRevoked(error) { return }
            rulesError = error.localizedDescription
        }
    }

    @discardableResult
    func proposeRule(title: String? = nil, instruction: String, scope: String = "global") async -> DesktopRuleProposalOutcome? {
        guard let client, let rulesSync, !isMutatingRule else { return nil }
        rulesGeneration += 1
        isRefreshingRules = false
        isMutatingRule = true
        mutatingRuleId = nil
        ruleSoulRedirectNotice = nil
        defer { if self.client === client { isMutatingRule = false } }
        do {
            let outcome = try await rulesSync.proposeRule(title: title, instruction: instruction, scope: scope)
            guard self.client === client else { return nil }
            rulesError = nil
            switch outcome {
            case .proposed(let rule, _):
                upsertRuleInState(rule)
            case .redirectToSoul(_, let message):
                ruleSoulRedirectNotice = message
            case .rejected(_, let message):
                rulesError = message
            }
            return outcome
        } catch {
            guard self.client === client else { return nil }
            if !forgetIfRevoked(error) {
                rulesError = error.localizedDescription
            }
            return nil
        }
    }

    func confirmRule(id: String) async {
        await mutateRule(ruleId: id) { try await $0.confirmRule(id: id) }
    }

    func archiveRule(id: String) async {
        await mutateRule(ruleId: id) { try await $0.archiveRule(id: id) }
    }

    func revokeRule(id: String) async {
        await mutateRule(ruleId: id) { try await $0.revokeRule(id: id) }
    }

    private func mutateRule(ruleId: String, _ action: (any DesktopCloudRulesSync) async throws -> DesktopProceduralRule) async {
        guard let client, let rulesSync, !isMutatingRule else { return }
        rulesGeneration += 1
        isRefreshingRules = false
        isMutatingRule = true
        mutatingRuleId = ruleId
        defer {
            if self.client === client {
                isMutatingRule = false
                mutatingRuleId = nil
            }
        }
        do {
            ruleSoulRedirectNotice = nil
            let updated = try await action(rulesSync)
            guard self.client === client else { return }
            upsertRuleInState(updated)
            rulesError = nil
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error) {
                rulesError = error.localizedDescription
            }
        }
    }

    private func upsertRuleInState(_ rule: DesktopProceduralRule) {
        if let idx = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[idx] = rule
        } else {
            rules.insert(rule, at: 0)
        }
    }

    // MARK: - Single-scan pairing QR (for onboarding a new phone)

    func issueSingleScanPairing() async {
        guard let client, let pairingBootstrapSync, !isIssuingPairing else { return }
        isIssuingPairing = true
        pairingIssueError = nil
        defer { if self.client === client { isIssuingPairing = false } }
        do {
            let ticket = try await pairingBootstrapSync.issuePairingTicket()
            guard self.client === client else { return }
            issuedPairingTicket = ticket
            pairingIssueError = nil
            notice = nil
        } catch {
            guard self.client === client else { return }
            if !forgetIfRevoked(error) {
                pairingIssueError = error.localizedDescription
                notice = Notice(text: "生成配对二维码失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func clearIssuedPairing() {
        issuedPairingTicket = nil
        pairingIssueError = nil
    }

    /// Formats one or more validated TLS proxy addresses with their port for UI display.
    static func formattedEndpoints(addresses: [String], port: Int) -> String {
        let cleaned = addresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return ":\(port)" }
        return cleaned.map { address in
            let host = address.contains(":") && !address.hasPrefix("[") ? "[\(address)]" : address
            return "\(host):\(port)"
        }.joined(separator: " · ")
    }

    // MARK: - Remote config apply (manual update)

    /// The cloud config transport exists once pairing lands a contract-backed sync.
    var canSyncConfig: Bool { sync != nil }

    /// Saves the manual-edit draft. Empty key fields keep stored values; `deletes` are explicit.
    /// Retries of the same unconfirmed operation keep the same requestId; a confirmed receipt
    /// ends it and the next save mints a fresh ID. On conflict the caller keeps the draft.
    @discardableResult
    func applyRemoteConfig(_ draft: DesktopCloudConfigDraft) async -> DesktopCloudError? {
        guard let sync else { return .server("云端配置接口尚未接入，等待后端契约") }
        do {
            var secrets: [String: String] = [:]
            // Placeholder/masked text ("••••", "sk-****") means keep, never upload.
            if let key = Self.realSecret(draft.modelApiKey) { secrets["modelApiKey"] = key }
            if let key = Self.realSecret(draft.exaKey) { secrets["exaApiKey"] = key }
            if let key = Self.realSecret(draft.braveKey) { secrets["braveApiKey"] = key }
            // One slot can't be replaced and deleted in the same request — the UI promises both
            // actions, so the ambiguity must surface instead of silently preferring replace.
            if let overlap = secrets.keys.sorted().first(where: { draft.deletes.contains($0) }) {
                return .server("「\(Self.secretDisplayName(overlap))」不能同时上传新 Key 并删除，请只保留一种操作")
            }
            // Contract guard: with a stored model key, switching provider or effective baseURL
            // requires an explicit credential action in the same request (else 422
            // credential_action_required and nothing applies). Fail early with a clearer message.
            if credentialActionMissing(for: draft, secrets: secrets) {
                return .server("云端已存有模型 Key：更换服务商或接口地址需同时粘贴新 Key，或在下方勾选删除后切换")
            }
            let apply = DesktopCloudConfigApply(config: draft, includesModel: true,
                includesSearch: true, secrets: secrets)
            let outcome = try await sync.applyConfig(apply, requestId: requestId(for: apply))
            pendingRequest = nil
            applyOutcome(outcome)
            return nil
        } catch let error as DesktopCloudError {
            if error == .unauthorized { forgetIfRevoked(error) }
            return error
        } catch {
            return .server(error.localizedDescription)
        }
    }

    // MARK: - Import from this Mac

    /// Cloud provider protocol names the daemon accepts; the GET response's supported list wins,
    /// falling back to the contract's current set when the remote hasn't been fetched yet.
    nonisolated static func supportedModelProviderNames(remote: DesktopCloudRemoteConfig?) -> Set<String> {
        let listed = remote?.supportedModelProviders ?? []
        return listed.isEmpty ? ["openai", "claude"] : Set(listed)
    }

    /// Snapshot of what this Mac can offer; reads key *presence* only.
    func importCatalog() -> DesktopCloudImportCatalog {
        let supportedProviders = Self.supportedModelProviderNames(remote: remoteConfig)
        let providers = settings.providers.map { provider in
            let exportable = provider.authMode == .apiKey || provider.authMode.isPlan
            let supported = supportedProviders.contains(Self.cloudProviderName(for: provider.kind))
            let model = provider.selectedModel
            return DesktopCloudImportCatalog.ProviderItem(
                id: provider.id,
                name: provider.name,
                kindTitle: provider.kind.title,
                baseURL: provider.baseURL,
                modelDisplay: model?.displayName ?? "",
                hasAPIKey: exportable && (try? settings.apiKey(for: provider.id))?
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                exportable: exportable,
                supported: supported,
                selectedLocally: provider.id == settings.selectedProviderID,
                note: !exportable ? "OAuth 登录态只在本机有效，不上传"
                    : !supported ? "云端不支持 \(provider.kind.title) 服务商" : nil
            )
        }
        let search = searchSettings.serviceOrder.compactMap { service -> DesktopCloudImportCatalog.SearchItem? in
            let sources = DesktopCloudImportCatalog.cloudSources(for: service)
            return DesktopCloudImportCatalog.SearchItem(
                id: service,
                title: service.title,
                cloudSources: sources ?? [],
                secretKey: service == .exa ? "exaApiKey" : service == .brave ? "braveApiKey" : nil,
                hasAPIKey: searchSettings.hasAPIKey(for: service),
                supported: sources != nil,
                enabledLocally: searchSettings.enabledServices.contains(service)
            )
        }
        return DesktopCloudImportCatalog(providers: providers, search: search,
            executionMode: searchSettings.executionMode, resultCount: searchSettings.resultCount)
    }

    /// Display name for a contract credential slot in notices/previews (never the value).
    nonisolated static func secretDisplayName(_ key: String) -> String {
        switch key {
        case "modelApiKey": "模型 Key"
        case "exaApiKey": "Exa Key"
        case "braveApiKey": "Brave Key"
        default: key
        }
    }

    /// Ordered cloud search sources for a selected local service set.
    nonisolated static func cloudSearchSources(for selection: Set<DesktopSearchService>,
                                   order: [DesktopSearchService]) -> [String] {
        order.filter { selection.contains($0) }
            .flatMap { DesktopCloudImportCatalog.cloudSources(for: $0) ?? [] }
    }

    /// Executes the confirmed import: reads the selected keys from Keychain into memory, seals and
    /// uploads through the paired channel. Empty/unselected items keep existing cloud values.
    /// The requestId stays stable across retries of the same unconfirmed operation only.
    @discardableResult
    func `import`(_ plan: DesktopCloudImportPlan, catalog: DesktopCloudImportCatalog) async -> DesktopCloudError? {
        guard let sync else { return .server("云端配置接口尚未接入，等待后端契约") }
        guard !isImporting else { return nil }
        isImporting = true
        defer { isImporting = false }
        // The revision carried in the draft drives conflict detection; refresh when we never fetched.
        if remoteConfig == nil { await refreshRemoteConfig() }
        do {
            var secrets: [String: String] = [:]
            var draft = remoteConfig.map {
                DesktopCloudConfigDraft(modelProvider: $0.model.provider, modelId: $0.model.modelId,
                    modelBaseURL: $0.model.baseURL, searchSources: $0.search.sources, searchMode: $0.search.mode,
                    baseRevision: $0.revision)
            } ?? DesktopCloudConfigDraft()

            if let providerID = plan.providerID,
               let provider = settings.providers.first(where: { $0.id == providerID }) {
                guard provider.authMode == .apiKey || provider.authMode.isPlan else {
                    return .server("OAuth 登录态只在本机有效，无法上传到云端；请改用 API Key 服务商")
                }
                // Cloud protocol gate: an unsupported provider would make the daemon reject the
                // whole batch (422), so block it here and let search-only imports still proceed.
                guard Self.supportedModelProviderNames(remote: remoteConfig)
                        .contains(Self.cloudProviderName(for: provider.kind)) else {
                    return .server("云端不支持 \(provider.kind.title) 服务商；请改选 openai/claude 服务商，或取消模型勾选只导入搜索项")
                }
                let key = try settings.apiKey(for: provider.id).trimmingCharacters(in: .whitespacesAndNewlines)
                if key.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(key) {
                    return .server("\(provider.name) 在本机没有已保存的 API Key")
                }
                secrets["modelApiKey"] = key
                draft.modelProvider = Self.cloudProviderName(for: provider.kind)
                draft.modelId = provider.selectedModel?.modelID ?? ""
                draft.modelBaseURL = provider.baseURL
            }
            if !plan.searchServices.isEmpty {
                for service in plan.searchServices {
                    guard let secretKey = (service == .exa ? "exaApiKey" : service == .brave ? "braveApiKey" : nil)
                    else { continue }
                    let key = try searchSettings.apiKey(for: service).trimmingCharacters(in: .whitespacesAndNewlines)
                    if key.isEmpty || DesktopHistoryRedaction.isPlaceholderCredential(key) {
                        return .server("\(service.title) 在本机没有已保存的 API Key")
                    }
                    secrets[secretKey] = key
                }
                draft.searchSources = Self.cloudSearchSources(for: plan.searchServices,
                    order: catalog.search.map(\.id))
                draft.searchMode = plan.searchMode == .parallel ? "aggregate" : "fallback"
            }
            draft.deletes = plan.deletes
            if let overlap = secrets.keys.sorted().first(where: { draft.deletes.contains($0) }) {
                return .server("「\(Self.secretDisplayName(overlap))」不能同时导入并删除，请在删除区取消勾选或取消该导入项")
            }
            let apply = DesktopCloudConfigApply(config: draft,
                includesModel: plan.providerID != nil, includesSearch: !plan.searchServices.isEmpty,
                secrets: secrets)
            let outcome = try await sync.applyConfig(apply, requestId: requestId(for: apply))
            pendingRequest = nil
            applyOutcome(outcome)
            return nil
        } catch let error as DesktopCloudError {
            if error == .unauthorized { forgetIfRevoked(error) }
            return error
        } catch {
            return .server(error.localizedDescription)
        }
    }

    /// Trims manual key input; nil when empty or a redaction placeholder (both mean "keep").
    nonisolated static func realSecret(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !DesktopHistoryRedaction.isPlaceholderCredential(trimmed) else { return nil }
        return trimmed
    }

    /// Local provider protocol → cloud `model.provider` value (openai covers OpenAI-compatible
    /// endpoints incl. DeepSeek; gemini has no cloud adapter yet).
    nonisolated static func cloudProviderName(for kind: DesktopProviderKind) -> String {
        switch kind {
        case .openAI, .responses: "openai"
        case .claude: "claude"
        case .gemini: "gemini"
        }
    }

    // MARK: - Private

    /// Idempotency state: while an operation's outcome is unknown (no confirmed receipt), retries
    /// of the same content reuse its requestId. A confirmed receipt — or any content change —
    /// ends it; the next save mints a fresh ID. Never survives unpair/forget.
    @ObservationIgnored private var pendingRequest: (fingerprint: String, requestId: String)?

    /// Applies a confirmed outcome to local state. A fresh GET result wins; a failed read-back
    /// still counts the write as done. Invalidate the old view rather than attaching a fresh
    /// revision to stale fields that a later editor could unknowingly submit.
    private func applyOutcome(_ outcome: DesktopCloudApplyOutcome) {
        if let fresh = outcome.config {
            remoteConfig = fresh
            remoteConfigError = nil
            lastConfiguredSecrets = fresh.configuredSecrets
        } else {
            remoteConfig = nil
            lastConfiguredSecrets = nil
            remoteConfigError = "已提交成功，但回读云端状态失败（稍后自动重新读取）"
        }
    }

    /// Contract idempotency: the requestId binds to operation *content*, not to a sheet session.
    private func requestId(for apply: DesktopCloudConfigApply) -> String {
        let fingerprint = Self.fingerprint(of: apply)
        if let pending = pendingRequest, pending.fingerprint == fingerprint { return pending.requestId }
        let id = UUID().uuidString
        pendingRequest = (fingerprint, id)
        return id
    }

    /// Content identity of one operation — everything on the wire except requestId and the
    /// per-seal timestamps. Secret values enter only as hashes inside the in-memory fingerprint.
    nonisolated static func fingerprint(of apply: DesktopCloudConfigApply) -> String {
        var secretHashes: [String: String] = [:]
        for (key, value) in apply.secrets {
            secretHashes[key] = SHA256.hash(data: Data(value.utf8))
                .compactMap { String(format: "%02x", $0) }.joined()
        }
        var configuration: [String: Any] = [:]
        if apply.includesModel {
            configuration["model"] = ["provider": apply.config.modelProvider,
                "modelId": apply.config.modelId, "baseURL": apply.config.modelBaseURL]
        }
        if apply.includesSearch {
            configuration["search"] = ["sources": apply.config.searchSources, "mode": apply.config.searchMode]
        }
        // Like the backend operation hash, exclude the revision and omitted sections.
        let canonical: [String: Any] = [
            "configuration": configuration,
            "deletes": apply.config.deletes.sorted(),
            "secrets": secretHashes,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: canonical, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }

    /// True when the draft redirects the model endpoint while the cloud still holds a key for the
    /// old one and no `replace`/`delete` rides along — the request the backend must reject.
    private func credentialActionMissing(for draft: DesktopCloudConfigDraft,
                                         secrets: [String: String]) -> Bool {
        guard let remote = remoteConfig, remote.model.keyConfigured,
              secrets["modelApiKey"] == nil, !draft.deletes.contains("modelApiKey")
        else { return false }
        return draft.modelProvider.trimmingCharacters(in: .whitespacesAndNewlines) != remote.model.provider
            || draft.modelBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) != remote.model.baseURL
    }

    var currentCloudClient: DesktopCloudClient? { client }

    /// 401 means the cloud revoked this device: drop the pairing everywhere, with the same explanation.
    @discardableResult
    func forgetIfRevoked(_ error: Error) -> Bool {
        guard case DesktopCloudError.unauthorized = error else { return false }
        forget()
        notice = Notice(text: DesktopCloudError.unauthorized.localizedDescription, isError: true)
        return true
    }

    private func forget() {
        let revokedGatewayId = connection?.gatewayId
        if let gatewayId = revokedGatewayId {
            DesktopCloudPinnedKidStore(defaults: defaults).unpin(forGateway: gatewayId)
        }
        soulCoordinator?.detach(clearPendingForGateway: revokedGatewayId)
        clearCloudSync()
        deviceToolLoop?.detach()
        defaults.removeObject(forKey: Self.connectionKey)
        dialogueSession?.invalidate()
        dialogueSession = nil
        archiveSyncFailed = false
        proactiveSummary = nil
        storylinePage = nil
        heartbeatError = nil
        isUpdatingHeartbeat = false
        connection = nil
        unreadCollabTasks.removeAll()
        pendingCollabTasks.removeAll()
        client = nil
        relayInboxItems = []
        pendingCrossDeviceApprovals = []
        busyCrossDeviceApprovalIds = []
        incomingHandoffs = []
        unifiedIncomingHandoffs = []
        pendingReturnResultHandoffsByConversation.removeAll()
        flushingReturnResultConversations.removeAll()
        returnHandoffsInFlight.removeAll()
        peerSessionCheckpoints = []
        dismissedCheckpointKeys = []
        deviceEventSeq = 0
        deviceEventsSupported = true
        deviceCheckpointsSupported = true
        deviceEventLoopTask?.cancel()
        deviceEventLoopTask = nil
        checkpointUploadTask?.cancel()
        checkpointUploadTask = nil
        lastUploadedCheckpoint = nil
        recentCallReceipts = []
        cloudFeatureAvailability.reset()
        phase2FeatureAvailability.reset()
        stopPhase2Services()
        activeOrchestrationsByConversation.removeAll()
        activeCloudToken = nil
        liveDialogueProcessText = nil
        lastCrossDeviceInboxCursorMs = 0
        crossDeviceInboxPollingTask?.cancel()
        crossDeviceInboxPollingTask = nil
        todoSyncTask?.cancel()
        todoSyncTask = nil
        remoteScreenPeekImageData = nil
        remoteScreenPeekDeviceID = nil
        activeRemoteScreenCardID = nil
        remoteScreenPeekStatus = nil
        remoteScreenPeekDeviceName = nil
        isPeekingRemoteScreen = false
        shareLiveDevicePresenceEnabled = false
        lastLivePresencePushAt = nil
        lastLivePresenceState = nil
        defaults.removeObject(forKey: Self.shareLivePresenceKey)
        defaults.removeObject(forKey: Self.pendingLivePresenceDeleteKey)
        isRefreshingRelay = false
        relayError = nil
        pairedDevicesCapabilities = []
        removingDeviceID = nil
        fetchingRoster = false
        deviceListState = .idle
        sync = nil
        rulesSync = nil
        pairingBootstrapSync = nil
        status = nil
        pendingRequest = nil
        remoteConfig = nil
        remoteConfigError = nil
        rules = []
        rulesError = nil
        ruleSoulRedirectNotice = nil
        isRefreshing = false
        isRefreshingRules = false
        isMutatingRule = false
        mutatingRuleId = nil
        issuedPairingTicket = nil
        isIssuingPairing = false
        pairingIssueError = nil
        lastConfiguredSecrets = nil
        isReachable = nil
        poll?.cancel(); poll = nil
        credentialCleanupPending = !tokens.delete(key: Self.tokenKey)
    }
}
